import AppKit
import Combine

@MainActor
final class AppState: ObservableObject {
    struct Notice: Identifiable {
        let id = UUID()
        let title: String
        let message: String
        var actionTitle: String? = nil
        var action: (() -> Void)? = nil
    }

    struct Draft {
        let profile: ConnectionProfile
        let rememberCredentials: Bool
    }

    /// 已保存配置和临时草稿各自有稳定的展示身份；草稿首次保存后迁移到配置 ID。
    private enum ProfileKey: Hashable {
        case saved(UUID)
        case draft(UUID)
    }

    /// 仅当次运行内保留的一份展示快照。
    private struct Presentation {
        var state: ConnectionState = .disconnected
        var error: String?
        var logs: [String] = []
    }

    let session: ConnectionSession
    let store: ProfileStore
    let loginItem = LoginItem()
    let proxy: SystemProxyController
    let logDirectory: URL
    let appVersion: String

    /// 应用显示名称由 Info.plist 提供，未配置时回退到产品名。
    static let displayName = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "连舟"

    @Published var profile = ConnectionProfile()
    @Published var profileName = "默认"
    @Published var rememberCredentials = false
    @Published var notice: Notice?
    @Published private(set) var profileID: UUID?
    @Published private(set) var usesLegacyOverride = false
    @Published private(set) var authenticationMethods: [AvailableAuthenticationMethod] = []
    @Published private(set) var isUsingCoreUtility = false
    @Published private(set) var isChangingProxy = false
    @Published private(set) var isQuitting = false
    @Published private(set) var isCheckingUpdates = false
    @Published private(set) var isCheckingUpdatesManually = false
    @Published private(set) var updateResult: UpdateChecker.ApplicationUpdate?
    @Published private(set) var knownUpdateVersion: String?
    @Published private(set) var availableAppUpdate: UpdateChecker.AvailableUpdate?

    var showWindow: (() -> Void)?

    private let utilities = CoreUtilities()
    private let updateChecker: UpdateChecker
    private let updateInstaller = AppUpdateInstaller()
    private var stateObservation: AnyCancellable?
    private var scratchDirectory: URL?
    private var scratchIdentity: [String]?
    private var appliedAuthenticationMethod: AvailableAuthenticationMethod?
    private var proxyEnableTask: Task<Void, Never>?
    private var coreTask: Task<Void, Never>?
    private struct UpdateCheckRecord: Codable {
        let installedVersion: String
        var nextCheckAt: Date?
        var rateLimitUntil: Date?
        var knownVersion: String?
    }

    private static let updateInterval: TimeInterval = 24 * 60 * 60
    private static let updateRetryInterval: TimeInterval = 60 * 60
    private let updateDefaults: UserDefaults?
    private let updateNow: () -> Date
    private var updateRecord: UpdateCheckRecord
    private var automaticUpdateStartAt: Date?
    private var updateScheduleTask: Task<Void, Never>?
    private var updateTask: Task<Void, Never>?
    private var runningProfile: ConnectionProfile?
    private var connectionID: UUID?
    private var attemptedAutomaticProxy = false
    private var ownsProxyChanges = false
    private var proxyRestoreRequested = false
    private var proxyRestoreFailed = false
    private var skipProxyRestoreOnQuit = false
    private var terminationReply: ((Bool) -> Void)?

    private var draftID = UUID()
    private var sessionOwner: ProfileKey?
    private var presentations: [ProfileKey: Presentation] = [:]
    private var presentationOrder: [ProfileKey] = []
    private static let maximumCachedProfiles = 16
    private static let maximumCachedLogLines = 500

    init(
        directory: URL,
        session injectedSession: ConnectionSession? = nil,
        store injectedStore: ProfileStore? = nil,
        updateChecker injectedUpdateChecker: UpdateChecker? = nil,
        updateDefaults: UserDefaults? = nil,
        updateNow: @escaping () -> Date = Date.init
    ) {
        session = injectedSession ?? ConnectionSession()
        store = injectedStore ?? ProfileStore(directory: directory)
        updateChecker = injectedUpdateChecker ?? UpdateChecker()
        self.updateDefaults = updateDefaults
        self.updateNow = updateNow
        let installedVersion = UpdateChecker.installedAppVersion()
        appVersion = installedVersion
        updateRecord = UpdateCheckRecord(installedVersion: installedVersion)
        proxy = SystemProxyController(storageDirectory: directory.appendingPathComponent("SystemProxy", isDirectory: true))
        logDirectory = directory.appendingPathComponent("Logs", isDirectory: true)
        if let data = updateDefaults?.data(forKey: updateRecordKey),
           let record = try? JSONDecoder().decode(UpdateCheckRecord.self, from: data),
           record.installedVersion == appVersion {
            updateRecord = record
            if let version = record.knownVersion, UpdateChecker.isNewer(version, than: appVersion) {
                knownUpdateVersion = version
            }
        }
        let logger = AppLogger(directory: logDirectory)
        session.onLog = logger.append
        stateObservation = session.$state.dropFirst().sink { [weak self] _ in
            Task { @MainActor in self?.sessionDidChange() }
        }
    }

    var canEditProfile: Bool { !session.isActive && !isUsingCoreUtility && !isQuitting }

    var hasEmptyDraft: Bool {
        profileID == nil && !usesLegacyOverride && profile == ConnectionProfile() && !rememberCredentials
            && (profileName == "默认" || profileName == "新配置")
    }

    /// 当前所选配置应显示的状态；本次运行内从未连接过时为断开。
    var selectedConnectionState: ConnectionState {
        if sessionOwner == selectedKey { return session.state }
        return presentations[selectedKey]?.state ?? .disconnected
    }

    /// 当前所选配置最近一次连接错误；从未连接或上次连接正常时为空。
    var selectedConnectionError: String? {
        if sessionOwner == selectedKey { return session.lastError }
        return presentations[selectedKey]?.error
    }

    /// 当前所选配置在本次运行内的日志；活动会话直接读取实时日志。
    var selectedLogs: [String] {
        if sessionOwner == selectedKey { return session.logs }
        return presentations[selectedKey]?.logs ?? []
    }

    /// 只清空界面显示，不删除已经写入磁盘的日志。
    func clearSelectedLogs() {
        let key = selectedKey
        if sessionOwner == key { session.clearLogs() }
        if var presentation = presentations[key] {
            presentation.logs.removeAll()
            presentations[key] = presentation
        }
        objectWillChange.send()
    }

    var canConnect: Bool {
        canEditProfile && !isChangingProxy && !ownsProxyChanges && proxy.status != .recoveryNeeded
            && hasConnectionDetails
    }

    var hasConnectionDetails: Bool {
        !profile.tunnel.enabled
            && !profile.server.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && (0...65535).contains(profile.serverPort)
            && (0...65535).contains(profile.httpPort) && (0...65535).contains(profile.socksPort)
            && hasAuthenticationDetails
    }

    private var hasAuthenticationDetails: Bool {
        if profile.usesSSO { return true }
        if profile.usesCertificate { return !profile.certFile.isEmpty }
        if profile.usesPhone { return !profile.phoneCountryCode.isEmpty && !profile.phoneNumber.isEmpty }
        return !profile.username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !profile.password.isEmpty
    }

    func start(arguments: [String] = CommandLine.arguments) {
        var normalLaunch = false
        do {
            if let override = try LegacyINIImporter.previewOverride(arguments: arguments) {
                if let entry = override.entries.first(where: { $0.legacyID == override.activeLegacyID }) ?? override.entries.first {
                    profile = entry.profile
                    profileName = entry.name
                    usesLegacyOverride = true
                }
            } else {
                normalLaunch = true
                try loadActiveProfile()
            }
        } catch {
            report("载入连接配置失败", error)
        }
        if let error = store.lastError, notice == nil {
            notice = Notice(title: "载入连接配置失败", message: error)
        }
        switch proxy.status {
        case .recoveryNeeded:
            notice = Notice(title: "上一次连接的系统代理待恢复", message: "请在主窗口恢复系统代理，再使用自动代理。")
        case .unavailable(.journalCorrupted):
            notice = Notice(title: "代理恢复记录无法读取", message: "请打开 macOS 网络设置核对当前代理。")
        default:
            break
        }
        if !store.silentStart || notice != nil { showWindow?() }
        if normalLaunch {
            let defaultEnabled = Bundle.main.object(forInfoDictionaryKey: "LianzhouAutomaticUpdateChecksDefault") as? String == "YES"
            // 存储会保护损坏的索引；单个连接配置不可读则不影响应用级更新。
            try? store.initializeAutomaticUpdateChecks(defaultForNewInstall: defaultEnabled)
            automaticUpdateStartAt = updateNow().addingTimeInterval(30)
            checkForAutomaticUpdateIfDue()
        }
        if !usesLegacyOverride && profile.connectOnLaunch && proxy.status != .recoveryNeeded {
            if canConnect {
                connect()
            } else {
                let guidance = profile.tunnel.enabled ? "请先在高级设置中关闭 TUN。" : "请检查当前配置的服务器、端口和登录信息。"
                notice = Notice(title: "无法自动连接", message: guidance)
                showWindow?()
            }
        }
    }

    func loadActiveProfile() throws {
        if let id = store.activeID { try loadProfile(id, select: false) } else { newProfile() }
    }

    func chooseProfile(_ id: UUID) {
        guard canEditProfile, profileID != id else { return }
        perform("切换配置失败") { try loadProfile(id, select: true) }
    }

    func newProfile() {
        guard canEditProfile else { return }
        archiveSessionPresentation()
        retireCurrentDraft()
        clearScratchDirectory()
        profile = ConnectionProfile()
        profileName = store.profiles.isEmpty ? "默认" : "新配置"
        profileID = nil
        usesLegacyOverride = false
        rememberCredentials = false
        authenticationMethods = []
        appliedAuthenticationMethod = nil
    }

    @discardableResult
    func saveProfile(name: String? = nil, copy: Draft? = nil) -> Bool {
        guard canEditProfile else { return false }
        archiveSessionPresentation()
        let previousKey = selectedKey
        do {
            let selectedName = name ?? profileName
            let draft = copy ?? Draft(profile: profile, rememberCredentials: rememberCredentials)
            let target = copy == nil ? profileID : nil
            let deviceData = target == nil ? scratchDeviceData(for: draft.profile) : nil
            let id = try store.save(draft.profile, name: selectedName, id: target,
                                    rememberCredentials: draft.rememberCredentials, makeActive: true,
                                    deviceDataSource: deviceData)
            if copy != nil {
                authenticationMethods = []
                appliedAuthenticationMethod = nil
                profile = draft.profile
                rememberCredentials = draft.rememberCredentials
                retireCurrentDraft()
            }
            profileID = id
            // 临时草稿第一次保存后沿用原有日志；“另存为”是另一份配置，从空开始。
            if copy == nil, case .draft = previousKey {
                movePresentation(from: previousKey, to: .saved(id))
            }
            usesLegacyOverride = false
            clearScratchDirectory()
            profileName = store.profiles.first(where: { $0.id == id })?.name ?? selectedName
            return true
        } catch {
            report("保存配置失败", error)
            return false
        }
    }

    func deleteProfile(_ id: UUID) {
        guard canEditProfile, profileID == id else { return }
        perform("删除配置失败") {
            archiveSessionPresentation()
            try store.remove(id)
            removePresentation(for: .saved(id))
            newProfile()
            try loadActiveProfile()
        }
    }

    func didImportProfiles() {
        guard canEditProfile, hasEmptyDraft else { return }
        perform("载入导入的配置失败") { try loadActiveProfile() }
    }

    private func loadProfile(_ id: UUID, select: Bool) throws {
        let loaded = try store.load(id)
        if select { try store.select(id) }
        archiveSessionPresentation()
        retireCurrentDraft()
        clearScratchDirectory()
        appliedAuthenticationMethod = nil
        profile = loaded
        profileID = id
        usesLegacyOverride = false
        profileName = store.profiles.first(where: { $0.id == id })?.name ?? "默认"
        rememberCredentials = store.profiles.first(where: { $0.id == id })?.rememberCredentials ?? false
        authenticationMethods = []
    }

    func connect() {
        guard canConnect else { return }
        perform("启动连接失败") {
            var current = try runtimeProfile()
            current.server = current.server.trimmingCharacters(in: .whitespacesAndNewlines)
            current.username = current.username.trimmingCharacters(in: .whitespacesAndNewlines)
            current.authType = current.authType.trimmingCharacters(in: .whitespacesAndNewlines)
            archiveSessionPresentation()
            let owner = selectedKey
            storePresentation(Presentation(state: .starting), for: owner)
            sessionOwner = owner
            session.clearLogs()
            runningProfile = current
            connectionID = UUID()
            attemptedAutomaticProxy = false
            session.connect(current)
        }
    }

    func disconnect() {
        proxyEnableTask?.cancel()
        session.disconnect()
    }

    var proxyAddresses: String {
        guard session.state == .running, let profile = runningProfile else { return "" }
        return [("http", profile.httpPort), ("socks5", profile.socksPort)]
            .filter { $0.1 > 0 }.map { "\($0.0)://127.0.0.1:\($0.1)" }.joined(separator: "\n")
    }

    func queryAuthenticationMethods() {
        guard canEditProfile else { return }
        authenticationMethods = []
        let queriedProfile = profile
        useCore("查询认证方式失败") {
            var seen = Set<String>()
            self.authenticationMethods = try await self.utilities.authenticationMethods(for: queriedProfile)
                .filter { seen.insert($0.id).inserted }
            if self.authenticationMethods.isEmpty {
                self.notice = Notice(title: "没有可选认证方式", message: "可以手动填写服务商提供的认证类型和登录域。")
            }
        }
    }

    func applyAuthenticationMethod(_ method: AvailableAuthenticationMethod) {
        guard canEditProfile, profile.vpnProtocol == .aTrust else { return }
        profile.authType = method.authType
        profile.loginDomain = method.loginDomain
        profile.ssoLoginURL = profile.usesSSO ? method.loginUrl : ""
        appliedAuthenticationMethod = method
    }

    func clearAuthenticationMethods() {
        authenticationMethods = []
        guard let method = appliedAuthenticationMethod else { return }
        appliedAuthenticationMethod = nil
        var updated = profile
        if updated.authType == method.authType { updated.authType = "" }
        if updated.loginDomain == method.loginDomain { updated.loginDomain = "" }
        if updated.ssoLoginURL == method.loginUrl { updated.ssoLoginURL = "" }
        profile = updated
    }

    func setDeviceTrusted(_ trusted: Bool) {
        guard canEditProfile, profile.vpnProtocol == .aTrust else { return }
        useCore(trusted ? "设备授信失败" : "取消设备授信失败") {
            try await self.utilities.changeDeviceTrust(trusted, profile: try self.runtimeProfile())
            self.notice = Notice(title: trusted ? "设备已授信" : "设备授信已取消", message: "")
        }
    }

    func clearDeviceData() {
        guard canEditProfile, profile.vpnProtocol == .aTrust else { return }
        perform("清除设备数据失败") {
            let path = try runtimeProfile().clientDataFile
            guard FileManager.default.fileExists(atPath: path) else { return }
            try FileManager.default.removeItem(atPath: path)
        }
    }

    private func useCore(_ title: String, operation: @escaping @MainActor () async throws -> Void) {
        isUsingCoreUtility = true
        coreTask = Task {
            do { try await operation() } catch { if !isQuitting { report(title, error) } }
            isUsingCoreUtility = false
            coreTask = nil
            finishTerminationIfPossible()
        }
    }

    private func runtimeProfile() throws -> ConnectionProfile {
        if let id = profileID { return try store.withRuntimePaths(profile, for: id) }
        var current = profile
        if profile.vpnProtocol == .aTrust {
            let identity = deviceIdentity(for: profile)
            if scratchIdentity != identity { clearScratchDirectory() }
            if scratchDirectory == nil {
                let directory = FileManager.default.temporaryDirectory
                    .appendingPathComponent("ez4connect-\(UUID().uuidString)", isDirectory: true)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                        attributes: [.posixPermissions: 0o700])
                scratchDirectory = directory
                scratchIdentity = identity
            }
            current.clientDataFile = scratchDirectory?.appendingPathComponent("client-data.json").path ?? ""
        }
        current.diagnosticsDirectory = store.directory.appendingPathComponent("Diagnostics", isDirectory: true)
        return current
    }

    private func deviceIdentity(for profile: ConnectionProfile) -> [String] {
        [profile.server.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
         String(profile.serverPort == 0 ? 443 : profile.serverPort), profile.loginDomain, profile.authType,
         profile.username, profile.phoneCountryCode, profile.phoneNumber]
    }

    private func scratchDeviceData(for profile: ConnectionProfile) -> URL? {
        guard profile.vpnProtocol == .aTrust, scratchIdentity == deviceIdentity(for: profile),
              let url = scratchDirectory?.appendingPathComponent("client-data.json"),
              FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url
    }

    private func clearScratchDirectory() {
        if let scratchDirectory { try? FileManager.default.removeItem(at: scratchDirectory) }
        scratchDirectory = nil
        scratchIdentity = nil
    }

    func setSilentStart(_ value: Bool) {
        perform("保存启动偏好失败") { try store.setSilentStart(value) }
    }

    func setConnectionOption(_ keyPath: WritableKeyPath<ConnectionProfile, Bool>, value: Bool) {
        guard canEditProfile else { return }
        perform("保存连接设置失败") {
            if let id = profileID, !usesLegacyOverride {
                try store.setConnectionOption(keyPath, value: value, id: id)
            }
            profile[keyPath: keyPath] = value
        }
    }

    func setLoginItem(_ enabled: Bool) {
        perform("更新登录项失败") { try loginItem.setEnabled(enabled) }
    }

    var canInstallAvailableAppUpdate: Bool {
        availableAppUpdate?.appcastURL != nil && updateInstaller.hasPublicKey
    }

    private var updateRecordKey: String { "updateCheckRecord.\(updateChecker.architecture.rawValue)" }

    private func saveUpdateRecord() {
        if let data = try? JSONEncoder().encode(updateRecord) {
            updateDefaults?.set(data, forKey: updateRecordKey)
        }
    }

    func setAutomaticUpdateChecksEnabled(_ value: Bool) {
        perform("保存更新偏好失败") { try store.setAutomaticUpdateChecksEnabled(value) }
        if !store.automaticUpdateChecksEnabled && !isCheckingUpdatesManually { updateTask?.cancel() }
        checkForAutomaticUpdateIfDue()
    }

    /// 启动、计时器和系统唤醒共用到期判断；唤醒时不补发多次检查。
    func checkForAutomaticUpdateIfDue() {
        updateScheduleTask?.cancel()
        updateScheduleTask = nil
        guard let startAt = automaticUpdateStartAt, store.automaticUpdateChecksEnabled,
              !isQuitting, !isCheckingUpdates else { return }

        let now = updateNow()
        let due = max(startAt, updateRecord.nextCheckAt ?? startAt)
        if due <= now {
            startUpdateCheck(manually: false)
        } else {
            let delay = min(due.timeIntervalSince(now), Self.updateInterval)
            updateScheduleTask = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                guard !Task.isCancelled else { return }
                self?.checkForAutomaticUpdateIfDue()
            }
        }
    }

    func checkUpdates() {
        guard !isQuitting else { return }
        if let until = updateRecord.rateLimitUntil, until > updateNow() {
            updateResult = .rateLimited(retryAfter: until)
            return
        }
        startUpdateCheck(manually: true)
    }

    private func startUpdateCheck(manually: Bool) {
        if manually { isCheckingUpdatesManually = true }
        // 只有重新开始查询时才清理已过期的限流提示，已知新版独立保留。
        if manually {
            updateResult = nil
        } else if case .rateLimited = updateResult {
            updateResult = nil
        }
        guard !isCheckingUpdates else { return }
        isCheckingUpdates = true
        if !manually {
            // 即使应用在请求中被退出，下次启动也不会立即重试。
            updateRecord.nextCheckAt = updateNow().addingTimeInterval(Self.updateRetryInterval)
            saveUpdateRecord()
        }
        updateTask = Task { [self] in
            defer {
                let needsManualCheck = Task.isCancelled && isCheckingUpdatesManually && !isQuitting
                isCheckingUpdatesManually = false
                isCheckingUpdates = false
                updateTask = nil
                if needsManualCheck { checkUpdates() }
                checkForAutomaticUpdateIfDue()
                finishTerminationIfPossible()
            }
            let result = await updateChecker.check(installedAppVersion: appVersion)
            guard !Task.isCancelled else { return }
            applyUpdateResult(result)
        }
    }

    private func applyUpdateResult(_ result: UpdateChecker.ApplicationUpdate) {
        let now = updateNow()
        updateRecord.rateLimitUntil = nil
        var delay = Self.updateInterval
        switch result {
        case .available(let release):
            availableAppUpdate = release
            knownUpdateVersion = release.version
            updateResult = result
        case .upToDate, .noCompatibleRelease:
            availableAppUpdate = nil
            knownUpdateVersion = nil
            updateResult = result
        case .rateLimited(let retryAfter):
            delay = retryAfter.map { max($0.timeIntervalSince(now), 60) } ?? Self.updateRetryInterval
            updateRecord.rateLimitUntil = now.addingTimeInterval(delay)
            if isCheckingUpdatesManually { updateResult = result }
        case .accessDenied, .invalidInstalledVersion, .unavailable:
            delay = Self.updateRetryInterval
            if isCheckingUpdatesManually { updateResult = result }
        }
        updateRecord.knownVersion = knownUpdateVersion
        updateRecord.nextCheckAt = now.addingTimeInterval(delay)
        saveUpdateRecord()
    }

    func installAvailableAppUpdate() {
        guard !isQuitting, canInstallAvailableAppUpdate, let release = availableAppUpdate else { return }
        do {
            try updateInstaller.install(release)
        } catch {
            // 按钮动作会先关闭提示，下一轮再展示错误，避免被 SwiftUI 的 alert 复位覆盖。
            let message = error.localizedDescription
            Task { @MainActor [weak self] in
                self?.notice = Notice(title: "无法开始安装更新", message: message)
                self?.showWindow?()
            }
        }
    }

    func enableProxy(confirmedConflicts: [SystemProxyConflict]? = nil) {
        guard let connectionID, let profile = runningProfile, session.state == .running,
              proxy.status == .inactive, !isChangingProxy, !isQuitting else { return }
        isChangingProxy = true
        proxyEnableTask = Task { [self] in
            do {
                try await proxy.enable(httpPort: profile.httpPort, socksPort: profile.socksPort,
                                       bypass: profile.proxyBypass, confirmedConflicts: confirmedConflicts)
                ownsProxyChanges = true
            } catch SystemProxyError.conflict(let conflicts) {
                if self.connectionID == connectionID, session.state == .running, !isQuitting {
                    let names = Set(conflicts.map { $0.serviceName ?? $0.serviceID }).sorted()
                    notice = Notice(title: "替换系统代理？",
                                    message: "以下网络服务已有代理设置：\(names.joined(separator: "、"))。",
                                    actionTitle: "替换代理", action: { [weak self] in
                        guard self?.connectionID == connectionID else { return }
                        self?.enableProxy(confirmedConflicts: conflicts)
                    })
                    showWindow?()
                }
            } catch {
                ownsProxyChanges = proxy.status == .recoveryNeeded || proxy.status == .active
                if error is CancellationError {
                    attemptedAutomaticProxy = false
                } else if !isQuitting {
                    report("设置系统代理失败", error)
                    showWindow?()
                }
            }
            proxyEnableTask = nil
            isChangingProxy = false
            sessionDidChange()
        }
    }

    func restoreProxy() {
        guard !isChangingProxy else { return }
        proxyRestoreRequested = false
        proxyRestoreFailed = false
        isChangingProxy = true
        Task {
            do {
                try await proxy.restore()
                ownsProxyChanges = false
            } catch {
                proxyRestoreFailed = true
                report("系统代理恢复失败", error)
                showWindow?()
            }
            isChangingProxy = false
            finishTerminationIfPossible()
        }
    }

    private func sessionDidChange() {
        if session.state != .running { proxyEnableTask?.cancel() }
        if session.state == .running, runningProfile?.autoSystemProxy == true,
           !attemptedAutomaticProxy, !isQuitting {
            attemptedAutomaticProxy = true
            if proxy.status == .inactive {
                enableProxy()
            } else if case .unavailable = proxy.status {
                notice = Notice(title: "未能设置系统代理", message: "代理恢复记录不可用，请在 macOS 网络设置中查看当前代理。")
                showWindow?()
            }
        }
        if !session.isActive {
            archiveSessionPresentation()
            if session.state == .failed, runningProfile?.connectOnLaunch == true, store.silentStart { showWindow?() }
            connectionID = nil
            runningProfile = nil
            if ownsProxyChanges && !proxyRestoreFailed { proxyRestoreRequested = true }
            if proxyRestoreRequested && !isChangingProxy { restoreProxy() }
        }
        finishTerminationIfPossible()
    }

    func requestTermination(reply: @escaping (Bool) -> Void) -> NSApplication.TerminateReply {
        if isQuitting { return .terminateLater }
        updateScheduleTask?.cancel()
        updateScheduleTask = nil
        if !session.isActive, !isUsingCoreUtility, !isCheckingUpdates, !isChangingProxy, !ownsProxyChanges {
            clearScratchDirectory()
            return .terminateNow
        }
        isQuitting = true
        terminationReply = reply
        coreTask?.cancel()
        updateTask?.cancel()
        disconnect()
        Task { @MainActor in finishTerminationIfPossible() }
        return .terminateLater
    }

    private func finishTerminationIfPossible() {
        guard isQuitting, !session.isActive, !isUsingCoreUtility, !isCheckingUpdates, !isChangingProxy,
              let reply = terminationReply else { return }
        if ownsProxyChanges && !skipProxyRestoreOnQuit {
            if !proxyRestoreFailed {
                restoreProxy()
                return
            }
            terminationReply = nil
            isQuitting = false
            checkForAutomaticUpdateIfDue()
            reply(false)
            notice = Notice(title: "退出前未能恢复系统代理", message: "可以重试恢复，或保留恢复记录并退出。",
                            actionTitle: "保留记录并退出", action: { [weak self] in
                self?.skipProxyRestoreOnQuit = true
                NSApp.terminate(nil)
            })
            showWindow?()
            return
        }
        terminationReply = nil
        clearScratchDirectory()
        reply(true)
    }

    private func perform(_ title: String, _ operation: () throws -> Void) {
        do { try operation() } catch { report(title, error) }
    }

    // MARK: - 按配置归属的展示缓存

    private var selectedKey: ProfileKey {
        if let profileID { return .saved(profileID) }
        return .draft(draftID)
    }

    /// 会话结束或切走时兜底归档；活动会话的日志仍直接读实时数据。
    private func archiveSessionPresentation() {
        guard let owner = sessionOwner, !session.isActive else { return }
        sessionOwner = nil
        storePresentation(
            Presentation(state: session.state, error: session.lastError, logs: session.logs),
            for: owner
        )
    }

    private func storePresentation(_ presentation: Presentation, for key: ProfileKey) {
        var bounded = presentation
        if bounded.logs.count > Self.maximumCachedLogLines {
            bounded.logs.removeFirst(bounded.logs.count - Self.maximumCachedLogLines)
        }
        presentations[key] = bounded
        presentationOrder.removeAll { $0 == key }
        presentationOrder.append(key)
        while presentationOrder.count > Self.maximumCachedProfiles {
            guard let index = presentationOrder.firstIndex(where: { $0 != selectedKey && $0 != sessionOwner }) else {
                break
            }
            presentations.removeValue(forKey: presentationOrder.remove(at: index))
        }
    }

    private func removePresentation(for key: ProfileKey) {
        presentations.removeValue(forKey: key)
        presentationOrder.removeAll { $0 == key }
    }

    private func movePresentation(from source: ProfileKey, to destination: ProfileKey) {
        guard let presentation = presentations[source] else { return }
        removePresentation(for: source)
        storePresentation(presentation, for: destination)
    }

    /// 离开临时草稿后不再保留其展示身份，下一次草稿必然从空记录开始。
    private func retireCurrentDraft() {
        guard profileID == nil else { return }
        removePresentation(for: .draft(draftID))
        draftID = UUID()
    }

    private func report(_ title: String, _ error: Error) {
        notice = Notice(title: title, message: error.localizedDescription)
    }
}
