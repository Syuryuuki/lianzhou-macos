import Foundation

struct AvailableAuthenticationMethod: Codable, Identifiable, Equatable, Sendable {
    let authName: String
    let authType: String
    let loginDomain: String
    let loginUrl: String

    // 旧版列表没有稳定 ID，用四个字段组成可重复计算的标识。
    var id: String {
        [authName, authType, loginDomain, loginUrl].joined(separator: "\u{1F}")
    }

    init(authName: String, authType: String, loginDomain: String, loginUrl: String) {
        self.authName = authName
        self.authType = authType
        self.loginDomain = loginDomain
        self.loginUrl = loginUrl
    }
}

extension AvailableAuthenticationMethod {
    private enum CodingKeys: String, CodingKey {
        case authName, authType, loginDomain, loginUrl
    }

    // 旧版对缺失或非字符串字段取空值，解析行为保持一致。
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        authName = (try? container.decode(String.self, forKey: .authName)) ?? ""
        authType = (try? container.decode(String.self, forKey: .authType)) ?? ""
        loginDomain = (try? container.decode(String.self, forKey: .loginDomain)) ?? ""
        loginUrl = (try? container.decode(String.self, forKey: .loginUrl)) ?? ""
    }
}

/// 一次性核心命令：获取认证方式、读取版本、设置设备授信。
/// 只传递旧版使用的参数，不读取或记录账号密码、证书和回跳内容。
@MainActor
final class CoreUtilities {
    enum OperationError: LocalizedError, Equatable {
        case unsupportedProtocol
        case missingServer
        case invalidPort
        case invalidText
        case missingClientData
        case missingCore
        case launchFailed
        case timedOut
        case cancelled
        case outputTooLarge
        case exitFailure(Int32)
        case invalidVersion
        case invalidAuthenticationMethods
        case deviceTrustFailed(Bool)

        var errorDescription: String? {
            switch self {
            case .unsupportedProtocol: "获取认证方式和设备授信仅支持 aTrust。"
            case .missingServer: "请输入服务器地址。"
            case .invalidPort: "服务器端口超出允许范围。"
            case .invalidText: "服务器地址或设备数据路径不能包含换行或空字符。"
            case .missingClientData: "找不到设备数据文件，请先完成一次 aTrust 登录。"
            case .missingCore: "找不到包内可执行的 zju-connect 核心。"
            case .launchFailed: "无法启动 zju-connect 核心。"
            case .timedOut: "核心运行超时，请稍后重试。"
            case .cancelled: "操作已取消。"
            case .outputTooLarge: "核心输出过长，已停止处理。"
            case .exitFailure(let status): "核心运行失败（状态 \(status)）。"
            case .invalidVersion: "无法解析核心版本号。"
            case .invalidAuthenticationMethods: "服务器没有返回有效的认证方式列表。"
            case .deviceTrustFailed(let trusted): trusted ? "设置授信设备失败。" : "取消授信设备失败。"
            }
        }
    }

    nonisolated static let maximumOutputBytes = 64 * 1024

    let coreURL: URL?
    let timeout: Duration

    init(coreURL: URL? = nil, timeout: Duration = .seconds(30)) {
        self.coreURL = coreURL
        self.timeout = timeout
    }

    /// 对应旧版 AuthInfoWindow：`-protocol atrust -server <host> -port <port> -auth-info`。
    func authenticationMethods(for profile: ConnectionProfile) async throws -> [AvailableAuthenticationMethod] {
        guard profile.vpnProtocol == .aTrust else { throw OperationError.unsupportedProtocol }
        let server = try validatedServer(profile.server)
        // 0 表示沿用核心默认端口 443，与普通连接和设备授信一致。
        guard (0...65535).contains(profile.serverPort) else { throw OperationError.invalidPort }
        var arguments = ["-protocol", "atrust", "-server", server]
        if profile.serverPort != 0 { arguments += ["-port", String(profile.serverPort)] }
        arguments.append("-auth-info")
        let spec = try operationSpec(arguments)
        let output = try await run(spec)
        guard output.status == 0 else { throw OperationError.exitFailure(output.status) }

        let decoder = JSONDecoder()
        if !output.stdout.isEmpty,
           let methods = try? decoder.decode([AvailableAuthenticationMethod].self, from: output.stdout) {
            return methods
        }
        if !output.stderr.isEmpty,
           let methods = try? decoder.decode([AvailableAuthenticationMethod].self, from: output.stderr) {
            return methods
        }
        throw OperationError.invalidAuthenticationMethods
    }

    /// 对应旧版 CoreExecutable::version：读取 stdout 的 `ZJU Connect v...`，stderr 不得有内容。
    func version() async throws -> String {
        let output = try await run(try operationSpec(["-version"]))
        guard output.status == 0 else { throw OperationError.exitFailure(output.status) }
        guard output.stderr.isEmpty,
              let text = String(data: output.stdout, encoding: .utf8) else {
            throw OperationError.invalidVersion
        }
        let prefix = "ZJU Connect v"
        guard text.hasPrefix(prefix) else { throw OperationError.invalidVersion }
        let version = String(text.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !version.isEmpty else { throw OperationError.invalidVersion }
        return version
    }

    /// 对应旧版 DeviceTrust::set：使用该配置自己的 client-data 文件授信或取消授信。
    func changeDeviceTrust(_ trusted: Bool, profile: ConnectionProfile) async throws {
        guard profile.vpnProtocol == .aTrust else { throw OperationError.unsupportedProtocol }
        let server = try validatedServer(profile.server)
        guard (0...65535).contains(profile.serverPort) else { throw OperationError.invalidPort }
        let clientDataFile = profile.clientDataFile.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clientDataFile.isEmpty else { throw OperationError.missingClientData }
        guard !clientDataFile.utf8.contains(where: { $0 == 0 || $0 == 10 || $0 == 13 }) else {
            throw OperationError.invalidText
        }

        var arguments = ["-protocol", "atrust", "-server", server]
        if profile.serverPort != 0 { arguments += ["-port", String(profile.serverPort)] }
        arguments += [
            "-client-data-file", clientDataFile,
            trusted ? "-trust-device" : "-untrust-device",
        ]
        let output = try await run(try operationSpec(arguments))
        guard output.status == 0 else { throw OperationError.exitFailure(output.status) }

        let expected = trusted ? "Device trusted successfully" : "Device untrusted successfully"
        guard output.stderr.range(of: Data(expected.utf8)) != nil else {
            throw OperationError.deviceTrustFailed(trusted)
        }
    }

    private func validatedServer(_ raw: String) throws -> String {
        let server = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !server.isEmpty else { throw OperationError.missingServer }
        guard !server.utf8.contains(where: { $0 == 0 || $0 == 10 || $0 == 13 }) else {
            throw OperationError.invalidText
        }
        return server
    }

    private func operationSpec(_ arguments: [String]) throws -> CoreLaunchSpec {
        do {
            return try CoreLaunchSpec(operationArguments: arguments, coreURL: coreURL)
        } catch let error as CoreLaunchSpec.LaunchError {
            switch error {
            case .missingCore: throw OperationError.missingCore
            case .invalidText: throw OperationError.invalidText
            default: throw OperationError.launchFailed
            }
        } catch {
            throw OperationError.launchFailed
        }
    }

    private func run(_ spec: CoreLaunchSpec) async throws -> CoreOperation.Output {
        try await CoreOperation(
            timeout: timeout,
            maximumBytes: Self.maximumOutputBytes
        ).run(spec)
    }

    /// 单次子进程会话。两个管道分别有上限；退出、超时和任务取消都只结束一次。
    @MainActor
    private final class CoreOperation {
        struct Output {
            let stdout: Data
            let stderr: Data
            let status: Int32
        }

        private let timeout: Duration
        private let maximumBytes: Int
        private var continuation: CheckedContinuation<Output, Error>?
        private var runner: CoreProcessRunner?
        private var timeoutTask: Task<Void, Never>?
        private var stdout = Data()
        private var stderr = Data()
        private var overflowed = false
        private var pendingError: OperationError?
        private var didRequestStop = false

        init(timeout: Duration, maximumBytes: Int) {
            self.timeout = timeout
            self.maximumBytes = maximumBytes
        }

        func run(_ spec: CoreLaunchSpec) async throws -> Output {
            if Task.isCancelled { throw OperationError.cancelled }
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Output, any Error>) in
                    guard !Task.isCancelled else {
                        continuation.resume(throwing: OperationError.cancelled)
                        return
                    }
                    self.continuation = continuation
                    let runner = CoreProcessRunner(runID: UUID()) { [weak self] _, event in
                        self?.receive(event)
                    }
                    self.runner = runner
                    do {
                        try runner.start(spec)
                    } catch {
                        failBeforeStart()
                        return
                    }
                    startTimeout()
                }
            } onCancel: {
                Task { @MainActor [weak self] in
                    self?.requestStop(.cancelled)
                }
            }
        }

        private func startTimeout() {
            let timeout = timeout
            timeoutTask = Task { @MainActor [weak self] in
                do {
                    try await Task.sleep(for: timeout)
                } catch {
                    return
                }
                self?.requestStop(.timedOut)
            }
        }

        /// 先记录原因并及时停止核心；真正的完成信号仍由 `.exited` 给出。
        private func requestStop(_ error: OperationError) {
            guard continuation != nil else { return }
            if pendingError == nil { pendingError = error }
            guard !didRequestStop else { return }
            didRequestStop = true
            timeoutTask?.cancel()
            timeoutTask = nil
            runner?.stop()
        }

        private func receive(_ event: CoreProcessRunner.Event) {
            guard continuation != nil else { return }
            switch event {
            case .bytes(let stream, let bytes):
                append(bytes, to: stream)
            case .endOfOutput, .warning, .callbackWriteFailed:
                break
            case .exited(let termination):
                finishAfterExit(status: termination.status)
            }
        }

        private func append(_ bytes: Data, to stream: CoreProcessRunner.Stream) {
            guard !overflowed else { return }
            let didOverflow: Bool
            switch stream {
            case .stdout:
                didOverflow = append(bytes, to: &stdout)
            case .stderr:
                didOverflow = append(bytes, to: &stderr)
            }
            if didOverflow { requestStop(.outputTooLarge) }
        }

        private func append(_ bytes: Data, to data: inout Data) -> Bool {
            let remaining = maximumBytes - data.count
            guard remaining > 0 else {
                overflowed = true
                return true
            }
            if bytes.count > remaining {
                data.append(bytes.prefix(remaining))
                overflowed = true
                return true
            }
            data.append(bytes)
            return false
        }

        /// 只有在子进程确实退出后才恢复调用方；迟到的回调因 continuation 已清空而忽略。
        private func finishAfterExit(status: Int32) {
            guard let continuation else { return }
            self.continuation = nil
            timeoutTask?.cancel()
            timeoutTask = nil
            runner = nil
            if let pendingError {
                continuation.resume(throwing: pendingError)
            } else if overflowed {
                continuation.resume(throwing: OperationError.outputTooLarge)
            } else {
                continuation.resume(returning: Output(
                    stdout: stdout, stderr: stderr, status: status
                ))
            }
        }

        /// 核心尚未启动成功时不会再有 `.exited`，只能立即返回启动错误。
        private func failBeforeStart() {
            guard let continuation else { return }
            self.continuation = nil
            timeoutTask?.cancel()
            timeoutTask = nil
            runner = nil
            continuation.resume(throwing: OperationError.launchFailed)
        }
    }
}
