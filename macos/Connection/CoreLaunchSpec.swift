import Foundation

struct CoreLaunchSpec {
    let executableURL: URL
    let arguments: [String]
    let environment: [String: String]
    let summary: String

    init(
        profile: ConnectionProfile,
        coreURL: URL? = nil,
        bundleURL: URL = Bundle.main.bundleURL,
        inheritedEnvironment: [String: String] = ProcessInfo.processInfo.environment,
        graphFile: URL? = nil
    ) throws {
        executableURL = try Self.executable(coreURL, bundleURL: bundleURL)
        guard !profile.tunnel.enabled else { throw LaunchError.tunRequiresValidation }
        if profile.usesCertificate && !FileManager.default.isReadableFile(atPath: profile.certFile) {
            throw LaunchError.missingCertificate
        }
        if profile.usesPhone && (profile.phoneCountryCode.isEmpty || profile.phoneNumber.isEmpty) {
            throw LaunchError.missingPhone
        }

        let fields = [profile.server, profile.username, profile.password, profile.loginDomain,
                      profile.authType, profile.phoneCountryCode, profile.phoneNumber,
                      profile.totpSecret, profile.certFile, profile.certPassword, profile.clientDataFile,
                      profile.proxy.shadowsocksURL, profile.proxy.dialDirectProxy]
        guard fields.allSatisfy({ !$0.utf8.contains(where: { $0 == 0 || $0 == 10 || $0 == 13 }) }) else {
            throw LaunchError.invalidText
        }
        let server = profile.server.trimmingCharacters(in: .whitespaces)
        guard !server.isEmpty else { throw LaunchError.missingServer }
        guard [profile.serverPort, profile.httpPort, profile.socksPort]
            .allSatisfy({ (0...65535).contains($0) }) else { throw LaunchError.invalidPort }

        // 提供路径后，核心把图片写给当前会话。独立的参数测试不需要落盘。
        var arguments = ["-protocol", profile.vpnProtocol.rawValue, "-graph-code-file", graphFile?.path ?? "/dev/null"]
        func option(_ name: String, _ value: String) {
            if !value.isEmpty { arguments += [name, value] }
        }
        func flag(_ name: String, _ enabled: Bool) {
            if enabled { arguments.append(name) }
        }
        var ssoMethod: SSOLoginMethod?
        if profile.vpnProtocol == .aTrust {
            let authType = profile.authType.trimmingCharacters(in: .whitespaces)
            ssoMethod = SSOLoginMethod(authType: authType)
            if !authType.isEmpty {
                let qualifiedType: String
                if let ssoMethod {
                    qualifiedType = "auth/" + ssoMethod.rawValue
                } else {
                    qualifiedType = authType.hasPrefix("auth/") ? authType : "auth/" + authType
                }
                arguments += ["-auth-type", qualifiedType]
            }
            option("-client-data-file", profile.clientDataFile)
            option("-login-domain", profile.loginDomain.trimmingCharacters(in: .whitespaces))
            if profile.behavior.updateBestNodesInterval != 300 {
                option("-update-best-nodes-interval", String(profile.behavior.updateBestNodesInterval))
            }
        } else {
            flag("-disable-multi-line", profile.behavior.disableMultiLine)
            flag("-disable-zju-config", profile.behavior.disableZJUConfig)
            flag("-skip-domain-resource", profile.behavior.skipDomainResource)
            option("-custom-proxy-domain", profile.proxy.customDomains)
        }
        // SSO 的回跳地址与交给核心的服务器需要使用同一主机名。
        option("-server", ssoMethod == nil ? server : (SSOLoginRequest.canonicalHost(server) ?? server))
        if profile.serverPort != 0 { option("-port", String(profile.serverPort)) }

        option("-remote-dns-server", profile.dns.automatic ? "auto" : profile.dns.primary)
        if profile.dns.ttl != 3600 { option("-dns-ttl", String(profile.dns.ttl)) }
        option("-secondary-dns-server", profile.dns.secondary)
        option("-local-dns-server", profile.dns.localServer)
        option("-dns-server-bind", profile.dns.listen)
        flag("-disable-keep-alive", profile.behavior.disableKeepAlive)
        option("-keep-alive-url", profile.behavior.keepAliveURL)
        option("-bind-interface", profile.behavior.bindInterface)
        flag("-auto-detect-interface", profile.behavior.autoDetectInterface)
        flag("-disable-remote-dns", profile.dns.disableRemote)
        flag("-disable-server-config", profile.behavior.disableServerConfig)
        flag("-proxy-all", profile.proxy.all)
        flag("-tcp-tunnel-mode", profile.tunnel.tcpMode)
        flag("-debug-dump", profile.debug.detailedOutput)

        let bindHost = profile.proxy.outsideAccess ? "[::]" : "127.0.0.1"
        arguments += ["-socks-bind", "\(bindHost):\(profile.socksPort)", "-http-bind", "\(bindHost):\(profile.httpPort)"]
        option("-tcp-port-forwarding", profile.tunnel.tcpForwarding)
        option("-udp-port-forwarding", profile.tunnel.udpForwarding)
        option("-custom-dns", profile.dns.custom)

        let extra = profile.extraArguments.split(whereSeparator: \.isWhitespace).map(String.init)
        let managedFlags: Set<String> = [
            "protocol", "server", "port", "login-domain", "auth-type", "http-bind", "socks-bind",
            "username", "password", "cert-file", "cert-password", "totp-secret", "phone", "twf-id",
            "cas-ticket", "oauth2-code", "sid", "device-id", "sign-key", "shadowsocks-url", "dial-direct-proxy",
            "config", "graph-code-file", "client-data-file", "resource-file", "debug-pcap-file", "debug-tls-log-file",
            "auth-info", "trust-device", "untrust-device", "version", "tun-mode", "add-route", "dns-hijack", "fake-ip",
        ]
        guard !extra.contains("--"), !extra.contains(where: { argument in
            argument.hasPrefix("-") && managedFlags.contains(String(argument.drop(while: { $0 == "-" }).prefix(while: { $0 != "=" })))
        }) else { throw LaunchError.managedArguments }

        if profile.debug.capturePCAP || profile.debug.exportTLSKeys {
            guard let folder = profile.diagnosticsDirectory else { throw LaunchError.diagnosticsUnavailable }
            let runFolder = folder.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: runFolder, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            if profile.debug.capturePCAP { option("-debug-pcap-file", runFolder.appendingPathComponent("capture.pcap").path) }
            if profile.debug.exportTLSKeys { option("-debug-tls-log-file", runFolder.appendingPathComponent("tls.keys.log").path) }
        }

        var environment = Self.runtimeEnvironment(inheritedEnvironment)
        var credentialArguments: [String] = []
        func credential(_ name: String, _ value: String) {
            guard !value.isEmpty else { return }
            if profile.credentialsAsArguments {
                credentialArguments += ["-" + name, value]
            } else {
                environment["ZJU_CONNECT_" + name.uppercased().replacingOccurrences(of: "-", with: "_")] = value
            }
        }
        if profile.usesCertificate {
            credential("cert-file", profile.certFile)
            credential("cert-password", profile.certPassword)
        }
        if profile.vpnProtocol == .aTrust && !profile.phoneCountryCode.isEmpty && !profile.phoneNumber.isEmpty {
            credential("phone", "\(profile.phoneCountryCode)-\(profile.phoneNumber)")
        }
        if ssoMethod == nil && !profile.usesPhone {
            credential("username", profile.username)
            credential("password", profile.password)
        }
        credential("totp-secret", profile.totpSecret)
        credential("shadowsocks-url", profile.proxy.shadowsocksURL)
        credential("dial-direct-proxy", profile.proxy.dialDirectProxy)
        let launchArguments = credentialArguments + arguments + extra
        guard !launchArguments.contains(where: { $0.utf8.contains(0) }) else { throw LaunchError.invalidText }
        self.arguments = launchArguments
        self.environment = environment
        summary = "已启动核心（\(profile.vpnProtocol.rawValue)），等待连接。"
    }

    init(operationArguments: [String], coreURL: URL? = nil) throws {
        executableURL = try Self.executable(coreURL, bundleURL: Bundle.main.bundleURL)
        guard operationArguments.allSatisfy({ !$0.utf8.contains(0) }) else { throw LaunchError.invalidText }
        arguments = operationArguments
        environment = Self.runtimeEnvironment(ProcessInfo.processInfo.environment)
        summary = ""
    }

    private static func executable(_ coreURL: URL?, bundleURL: URL) throws -> URL {
        let url = coreURL ?? bundleURL.appendingPathComponent("Contents/MacOS/zju-connect", isDirectory: false)
        guard url.isFileURL,
              (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              FileManager.default.isExecutableFile(atPath: url.path) else { throw LaunchError.missingCore }
        return url
    }

    private static func runtimeEnvironment(_ inheritedEnvironment: [String: String]) -> [String: String] {
        // 只传基本运行环境，不传终端令牌、SSH agent 或旧核心配置。
        let runtimeKeys: Set<String> = ["HOME", "PATH", "TMPDIR", "LANG", "LC_ALL", "LC_CTYPE", "TZ"]
        return inheritedEnvironment.filter { runtimeKeys.contains($0.key) }
    }

    enum LaunchError: LocalizedError, Equatable {
        case missingCore, missingServer, invalidPort, invalidText
        case missingCertificate, missingPhone, managedArguments, diagnosticsUnavailable, tunRequiresValidation

        var errorDescription: String? {
            switch self {
            case .missingCore: "找不到包内可执行的 zju-connect 核心。"
            case .missingServer: "请输入服务器地址。"
            case .invalidPort: "服务器或代理端口超出允许范围。"
            case .invalidText: "连接配置不能包含换行或空字符。"
            case .missingCertificate: "请在连接设置中选择可读取的 P12 或 PFX 证书。"
            case .missingPhone: "请输入接收验证码的国家代码和手机号。"
            case .managedArguments: "请通过连接设置修改服务器、监听地址、认证或运行文件。额外参数不能覆盖这些选项。"
            case .diagnosticsUnavailable: "找不到诊断输出目录。请先保存连接配置。"
            case .tunRequiresValidation: "本预览版尚未通过 TUN 权限与退出验证，请关闭 TUN 后使用普通代理模式连接。"
            }
        }
    }
}
