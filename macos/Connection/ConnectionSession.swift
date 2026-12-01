import Combine
import Darwin
import Foundation

@MainActor
final class ConnectionSession: ObservableObject {
    @Published private(set) var state: ConnectionState = .disconnected
    @Published private(set) var logs: [String] = []
    @Published private(set) var lastError: String?
    @Published private(set) var prompt: AuthenticationPrompt?

    /// Receives each already-redacted and truncated log line. The App layer
    /// persists it; the session itself keeps only its bounded in-memory copy.
    var onLog: ((String) -> Void)?

    private static let maximumGraphImageBytes = 8 * 1024 * 1024
    private static let logLineLimit = 2048
    private static let logCountLimit = 500

    private let coreURL: URL?
    private let injectedNetworkMonitor: (any NetworkChangeMonitor)?
    private let reconnectScheduler: any ReconnectScheduler
    private let stabilizationInterval: Duration
    private var activeNetworkMonitor: (any NetworkChangeMonitor)?

    private var sessionState = ConnectionSessionState()
    private var runner: CoreProcessRunner?
    private var parsers: [CoreProcessRunner.Stream: CoreOutputParser] = [:]
    private var promptKind: CoreOutputParser.PromptKind?
    private var activeProfile: ConnectionProfile?
    private var ssoHint: URL?
    private var sensitiveValues: [String] = []

    private var interactiveInputPending = false
    /// Set only for the current run when the fixed clean-restart marker was
    /// observed on an established connection. Consumed when that run exits so
    /// a later run never inherits it.
    private var serverShutdownRestartPending = false
    private var networkReconnectEnabled = false
    private var networkAvailable = true
    private var networkStable = false
    private var lastNetworkSnapshot: PhysicalNetworkSnapshot?

    private var runDirectory: URL?
    private var graphFileURL: URL?
    private var graphImageAnnounced = false

    init(
        coreURL: URL? = nil,
        networkMonitor: (any NetworkChangeMonitor)? = nil,
        scheduler: (any ReconnectScheduler)? = nil,
        stabilizationInterval: Duration = .seconds(3)
    ) {
        self.coreURL = coreURL
        self.injectedNetworkMonitor = networkMonitor
        self.reconnectScheduler = scheduler ?? MonotonicReconnectScheduler()
        self.stabilizationInterval = stabilizationInterval
    }

    var isActive: Bool { sessionState.isActive }

    func connect(_ profile: ConnectionProfile) {
        guard !isActive, runner == nil else { return }
        let policy = ReconnectPolicy(
            enabled: profile.autoReconnect,
            delay: .seconds(max(0, profile.reconnectDelay))
        )
        guard sessionState.requestStart(policy) else { return }

        lastError = nil
        activeProfile = profile
        ssoHint = nil
        promptKind = nil
        rememberSensitiveCredentials(for: profile)
        publishState()
        startCore()
    }

    func submit(_ answer: String, for promptID: UUID, skip: Bool = false) {
        guard let runner, let prompt, prompt.id == promptID else { return }
        guard prompt.sso == nil else {
            appendLog("网页登录需要完成浏览器回跳，不能用文本提交代替。")
            return
        }
        if let captcha = prompt.captcha, !captcha.isText {
            appendLog("请在图形验证码图片上点击坐标后提交。")
            return
        }
        let prefix = skip && prompt.allowsSkipping ? "$" : ""
        let trimmed = answer.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("$"),
              !answer.utf8.contains(where: { $0 == 0 || $0 == 10 || $0 == 13 }),
              answer.utf8.count + prefix.utf8.count + 1 <= CoreProcessRunner.maximumInputBytes else {
            appendLog("请输入有效的单行认证内容，不要手动添加 $ 前缀。")
            return
        }
        // EasyConnect expects the image text without surrounding whitespace;
        // other prompts keep the exact answer the user entered.
        let wireAnswer = prompt.captcha?.isText == true ? trimmed : answer
        clearPrompt()
        rememberSensitive(answer)
        rememberSensitive(trimmed)
        interactiveInputPending = false
        guard runner.write(Data((prefix + wireAnswer + "\n").utf8)) else {
            stop(failure: "无法向核心提交认证输入。")
            return
        }
        resumeDeferredNetworkReconnect()
    }

    /// aTrust sends coordinate clicks as compact JSON; EasyConnect text input
    /// continues to use `submit`.
    func submitCaptcha(_ points: [CaptchaPoint], width: Int, height: Int, for promptID: UUID) {
        guard let runner, let prompt, prompt.id == promptID,
              sessionState.state == .starting || sessionState.state == .running,
              prompt.captcha?.isText == false else {
            return
        }
        guard width > 0, height > 0, width <= 10_000, height <= 10_000,
              (1...64).contains(points.count),
              points.allSatisfy({ $0.x >= 0 && $0.y >= 0 && $0.x <= width && $0.y <= height }) else {
            appendLog("图形验证码坐标无效，请重新选择。")
            return
        }
        let json = Self.captchaJSON(points: points, width: width, height: height)
        guard json.utf8.count + 1 <= CoreProcessRunner.maximumInputBytes else {
            appendLog("图形验证码坐标过多，请重新选择。")
            return
        }
        clearPrompt()
        interactiveInputPending = false
        guard runner.write(Data((json + "\n").utf8)) else {
            stop(failure: "无法向核心提交图形验证码。")
            return
        }
        resumeDeferredNetworkReconnect()
    }

    @discardableResult
    func submitSSOCallback(_ url: URL, for promptID: UUID) -> Bool {
        guard let runner, sessionState.state == .starting || sessionState.state == .running,
              let prompt, prompt.id == promptID,
              let request = prompt.sso else {
            return false
        }
        guard let callback = request.callbackValue(url) else {
            appendLog("网页返回地址无效，未提交。请继续在网页完成登录。")
            return false
        }
        guard callback.utf8.count + 1 <= CoreProcessRunner.maximumCallbackBytes,
              !callback.utf8.contains(where: { $0 == 0 || $0 == 10 || $0 == 13 }) else {
            // 超出当前输入上限时不能悄悄卡住界面，明确结束本次会话。
            stop(failure: "网页登录回跳地址过长，未提交。请重新连接或稍后重试。")
            return false
        }
        clearPrompt()
        let waitsForReady = callback.utf8.count + 1 > CoreProcessRunner.maximumInputBytes
        // A long callback is written asynchronously; keep deferred network
        // reconnects paused until the core reports ready, so the writer is not
        // cut off mid-callback.
        interactiveInputPending = waitsForReady
        rememberSensitive(callback)
        rememberSensitiveQueryValues(url)
        guard runner.writeSSOCallback(Data((callback + "\n").utf8)) else {
            stop(failure: "无法向核心提交网页登录结果。")
            return false
        }
        if !waitsForReady {
            resumeDeferredNetworkReconnect()
        }
        return true
    }

    func cancelAuthentication(_ promptID: UUID) {
        guard let runner, prompt?.id == promptID else { return }
        clearPrompt()
        interactiveInputPending = false
        let sentCancellation = runner.write(Data([13, 10]))
        stopProcess(afterInput: sentCancellation)
    }

    func disconnect() {
        stopProcess()
    }

    func clearLogs() {
        logs.removeAll()
    }

    // MARK: - Core lifecycle

    private func startCore() {
        guard let profile = activeProfile, runner == nil else { return }
        interactiveInputPending = false
        serverShutdownRestartPending = false
        networkStable = false
        graphImageAnnounced = false
        lastError = nil

        let graphURL: URL
        do {
            graphURL = try prepareGraphFile()
        } catch {
            failStart("无法准备图形验证码临时文件。", error: .programNotFound)
            return
        }

        do {
            let spec = try CoreLaunchSpec(profile: profile, coreURL: coreURL, graphFile: graphURL)
            let process = CoreProcessRunner(runID: UUID()) { [weak self] runID, event in
                self?.receive(event, runID: runID)
            }
            try process.start(spec)
            runner = process
            appendLog(spec.summary)
        } catch {
            let message = (error as? CoreLaunchSpec.LaunchError)?.errorDescription
                ?? "无法启动 zju-connect 核心，请检查核心是否适用于当前系统。"
            removeRunFiles()
            failStart(message, error: .programNotFound)
            return
        }

        if profile.networkReconnect {
            startNetworkMonitoring()
        }
    }

    private func failStart(_ message: String, error: CoreSessionError) {
        sessionState.recordError(error)
        _ = sessionState.processFinished()
        lastError = message
        appendLog(message)
        publishState()
        stopNetworkMonitoring()
        activeProfile = nil
        ssoHint = nil
        graphImageAnnounced = false
        interactiveInputPending = false
        sensitiveValues.removeAll()
        removeRunFiles()
    }

    private func receive(_ event: CoreProcessRunner.Event, runID: UUID) {
        guard runner?.runID == runID else { return }
        switch event {
        case .bytes(let stream, let bytes):
            let records = parsers[stream, default: CoreOutputParser()].append(bytes)
            for record in records { handle(record) }
        case .endOfOutput(let stream):
            if var parser = parsers.removeValue(forKey: stream), let final = parser.finish() {
                handle(final)
            }
        case .warning(let message):
            appendLog(message)
        case .callbackWriteFailed:
            stop(failure: "无法向核心提交网页登录结果。")
        case .exited(let termination):
            handleCoreExit(termination)
        }
    }

    private func handleCoreExit(_ termination: CoreProcessRunner.Termination) {
        let status = termination.status
        let serverShutdownRestart = serverShutdownRestartPending
        serverShutdownRestartPending = false
        clearPrompt()
        runner = nil
        parsers.removeAll()
        removeRunFiles()
        interactiveInputPending = false
        ssoHint = nil
        let unknownStartupExit = sessionState.state == .starting
            && sessionState.wantsConnection
            && !sessionState.hasNetworkReconnect
            && sessionState.error == nil
            && lastError == nil
            && status != 0
        if unknownStartupExit {
            // No known marker or queued network change explains this exit.
            // Keep an explicit failure with the status, and do not let the
            // ordinary reconnect policy retry an unclassified startup error.
            sessionState.recordError(.unknownStartup)
            recordFailure("核心在连接就绪前退出（退出码 \(status)）。")
        } else if (sessionState.state == .starting || sessionState.state == .running), lastError == nil {
            appendLog("核心已退出（状态 \(status)）。")
        }
        if serverShutdownRestart, status == 2, termination.reason == .exit,
           sessionState.state == .running, sessionState.wantsConnection {
            // 固定标记加状态 2 才允许重新登录，且必须是 .exit：SIGINT 的终止状态同样是 2。
            sessionState.recordError(.serverShutdownRestart)
        }

        let action = sessionState.processFinished(
            waitForNetworkChange: networkReconnectEnabled && !networkAvailable
        )
        if action == .reconnect {
            publishState()
            if sessionState.hasNetworkReconnect {
                // 单次稳定计时可能尚未结束，也可能已结束而核心刚刚退出。
                if networkStable, networkAvailable {
                    scheduleReconnect(after: .zero) { [weak self] in
                        self?.handleReconnectTimeout()
                    }
                }
            } else if !networkReconnectEnabled || networkAvailable {
                scheduleReconnect(after: sessionState.reconnectDelay) { [weak self] in
                    self?.handleReconnectTimeout()
                }
            }
            return
        }

        reconnectScheduler.cancel()
        stopNetworkMonitoring()
        activeProfile = nil
        promptKind = nil
        sensitiveValues.removeAll()
        publishState()
    }

    // MARK: - Output handling

    private func handle(_ record: CoreOutputParser.Record) {
        if let text = record.text { appendLog(text) }
        guard sessionState.state == .starting || sessionState.state == .running,
              let event = record.event else {
            return
        }
        switch event {
        case .authenticate(let kind):
            guard prepareInteractiveInput() else { return }
            if kind == .random, graphImageAnnounced {
                presentGraphCaptcha(isText: true)
                return
            }
            presentPrompt(kind: kind)
        case .graphImage:
            // The reported path is deliberately ignored: only the private file
            // this session told the core to use is ever read.
            guard prepareInteractiveInput() else { return }
            graphImageAnnounced = true
            upgradeOpenRandomPromptToCaptcha()
        case .graphCaptchaJSON:
            guard prepareInteractiveInput() else { return }
            if prompt != nil {
                if promptKind == .graphCaptcha { return }
                stop(failure: CoreOutputParser.conflictingInput)
                return
            }
            guard promptKind == nil else {
                stop(failure: CoreOutputParser.conflictingInput)
                return
            }
            presentGraphCaptcha(isText: false)
        case .ssoHint(let url):
            guard activeSSOMethod != nil else {
                stop(failure: CoreOutputParser.ssoNotEnabled)
                return
            }
            if let url, ssoHint == nil { ssoHint = url }
        case .ssoCallback:
            guard prepareInteractiveInput() else { return }
            guard prompt?.sso == nil else { return }
            guard prompt == nil, promptKind == nil else {
                stop(failure: CoreOutputParser.conflictingInput)
                return
            }
            guard let profile = activeProfile, let method = activeSSOMethod else {
                stop(failure: CoreOutputParser.ssoNotEnabled)
                return
            }
            do {
                let request = try SSOLoginRequest(profile: profile, method: method, hintURL: ssoHint)
                rememberSensitiveURL(request.startURL)
                prompt = AuthenticationPrompt(
                    id: UUID(),
                    title: "网页单点登录",
                    allowsSkipping: false,
                    sso: request
                )
                promptKind = nil
                appendLog("需要网页单点登录。")
            } catch {
                let message = (error as? LocalizedError)?.errorDescription
                    ?? "无法准备 SSO 登录页地址。"
                stop(failure: message)
            }
        case .ready:
            interactiveInputPending = false
            // A previously rejected captcha that was retried successfully is
            // resolved by the core's authoritative ready line.
            sessionState.clearResolvedError()
            lastError = nil
            if sessionState.state == .starting {
                sessionState.connectionEstablished()
                publishState()
            }
            if sessionState.state == .running {
                resumeDeferredNetworkReconnect()
            }
        case .serverShutdownRestart:
            // Only an established connection can use the core's clean-restart
            // exit; startup and stopping keep their existing handling.
            guard sessionState.state == .running else { return }
            serverShutdownRestartPending = true
        case .failure(let message, let error):
            sessionState.recordError(error)
            recordFailure(message)
            // Terminal interactive failures cannot be answered by this build;
            // ordinary core errors are recorded and the core decides to exit.
            if error == .interactiveError {
                stopProcess()
            }
        }
    }

    private func presentPrompt(kind: CoreOutputParser.PromptKind) {
        if let promptKind {
            if promptKind != kind { stop(failure: CoreOutputParser.conflictingInput) }
            return
        }
        guard prompt == nil else {
            stop(failure: CoreOutputParser.conflictingInput)
            return
        }
        promptKind = kind
        prompt = AuthenticationPrompt(
            id: UUID(), title: kind.title, allowsSkipping: kind.allowsSkipping
        )
        appendLog("需要\(kind.title)。")
    }

    /// The image notification and the rand prompt arrive on independent pipes,
    /// so the prompt may already be open when the image path is reported.
    /// Upgrade only the current run's open random-code prompt, preserving its
    /// identity so stale or duplicate UI actions cannot cross prompts. If the
    /// managed image is not readable, keep the already-requested generic prompt
    /// instead of aborting an input the core is waiting for.
    private func upgradeOpenRandomPromptToCaptcha() {
        guard let prompt, prompt.sso == nil, prompt.captcha == nil,
              promptKind == .random,
              let image = loadGraphImage() else {
            return
        }
        self.prompt = AuthenticationPrompt(
            id: prompt.id,
            title: "图形验证码",
            allowsSkipping: false,
            captcha: GraphCaptcha(imageData: image, isText: true)
        )
        appendLog("需要图形验证码。")
    }

    private func presentGraphCaptcha(isText: Bool) {
        if let prompt {
            if promptKind == .graphCaptcha, !isText { return }
            if promptKind == .random, isText, prompt.captcha != nil { return }
            stop(failure: CoreOutputParser.conflictingInput)
            return
        }
        guard promptKind == nil else {
            stop(failure: CoreOutputParser.conflictingInput)
            return
        }
        guard let image = loadGraphImage() else {
            sessionState.recordError(.captchaFailed)
            recordFailure("图形验证码图片不可用，请重新连接。")
            let sentCancellation = runner?.write(Data([13, 10])) ?? false
            clearPrompt()
            interactiveInputPending = false
            stopProcess(afterInput: sentCancellation)
            return
        }
        promptKind = isText ? .random : .graphCaptcha
        prompt = AuthenticationPrompt(
            id: UUID(),
            title: "图形验证码",
            allowsSkipping: false,
            captcha: GraphCaptcha(imageData: image, isText: isText)
        )
        appendLog("需要图形验证码。")
    }

    private func prepareInteractiveInput() -> Bool {
        guard sessionState.state == .starting || sessionState.state == .running else {
            return false
        }
        interactiveInputPending = true
        return true
    }

    private var activeSSOMethod: SSOLoginMethod? {
        guard let activeProfile, activeProfile.vpnProtocol == .aTrust else { return nil }
        return SSOLoginMethod(authType: activeProfile.authType)
    }

    // MARK: - Network reconnect

    private func startNetworkMonitoring() {
        guard !networkReconnectEnabled, activeNetworkMonitor == nil else { return }
        let monitor = injectedNetworkMonitor ?? SystemNetworkChangeMonitor()
        monitor.onNetworkChanged = { [weak self] in self?.networkSnapshotChanged() }
        guard monitor.start() else {
            monitor.onNetworkChanged = nil
            appendLog("无法监听网络切换，本次不会自动重连。")
            return
        }
        activeNetworkMonitor = monitor
        networkReconnectEnabled = true
        // 首次订阅只记录基线，启用开关本身不会断开当前连接。
        let snapshot = monitor.currentSnapshot()
        lastNetworkSnapshot = snapshot
        networkAvailable = snapshot.isAvailable
        networkStable = false
    }

    private func stopNetworkMonitoring() {
        if let monitor = activeNetworkMonitor {
            monitor.onNetworkChanged = nil
            monitor.stop()
        }
        activeNetworkMonitor = nil
        networkReconnectEnabled = false
        networkStable = false
        lastNetworkSnapshot = nil
    }

    private func networkSnapshotChanged() {
        guard networkReconnectEnabled, let monitor = activeNetworkMonitor else { return }
        let snapshot = monitor.currentSnapshot()
        guard snapshot != lastNetworkSnapshot else { return }
        lastNetworkSnapshot = snapshot
        networkChanged(available: snapshot.isAvailable)
    }

    private func networkChanged(available: Bool) {
        guard networkReconnectEnabled else { return }
        networkAvailable = available
        guard sessionState.queueNetworkReconnect() else { return }
        networkStable = false
        reconnectScheduler.cancel()
        guard available else { return }
        scheduleReconnect(after: stabilizationInterval) { [weak self] in
            self?.handleReconnectTimeout()
        }
    }

    private func handleReconnectTimeout() {
        if networkReconnectEnabled, !networkAvailable { return }
        if sessionState.hasNetworkReconnect {
            guard networkReconnectEnabled else { return }
            networkStable = true
            if interactiveInputPending || sessionState.state == .starting { return }
            if sessionState.stopForNetworkReconnect() {
                publishState()
                appendLog("网络已切换，正在重新连接。")
                runner?.stop()
                return
            }
        }
        if sessionState.state == .reconnecting {
            sessionState.beginReconnect()
            publishState()
            startCore()
        }
    }

    private func resumeDeferredNetworkReconnect() {
        guard networkReconnectEnabled, networkAvailable, networkStable,
              sessionState.hasNetworkReconnect,
              sessionState.state == .running,
              !interactiveInputPending else {
            return
        }
        scheduleReconnect(after: .zero) { [weak self] in
            self?.handleReconnectTimeout()
        }
    }

    private func scheduleReconnect(after delay: Duration, action: @escaping @MainActor () -> Void) {
        reconnectScheduler.schedule(after: delay, action: action)
    }

    // MARK: - Private state

    private func stop(failure: String? = nil, afterInput: Bool = false) {
        if let failure {
            sessionState.recordError(.interactiveError)
            recordFailure(failure)
        }
        stopProcess(afterInput: afterInput)
    }

    private func stopProcess(afterInput: Bool = false) {
        reconnectScheduler.cancel()
        networkStable = false
        let previousState = sessionState.state
        let processNeedsStop = sessionState.requestStop()
        clearPrompt()
        interactiveInputPending = false
        ssoHint = nil

        if previousState == .reconnecting {
            stopNetworkMonitoring()
            activeProfile = nil
            sensitiveValues.removeAll()
            publishState()
            return
        }
        guard processNeedsStop else { return }
        publishState()
        if let runner {
            runner.stop(afterInput: afterInput)
        } else {
            _ = sessionState.processFinished()
            stopNetworkMonitoring()
            activeProfile = nil
            sensitiveValues.removeAll()
            publishState()
        }
    }

    private func publishState() {
        state = sessionState.state
    }

    private func clearPrompt() {
        prompt = nil
        promptKind = nil
        graphImageAnnounced = false
        // The core must write a fresh image for a retry; never reuse one.
        removeGraphImageFile()
    }

    private func recordFailure(_ message: String) {
        appendLog(message)
        lastError = message
    }

    private func rememberSensitiveCredentials(for profile: ConnectionProfile) {
        rememberSensitive(profile.username)
        rememberSensitive(profile.password)
        rememberSensitive(profile.certPassword)
        rememberSensitive(profile.totpSecret)
        if !profile.phoneNumber.isEmpty {
            rememberSensitive(profile.phoneNumber)
            rememberSensitive("\(profile.phoneCountryCode)-\(profile.phoneNumber)")
        }
        rememberSensitiveURLString(profile.ssoLoginURL)
        rememberSensitiveURLString(profile.proxy.shadowsocksURL)
        rememberSensitiveURLString(profile.proxy.dialDirectProxy)
    }

    private func rememberSensitiveURLString(_ raw: String) {
        guard !raw.isEmpty else { return }
        rememberSensitive(raw)
        if let url = URL(string: raw) {
            rememberSensitiveURL(url)
        }
    }

    private func rememberSensitive(_ value: String) {
        guard !value.isEmpty, !sensitiveValues.contains(value) else { return }
        sensitiveValues.append(value)
        sensitiveValues.sort { $0.utf8.count > $1.utf8.count }
    }

    private func rememberSensitiveURL(_ url: URL) {
        rememberSensitive(url.absoluteString)
        rememberSensitiveQueryValues(url)
    }

    private func rememberSensitiveQueryValues(_ url: URL) {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return }
        for item in components.queryItems ?? [] {
            if let value = item.value, value.utf8.count >= 4 { rememberSensitive(value) }
        }
        for item in components.percentEncodedQueryItems ?? [] {
            if let value = item.value, value.utf8.count >= 4 { rememberSensitive(value) }
        }
    }

    private func appendLog(_ text: String) {
        let redacted = sensitiveValues.reduce(text) { line, value in
            line.replacingOccurrences(of: value, with: "[已隐藏]", options: .literal)
        }
        let line = String(redacted.prefix(Self.logLineLimit))
        if logs.count >= Self.logCountLimit { logs.removeFirst() }
        logs.append(line)
        onLog?(line)
    }

    // MARK: - Captcha image storage

    private func prepareGraphFile() throws -> URL {
        removeRunFiles()
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("EZ4Connect-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        let graphURL = directory.appendingPathComponent("graph-code", isDirectory: false)
        runDirectory = directory
        graphFileURL = graphURL
        graphImageAnnounced = false
        return graphURL
    }

    private func removeGraphImageFile() {
        guard let graphFileURL else { return }
        try? FileManager.default.removeItem(at: graphFileURL)
    }

    private func removeRunFiles() {
        if let runDirectory {
            try? FileManager.default.removeItem(at: runDirectory)
        }
        runDirectory = nil
        graphFileURL = nil
        graphImageAnnounced = false
    }

    /// Reads exactly the private file this session passed to the core. The
    /// printed path is never followed; O_NOFOLLOW and a size cap prevent
    /// symlink or unbounded reads.
    private func loadGraphImage() -> Data? {
        guard let graphFileURL else { return nil }
        let descriptor = open(graphFileURL.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }

        var info = stat()
        guard fstat(descriptor, &info) == 0,
              info.st_mode & S_IFMT == S_IFREG,
              info.st_size > 0,
              info.st_size <= off_t(Self.maximumGraphImageBytes) else {
            return nil
        }

        let size = Int(info.st_size)
        var data = Data()
        data.reserveCapacity(size)
        var remaining = size
        var buffer = [UInt8](repeating: 0, count: min(size, 64 * 1024))
        while remaining > 0 {
            let count = buffer.withUnsafeMutableBytes { pointer in
                Darwin.read(descriptor, pointer.baseAddress, min(pointer.count, remaining))
            }
            if count > 0 {
                data.append(contentsOf: buffer[0..<count])
                remaining -= count
            } else if count == -1, errno == EINTR {
                continue
            } else {
                return nil
            }
        }
        return data.isEmpty ? nil : data
    }

    private static func captchaJSON(points: [CaptchaPoint], width: Int, height: Int) -> String {
        let coordinates = points.map { "[\($0.x),\($0.y)]" }.joined(separator: ",")
        return "{\"coordinates\":[\(coordinates)],\"height\":\(height),\"width\":\(width)}"
    }
}
