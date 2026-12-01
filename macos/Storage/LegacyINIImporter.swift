import Darwin
import Foundation

/// 只读解析旧 Qt 版配置。只实现本项目实际用到的 QSettings INI 语义，
/// 不写入旧目录，也不执行旧版“恢复默认”的破坏性路径。
enum LegacyINIImporter {
    static let currentConfigVersion = 8
    static let defaultProfileName = "默认"
    static let overrideProfileName = "自定义配置"

    struct Preview: Equatable {
        struct Entry: Equatable {
            let legacyID: String
            let name: String
            let sourceURL: URL
            let profile: ConnectionProfile
            let clientDataURL: URL?
            let warnings: [String]
            /// 旧版副作用开关的原值，仅供设置向导提示；导入后的 profile 里都是关闭的。
            /// 默认值让按名称重建预览项时仍可构造，导入逻辑不读取这三项。
            var legacyConnectOnLaunch = false
            var legacyAutoSystemProxy = false
            var legacyCredentialsAsArguments = false
        }

        let sourceURL: URL
        let entries: [Entry]
        let activeLegacyID: String?
        /// nil 表示旧文件没有这个设置，不覆盖新版已有值。
        let silentStart: Bool?
        /// 只作提示，导入流程绝不注册登录项。
        let autoStartRequested: Bool
        let warnings: [String]
        let isOverride: Bool
    }

    enum ImportError: LocalizedError, Equatable {
        case notFound(URL)
        case unreadableFile(URL, String)
        case notLegacyConfiguration(URL)
        case noProfiles(URL)
        case invalidConfigPath

        var errorDescription: String? {
            switch self {
            case .notFound(let url):
                "找不到要导入的路径：\(url.path)"
            case .unreadableFile(let url, let reason):
                "无法读取旧配置 \(url.lastPathComponent)：\(reason)"
            case .notLegacyConfiguration(let url):
                "所选目录没有 config.ini、state.ini 或 profiles 配置：\(url.path)"
            case .noProfiles(let url):
                "所选目录没有可导入的旧配置：\(url.path)"
            case .invalidConfigPath:
                "已提供 --config-path，但缺少有效的配置路径。"
            }
        }
    }

    /// 从参数里取 `--config-path`，不修改旧文件，只作为一次性只读来源。
    static func configPath(from arguments: [String] = CommandLine.arguments) -> URL? {
        for (index, argument) in arguments.enumerated() {
            let value: String?
            if argument == "--config-path" {
                value = index + 1 < arguments.count ? arguments[index + 1] : nil
            } else if argument.hasPrefix("--config-path=") {
                value = String(argument.dropFirst("--config-path=".count))
            } else {
                value = nil
            }
            guard let value else { continue }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            return URL(fileURLWithPath: (trimmed as NSString).expandingTildeInPath).standardizedFileURL
        }
        return nil
    }

    /// 明确出现 `--config-path` 但空/缺值时抛错，避免调用方静默退回自动启动。
    /// 未出现该参数时返回 nil。
    static func previewOverride(arguments: [String] = CommandLine.arguments) throws -> Preview? {
        var foundArgument: (path: String?, exists: Bool) = (nil, false)
        for (index, argument) in arguments.enumerated() {
            if argument == "--config-path" {
                foundArgument = (index + 1 < arguments.count ? arguments[index + 1] : nil, true)
                break
            }
            if argument.hasPrefix("--config-path=") {
                foundArgument = (String(argument.dropFirst("--config-path=".count)), true)
                break
            }
        }
        guard foundArgument.exists else { return nil }
        let trimmed = (foundArgument.path ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw ImportError.invalidConfigPath }
        let url = URL(fileURLWithPath: (trimmed as NSString).expandingTildeInPath).standardizedFileURL
        return try preview(url: url, isOverride: true)
    }

    /// `url` 可以是单个 INI，也可以是包含 config.ini/state.ini/profiles 的目录。
    /// `deviceDataRoot` 由用户显式选择后才用于查找旧 client-data.json，不猜家目录。
    static func preview(
        url: URL,
        deviceDataRoot: URL? = nil,
        isOverride: Bool = false
    ) throws -> Preview {
        let fileURL = url.standardizedFileURL
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: fileURL.path, isDirectory: &isDirectory) else {
            throw ImportError.notFound(fileURL)
        }
        if isDirectory.boolValue {
            return try previewDirectory(
                root: fileURL,
                deviceDataRoot: deviceDataRoot,
                isOverride: isOverride
            )
        }
        return try previewFile(
            fileURL,
            deviceDataRoot: deviceDataRoot,
            isOverride: isOverride
        )
    }

    // MARK: - 新旧字段映射

    private static func previewFile(
        _ fileURL: URL,
        deviceDataRoot: URL?,
        isOverride: Bool
    ) throws -> Preview {
        guard FileManager.default.isReadableFile(atPath: fileURL.path) else {
            throw ImportError.unreadableFile(fileURL, "文件不可读")
        }
        let document = try readDocument(fileURL)
        let stem = fileURL.deletingPathExtension().lastPathComponent
        let isDefaultConfig = fileURL.lastPathComponent == "config.ini"
        let legacyID: String
        let name: String
        if isOverride {
            legacyID = "custom"
            name = stem.isEmpty ? overrideProfileName : stem
        } else if isDefaultConfig {
            legacyID = ""
            name = defaultProfileName
        } else {
            legacyID = stem.isEmpty ? "custom" : stem
            name = stem.isEmpty ? overrideProfileName : stem
        }

        let mapped = mapProfile(document)
        var warnings = mapped.warnings
        if isOverride {
            warnings.append("通过 --config-path 读取的配置只读导入，不会写回原文件。")
        }
        if mapped.legacyAutoStart == true {
            warnings.append(autoStartWarning)
        }
        let clientDataURL = findClientData(
            chosenRoot: fileURL.deletingLastPathComponent(),
            deviceDataRoot: deviceDataRoot,
            legacyID: legacyID
        )
        return Preview(
            sourceURL: fileURL,
            entries: [
                Preview.Entry(
                    legacyID: legacyID,
                    name: name,
                    sourceURL: fileURL,
                    profile: mapped.profile,
                    clientDataURL: clientDataURL,
                    warnings: warnings,
                    legacyConnectOnLaunch: mapped.legacyConnectOnLaunch,
                    legacyAutoSystemProxy: mapped.legacyAutoSystemProxy,
                    legacyCredentialsAsArguments: mapped.legacyCredentialsAsArguments
                ),
            ],
            activeLegacyID: legacyID,
            silentStart: nil,
            autoStartRequested: mapped.legacyAutoStart == true,
            warnings: warnings,
            isOverride: isOverride
        )
    }

    private static func previewDirectory(
        root: URL,
        deviceDataRoot: URL?,
        isOverride: Bool
    ) throws -> Preview {
        let fileManager = FileManager.default
        let configURL = root.appendingPathComponent("config.ini", isDirectory: false)
        let stateURL = root.appendingPathComponent("state.ini", isDirectory: false)
        let profilesURL = root.appendingPathComponent("profiles", isDirectory: true)

        var warnings: [String] = []
        var sources: [(legacyID: String, name: String, url: URL)] = []
        if isRegularFile(configURL) {
            sources.append(("", defaultProfileName, configURL))
        }

        var profilesIsDirectory: ObjCBool = false
        if fileManager.fileExists(atPath: profilesURL.path, isDirectory: &profilesIsDirectory) {
            if profilesIsDirectory.boolValue {
                let children: [URL]
                do {
                    children = try fileManager.contentsOfDirectory(
                        at: profilesURL,
                        includingPropertiesForKeys: [.isRegularFileKey, .isHiddenKey],
                        options: [.skipsHiddenFiles]
                    )
                } catch {
                    throw ImportError.unreadableFile(profilesURL, error.localizedDescription)
                }
                let profileFiles = children
                    .filter {
                        $0.pathExtension.lowercased() == "ini"
                            && $0.lastPathComponent.lowercased() != "state.ini"
                            && isRegularFile($0)
                    }
                    .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
                for profileURL in profileFiles {
                    let legacyID = profileURL.deletingPathExtension().lastPathComponent
                    sources.append((legacyID, legacyID, profileURL))
                }
            } else {
                warnings.append("profiles 不是目录，已跳过。")
            }
        }

        var stateDocument: QtINIFile?
        var stateWarnings: [String] = []
        if isRegularFile(stateURL) {
            do {
                stateDocument = try readDocument(stateURL)
                stateWarnings = stateDocument?.warnings ?? []
            } catch {
                warnings.append("state.ini 无法读取，活动配置和全局设置按缺失处理：\(error.localizedDescription)")
            }
        } else if fileManager.fileExists(atPath: stateURL.path) {
            warnings.append("state.ini 不是普通文件，已忽略。")
        }

        if sources.isEmpty && stateDocument == nil {
            if fileManager.fileExists(atPath: root.path, isDirectory: nil),
               !fileManager.fileExists(atPath: configURL.path),
               !fileManager.fileExists(atPath: profilesURL.path) {
                throw ImportError.notLegacyConfiguration(root)
            }
            throw ImportError.noProfiles(root)
        }
        if sources.isEmpty {
            throw ImportError.noProfiles(root)
        }

        return try finishDirectoryPreview(
            root: root,
            sources: sources,
            stateDocument: stateDocument,
            stateWarnings: stateWarnings + warnings,
            deviceDataRoot: deviceDataRoot,
            isOverride: isOverride
        )
    }

    private static func finishDirectoryPreview(
        root: URL,
        sources: [(legacyID: String, name: String, url: URL)],
        stateDocument: QtINIFile?,
        stateWarnings: [String],
        deviceDataRoot: URL?,
        isOverride: Bool
    ) throws -> Preview {
        var warnings = stateWarnings
        var entries: [Preview.Entry] = []
        var legacyAutoStart = false

        for source in sources {
            let document = try readDocument(source.url)
            let mapped = mapProfile(document)
            legacyAutoStart = legacyAutoStart || (mapped.legacyAutoStart == true)
            let clientDataURL = findClientData(
                chosenRoot: root,
                deviceDataRoot: deviceDataRoot,
                legacyID: source.legacyID
            )
            entries.append(
                Preview.Entry(
                    legacyID: source.legacyID,
                    name: source.name,
                    sourceURL: source.url,
                    profile: mapped.profile,
                    clientDataURL: clientDataURL,
                    warnings: document.warnings + mapped.warnings,
                    legacyConnectOnLaunch: mapped.legacyConnectOnLaunch,
                    legacyAutoSystemProxy: mapped.legacyAutoSystemProxy,
                    legacyCredentialsAsArguments: mapped.legacyCredentialsAsArguments
                )
            )
        }

        let duplicateNames = Dictionary(grouping: entries, by: \.name)
            .filter { $0.value.count > 1 }
            .keys
            .sorted()
        if !duplicateNames.isEmpty {
            warnings.append("导入项存在同名配置：\(duplicateNames.joined(separator: "、"))；导入前需要先处理重名。")
        }

        var activeLegacyID: String?
        var silentStart: Bool?
        var autoStartRequested = false
        if let stateDocument {
            if stateDocument.has("Global/SilentStart") {
                silentStart = stateDocument.bool("Global/SilentStart")
            }
            if stateDocument.has("Global/AutoStart") {
                autoStartRequested = stateDocument.bool("Global/AutoStart")
            } else {
                autoStartRequested = legacyAutoStart
            }
            if let rawActive = stateDocument.values["Profile/Active"] {
                let normalized = normalizeProfileID(rawActive)
                if let match = entries.first(where: { $0.legacyID == normalized })
                    ?? entries.first(where: { $0.legacyID == rawActive }) {
                    activeLegacyID = match.legacyID
                } else {
                    warnings.append("旧活动配置“\(rawActive)”不存在，导入后保持当前活动配置。")
                }
            } else if entries.contains(where: { $0.legacyID.isEmpty }) {
                activeLegacyID = ""
            }
        } else {
            autoStartRequested = legacyAutoStart
            if entries.contains(where: { $0.legacyID.isEmpty }) {
                activeLegacyID = ""
            }
        }
        if autoStartRequested {
            warnings.append(autoStartWarning)
        }

        return Preview(
            sourceURL: root,
            entries: entries,
            activeLegacyID: activeLegacyID,
            silentStart: silentStart,
            autoStartRequested: autoStartRequested,
            warnings: warnings,
            isOverride: isOverride
        )
    }

    private struct MappedProfile {
        let profile: ConnectionProfile
        let warnings: [String]
        let legacyAutoStart: Bool?
        let legacyConnectOnLaunch: Bool
        let legacyAutoSystemProxy: Bool
        let legacyCredentialsAsArguments: Bool
    }

    /// 旧设置名与字段的对应关系以 SettingsProfileLoader、DefaultSettings 和设置窗口为准。
    private static let mappedKeys: Set<String> = [
        "Common/ConfigVersion", "Common/AutoStart", "Common/ConnectAfterStart",
        "Common/CheckUpdateAfterStart", "Common/AutoSetProxy", "Common/ReconnectTime",
        "Common/AutoReconnect", "Common/NetworkReconnect", "Common/SystemProxyBypass",
        "Common/SuppressProxyOverrideWarning",
        "Credential/Username", "Credential/Password", "Credential/TOTPSecret",
        "Credential/CertFile", "Credential/CertPassword",
        "ZJUConnect/Protocol", "ZJUConnect/EasyConnectAuthType", "ZJUConnect/AuthType",
        "ZJUConnect/LoginDomain", "ZJUConnect/LoginURL", "ZJUConnect/ServerAddress",
        "ZJUConnect/ServerPort", "ZJUConnect/PhoneCountryCode", "ZJUConnect/PhoneNumber",
        "ZJUConnect/DNS", "ZJUConnect/DNSAuto", "ZJUConnect/SecondaryDNS",
        "ZJUConnect/DNSTTL", "ZJUConnect/DisableZJUDNS", "ZJUConnect/CustomDNS",
        "ZJUConnect/LocalDNSServer", "ZJUConnect/DNSServerBind",
        "ZJUConnect/OutsideAccess", "ZJUConnect/SOCKS5Port", "ZJUConnect/HTTPPort",
        "ZJUConnect/ShadowsocksURL", "ZJUConnect/DialDirectProxy", "ZJUConnect/ProxyAll",
        "ZJUConnect/CustomProxyDomain", "ZJUConnect/TUNMode", "ZJUConnect/AddRoute",
        "ZJUConnect/DNSHijack", "ZJUConnect/FakeIP", "ZJUConnect/TCPTunnelMode",
        "ZJUConnect/TCPPortForwarding", "ZJUConnect/UDPPortForwarding",
        "ZJUConnect/UpdateBestNodesInterval", "ZJUConnect/CredentialsAsArguments",
        "ZJUConnect/MultiLine", "ZJUConnect/KeepAlive", "ZJUConnect/KeepAliveURL",
        "ZJUConnect/BindInterface", "ZJUConnect/AutoDetectInterface",
        "ZJUConnect/SkipDomainResource", "ZJUConnect/DisableServerConfig",
        "ZJUConnect/ZJUDefault", "ZJUConnect/Debug", "ZJUConnect/DebugPCAP",
        "ZJUConnect/DebugTLSLog", "ZJUConnect/ExtraArguments",
    ]

    private static func mapProfile(_ document: QtINIFile) -> MappedProfile {
        let version = document.has("Common/ConfigVersion")
            ? document.int("Common/ConfigVersion")
            : -1
        var warnings: [String] = []
        var legacyAutoStart: Bool?

        switch version {
        case -1:
            warnings.append("配置缺少 Common/ConfigVersion；旧版会恢复默认设置，本次只按现有字段导入，不修改原文件。")
        case 4:
            warnings.append("旧版版本 4 配置按 EasyConnect 处理。")
        case 6:
            if document.has("Common/AutoStart") {
                legacyAutoStart = document.bool("Common/AutoStart")
                warnings.append("旧版版本 6 的开机自启设置只作为迁移提示，不会注册登录项。")
            }
        case 8:
            break
        case 0..<8:
            warnings.append("配置版本 \(version) 低于当前 8；旧版会建议恢复默认，本次只做字段映射，不重置原文件。")
        default:
            warnings.append("配置版本 \(version) 高于当前 8，未知字段不导入。")
        }

        var profile = ConnectionProfile()
        // 缺少版本时旧版会恢复默认；这里只映射明确存在的字段，不复制破坏性 reset，也不猜服务器。
        // 明确版本下按 SettingsProfileLoader 的实际语义补 loader 默认值。
        let hasExplicitVersion = version >= 0

        // 旧 loader 缺 Protocol 时得到空字符串，v1.3.1 核心按 EasyConnect 处理；
        // 版本 4 也强制 EasyConnect。但旧 builder 只有在协议字段明确为 easyconnect（或 v4）
        // 时才进入 EasyConnect 参数分支，缺字段时不会发送 MultiLine/ZJUDefault 等选项。
        let rawProtocol = document.values["ZJUConnect/Protocol"] ?? ""
        let legacyEasyConnectBranch = version == 4 || rawProtocol == "easyconnect"
        if version == 4 {
            profile.vpnProtocol = .easyConnect
        } else if !rawProtocol.isEmpty {
            if let parsed = VPNProtocol(rawValue: rawProtocol) {
                profile.vpnProtocol = parsed
            } else {
                warnings.append("无法识别协议“\(rawProtocol)”，按核心默认的 EasyConnect 导入。")
                profile.vpnProtocol = .easyConnect
            }
        } else {
            profile.vpnProtocol = .easyConnect
        }

        // 先确定 EasyConnect 的认证方式，再决定是否保留证书字段。
        if let rawAuth = document.values["ZJUConnect/EasyConnectAuthType"] {
            profile.easyConnectAuth = rawAuth == "certificate" ? .certificate : .password
        } else if profile.vpnProtocol == .easyConnect {
            profile.easyConnectAuth = document.string("Credential/CertFile").isEmpty
                ? .password
                : .certificate
        }
        if profile.vpnProtocol == .easyConnect && profile.easyConnectAuth == .certificate {
            profile.certFile = document.string("Credential/CertFile")
            profile.certPassword = decodeSecret(
                document.values["Credential/CertPassword"],
                label: "证书密码",
                warnings: &warnings
            )
        }

        if document.has("Credential/Username") {
            profile.username = document.string("Credential/Username")
        }
        profile.password = decodeSecret(
            document.values["Credential/Password"],
            label: "密码",
            warnings: &warnings
        )
        if document.has("Credential/TOTPSecret") {
            profile.totpSecret = document.string("Credential/TOTPSecret")
        }
        if hasExplicitVersion || document.has("ZJUConnect/PhoneCountryCode") {
            // 旧 loader 直接 toString()：明确版本缺字段就是空字符串。
            profile.phoneCountryCode = document.string("ZJUConnect/PhoneCountryCode")
        }
        if document.has("ZJUConnect/PhoneNumber") {
            profile.phoneNumber = document.string("ZJUConnect/PhoneNumber")
        }

        if document.has("ZJUConnect/AuthType") { profile.authType = document.string("ZJUConnect/AuthType") }
        if document.has("ZJUConnect/LoginDomain") { profile.loginDomain = document.string("ZJUConnect/LoginDomain") }
        if document.has("ZJUConnect/LoginURL") { profile.ssoLoginURL = document.string("ZJUConnect/LoginURL") }
        if document.has("ZJUConnect/ServerAddress") { profile.server = document.string("ZJUConnect/ServerAddress") }
        if hasExplicitVersion {
            profile.serverPort = document.int("ZJUConnect/ServerPort")
            profile.socksPort = document.int("ZJUConnect/SOCKS5Port")
            profile.httpPort = document.int("ZJUConnect/HTTPPort")
        } else {
            if document.has("ZJUConnect/ServerPort") { profile.serverPort = document.int("ZJUConnect/ServerPort") }
            if document.has("ZJUConnect/SOCKS5Port") { profile.socksPort = document.int("ZJUConnect/SOCKS5Port") }
            if document.has("ZJUConnect/HTTPPort") { profile.httpPort = document.int("ZJUConnect/HTTPPort") }
        }

        if document.has("ZJUConnect/DNS") { profile.dns.primary = document.string("ZJUConnect/DNS") }
        if document.has("ZJUConnect/DNSAuto") { profile.dns.automatic = document.bool("ZJUConnect/DNSAuto") }
        if document.has("ZJUConnect/SecondaryDNS") {
            profile.dns.secondary = document.string("ZJUConnect/SecondaryDNS")
        }
        if hasExplicitVersion || document.has("ZJUConnect/DNSTTL") {
            profile.dns.ttl = document.int("ZJUConnect/DNSTTL")
        }
        if document.has("ZJUConnect/DisableZJUDNS") {
            profile.dns.disableRemote = document.bool("ZJUConnect/DisableZJUDNS")
        }
        if document.has("ZJUConnect/CustomDNS") { profile.dns.custom = document.string("ZJUConnect/CustomDNS") }
        if document.has("ZJUConnect/LocalDNSServer") {
            profile.dns.localServer = document.string("ZJUConnect/LocalDNSServer")
        }
        if document.has("ZJUConnect/DNSServerBind") {
            profile.dns.listen = document.string("ZJUConnect/DNSServerBind")
        }

        if document.has("ZJUConnect/OutsideAccess") {
            profile.proxy.outsideAccess = document.bool("ZJUConnect/OutsideAccess")
        }
        if document.has("ZJUConnect/ShadowsocksURL") {
            profile.proxy.shadowsocksURL = document.string("ZJUConnect/ShadowsocksURL")
        }
        if document.has("ZJUConnect/DialDirectProxy") {
            profile.proxy.dialDirectProxy = document.string("ZJUConnect/DialDirectProxy")
        }
        if document.has("ZJUConnect/ProxyAll") { profile.proxy.all = document.bool("ZJUConnect/ProxyAll") }
        if document.has("ZJUConnect/CustomProxyDomain") {
            profile.proxy.customDomains = document.string("ZJUConnect/CustomProxyDomain")
        }

        if document.has("ZJUConnect/TUNMode") { profile.tunnel.enabled = document.bool("ZJUConnect/TUNMode") }
        if document.has("ZJUConnect/AddRoute") { profile.tunnel.addRoute = document.bool("ZJUConnect/AddRoute") }
        if document.has("ZJUConnect/DNSHijack") { profile.tunnel.dnsHijack = document.bool("ZJUConnect/DNSHijack") }
        if document.has("ZJUConnect/FakeIP") { profile.tunnel.fakeIP = document.bool("ZJUConnect/FakeIP") }
        if document.has("ZJUConnect/TCPTunnelMode") {
            profile.tunnel.tcpMode = document.bool("ZJUConnect/TCPTunnelMode")
        }
        if document.has("ZJUConnect/TCPPortForwarding") {
            profile.tunnel.tcpForwarding = document.string("ZJUConnect/TCPPortForwarding")
        }
        if document.has("ZJUConnect/UDPPortForwarding") {
            profile.tunnel.udpForwarding = document.string("ZJUConnect/UDPPortForwarding")
        }

        if document.has("ZJUConnect/UpdateBestNodesInterval") {
            profile.behavior.updateBestNodesInterval = document.int("ZJUConnect/UpdateBestNodesInterval")
        }
        // 旧版保存的是 MultiLine/KeepAlive/ZJUDefault 正向开关，新版存反向的禁用开关。
        // 明确版本下缺 KeepAlive 时旧 loader 得到 false，再取反就是启用 disable-keep-alive。
        let usesEasyConnectDefaults = legacyEasyConnectBranch
        if document.has("ZJUConnect/MultiLine") {
            profile.behavior.disableMultiLine = !document.bool("ZJUConnect/MultiLine")
        } else if hasExplicitVersion && usesEasyConnectDefaults {
            profile.behavior.disableMultiLine = true
        }
        if document.has("ZJUConnect/KeepAlive") {
            profile.behavior.disableKeepAlive = !document.bool("ZJUConnect/KeepAlive")
        } else if hasExplicitVersion {
            profile.behavior.disableKeepAlive = true
        }
        if document.has("ZJUConnect/KeepAliveURL") {
            profile.behavior.keepAliveURL = document.string("ZJUConnect/KeepAliveURL")
        }
        if document.has("ZJUConnect/BindInterface") {
            profile.behavior.bindInterface = document.string("ZJUConnect/BindInterface")
        }
        if document.has("ZJUConnect/AutoDetectInterface") {
            profile.behavior.autoDetectInterface = document.bool("ZJUConnect/AutoDetectInterface")
        }
        if document.has("ZJUConnect/SkipDomainResource") {
            profile.behavior.skipDomainResource = document.bool("ZJUConnect/SkipDomainResource")
        }
        if document.has("ZJUConnect/DisableServerConfig") {
            profile.behavior.disableServerConfig = document.bool("ZJUConnect/DisableServerConfig")
        }
        if document.has("ZJUConnect/ZJUDefault") {
            profile.behavior.disableZJUConfig = !document.bool("ZJUConnect/ZJUDefault")
        } else if hasExplicitVersion && usesEasyConnectDefaults {
            profile.behavior.disableZJUConfig = true
        }

        if document.has("ZJUConnect/Debug") {
            profile.debug.detailedOutput = document.bool("ZJUConnect/Debug")
        }
        if document.has("ZJUConnect/DebugPCAP") {
            profile.debug.capturePCAP = document.bool("ZJUConnect/DebugPCAP")
        }
        if document.has("ZJUConnect/DebugTLSLog") {
            profile.debug.exportTLSKeys = document.bool("ZJUConnect/DebugTLSLog")
        }
        if document.has("ZJUConnect/ExtraArguments") {
            profile.extraArguments = document.string("ZJUConnect/ExtraArguments")
        }

        // 自动连接、自动系统代理和凭据入参都涉及副作用，只保留旧值作提示。
        let legacyConnectOnLaunch = document.bool("Common/ConnectAfterStart")
        let legacyAutoSystemProxy = document.bool("Common/AutoSetProxy")
        let legacyCredentialsAsArguments = document.bool("ZJUConnect/CredentialsAsArguments")
        if legacyConnectOnLaunch || legacyAutoSystemProxy || legacyCredentialsAsArguments {
            warnings.append("旧版的自动连接、自动系统代理或凭据入参未启用；导入后请在设置中显式开启。")
        }
        profile.connectOnLaunch = false
        profile.autoSystemProxy = false
        profile.credentialsAsArguments = false

        if document.has("Common/CheckUpdateAfterStart") {
            profile.checkUpdatesOnLaunch = document.bool("Common/CheckUpdateAfterStart")
        }
        if document.has("Common/ReconnectTime") {
            let delay = document.int("Common/ReconnectTime")
            profile.reconnectDelay = max(0, delay)
            if delay < 0 {
                warnings.append("旧版重连间隔为负数，已按 0 秒处理。")
            }
        }
        if document.has("Common/AutoReconnect") {
            profile.autoReconnect = document.bool("Common/AutoReconnect")
        }
        if document.has("Common/NetworkReconnect") {
            profile.networkReconnect = document.bool("Common/NetworkReconnect")
        }
        if document.has("Common/SystemProxyBypass") {
            profile.proxyBypass = document.string("Common/SystemProxyBypass")
        }
        if document.has("Common/SuppressProxyOverrideWarning") {
            warnings.append("旧版“忽略代理覆盖警告”是界面选项，没有对应字段，未导入。")
        }

        let unknownKeys = document.values.keys
            .filter { !mappedKeys.contains($0) }
            .filter { !(document.values[$0] ?? "").isEmpty }
            .sorted()
        if !unknownKeys.isEmpty {
            warnings.append("以下旧配置项没有对应字段，已忽略：\(unknownKeys.joined(separator: "、"))")
        }

        return MappedProfile(
            profile: profile,
            warnings: warnings,
            legacyAutoStart: legacyAutoStart,
            legacyConnectOnLaunch: legacyConnectOnLaunch,
            legacyAutoSystemProxy: legacyAutoSystemProxy,
            legacyCredentialsAsArguments: legacyCredentialsAsArguments
        )
    }

    private static let autoStartWarning =
        "旧版的开机自启偏好仅作为迁移提示保留，导入不会注册登录项；如需启用请在设置中手动开启。"

    // MARK: - 读取与路径

    private static func readDocument(_ url: URL) throws -> QtINIFile {
        guard FileManager.default.isReadableFile(atPath: url.path) else {
            throw ImportError.unreadableFile(url, "文件不可读")
        }
        do {
            let data = try Data(contentsOf: url, options: .mappedIfSafe)
            return QtINIFile.parse(data)
        } catch {
            throw ImportError.unreadableFile(url, error.localizedDescription)
        }
    }

    private static func isRegularFile(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
            && !isDirectory.boolValue
    }

    /// 设备数据只接受普通文件本身；符号链接（包括破损链接）一律不当作数据源。
    private static func isOrdinaryFile(_ url: URL) -> Bool {
        var info = stat()
        let result = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return lstat(path, &info)
        }
        guard result == 0 else { return false }
        return (info.st_mode & S_IFMT) == S_IFREG
    }

    private static func findClientData(
        chosenRoot: URL,
        deviceDataRoot: URL?,
        legacyID: String
    ) -> URL? {
        var roots: [URL] = []
        if let deviceDataRoot {
            roots.append(deviceDataRoot.standardizedFileURL)
        }
        roots.append(chosenRoot.standardizedFileURL)

        var candidates: [URL] = []
        for root in roots {
            let profiles = root.appendingPathComponent("profiles", isDirectory: true)
            if legacyID.isEmpty {
                // ApplicationPaths::clientDataFile 对空 profileId 就是 profiles/client-data.json；
                // default 只是名为 default 的普通配置，不能拿来猜空配置的授信数据。
                candidates.append(profiles.appendingPathComponent("client-data.json"))
            } else {
                candidates.append(profiles.appendingPathComponent(legacyID).appendingPathComponent("client-data.json"))
            }
            if root.lastPathComponent == "profiles" {
                if legacyID.isEmpty {
                    candidates.append(root.appendingPathComponent("client-data.json"))
                } else {
                    candidates.append(root.appendingPathComponent(legacyID).appendingPathComponent("client-data.json"))
                }
            }
        }
        return candidates.first(where: isOrdinaryFile)
    }

    /// 与 ProfileManager::normalizeProfileId 相同：只保留 ASCII 字母数字、下划线和短横线。
    static func normalizeProfileID(_ raw: String) -> String {
        var result = ""
        for scalar in raw.trimmingCharacters(in: .whitespacesAndNewlines).unicodeScalars {
            let value = scalar.value
            let isAllowed = (value >= 48 && value <= 57)
                || (value >= 65 && value <= 90)
                || (value >= 97 && value <= 122)
                || value == 95 || value == 45
            result.append(isAllowed ? Character(scalar) : "_")
        }
        while result.contains("__") {
            result = result.replacingOccurrences(of: "__", with: "_")
        }
        while result.hasPrefix("_") { result.removeFirst() }
        while result.hasSuffix("_") { result.removeLast() }
        return result
    }

    private static func decodeSecret(
        _ source: String?,
        label: String,
        warnings: inout [String]
    ) -> String {
        guard let source, !source.isEmpty else { return "" }
        guard let data = Data(base64Encoded: source, options: .ignoreUnknownCharacters) else {
            warnings.append("旧配置中的\(label)不是有效的 Base64，未导入。")
            return ""
        }
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: - QSettings INI 解析

    private struct QtINIFile {
        var values: [String: String] = [:]
        var warnings: [String] = []

        func has(_ key: String) -> Bool { values[key] != nil }

        func string(_ key: String) -> String { values[key] ?? "" }

        func bool(_ key: String, default defaultValue: Bool = false) -> Bool {
            guard let raw = values[key] else { return defaultValue }
            let lower = raw.lowercased()
            return !(lower.isEmpty || lower == "0" || lower == "false")
        }

        func int(_ key: String, default defaultValue: Int = 0) -> Int {
            guard let raw = values[key] else { return defaultValue }
            return Int(raw.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        }

        static func parse(_ data: Data) -> QtINIFile {
            var bytes = Array(data)
            if bytes.count >= 3, bytes[0] == 0xEF, bytes[1] == 0xBB, bytes[2] == 0xBF {
                bytes.removeFirst(3)
            }

            var result = QtINIFile()
            var currentSection = ""
            var dataPosition = 0
            var warnedAboutLine = false

            while let line = readIniLine(bytes, &dataPosition) {
                let lineBytes = bytes[line.start..<(line.start + line.length)]
                if lineBytes.first == ascii("[") {
                    let close = lineBytes.firstIndex(of: ascii("]"))
                    if close == nil {
                        result.warnings.append("配置节缺少 ]，已按整行内容读取。")
                    }
                    let end = close ?? lineBytes.endIndex
                    let rawSection = trimASCIISpaces(lineBytes[(lineBytes.startIndex + 1)..<end])
                    let section = unescapeKey(rawSection)
                    if section.compare("general", options: .caseInsensitive) == .orderedSame {
                        currentSection = ""
                    } else if section.compare("%general", options: .caseInsensitive) == .orderedSame {
                        currentSection = "General/"
                    } else {
                        currentSection = section + "/"
                    }
                    continue
                }

                guard let equals = line.equals else {
                    if !warnedAboutLine {
                        result.warnings.append("配置中存在无法解析的行，已跳过。")
                        warnedAboutLine = true
                    }
                    continue
                }
                let rawKey = trimASCIISpaces(lineBytes[..<equals])
                let rawValue = lineBytes[(equals + 1)...]
                let key = currentSection + unescapeKey(rawKey)
                let decoded = unescapeValue(rawValue, key: key, warnings: &result.warnings)
                result.values[key] = decoded
            }
            return result
        }

        private static func ascii(_ character: Character) -> UInt8 {
            character.asciiValue ?? 0
        }

        private static func isSpace(_ byte: UInt8) -> Bool {
            byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D
        }

        /// QByteArray::trimmed 还会去掉垂直制表符和换页符。
        private static func isTrimSpace(_ byte: UInt8) -> Bool {
            isSpace(byte) || byte == 0x0B || byte == 0x0C
        }

        private static func isSpecial(_ byte: UInt8) -> Bool {
            byte == 0x0A || byte == 0x0D || byte == 0x22 || byte == 0x3B || byte == 0x3D || byte == 0x5C
        }

        private struct Line {
            let start: Int
            let length: Int
            let equals: Int?
        }

        /// 移植 QSettings 的 readIniLine：引号内的换行、注释和等号不结束当前行。
        private static func readIniLine(_ data: [UInt8], _ dataPosition: inout Int) -> Line? {
            let dataLength = data.count
            var inQuotes = false
            var equals: Int?
            var lineStart = dataPosition
            while lineStart < dataLength && isSpace(data[lineStart]) {
                lineStart += 1
            }

            var index = lineStart
            outer: while index < dataLength {
                var character = data[index]
                while !isSpecial(character) {
                    index += 1
                    if index == dataLength { break outer }
                    character = data[index]
                }
                index += 1

                switch character {
                case 0x3D: // =
                    if !inQuotes && equals == nil { equals = index - 1 }
                case 0x0A, 0x0D:
                    if index == lineStart + 1 {
                        lineStart += 1
                    } else if !inQuotes {
                        index -= 1
                        break outer
                    }
                case 0x5C: // \
                    if index < dataLength {
                        let escaped = data[index]
                        index += 1
                        if index < dataLength {
                            let next = data[index]
                            if (escaped == 0x0A && next == 0x0D)
                                || (escaped == 0x0D && next == 0x0A) {
                                index += 1
                            }
                        }
                    }
                case 0x22: // "
                    inQuotes.toggle()
                default: // ;
                    if index == lineStart + 1 {
                        while index < dataLength && data[index] != 0x0A && data[index] != 0x0D {
                            index += 1
                        }
                        while index < dataLength && isSpace(data[index]) {
                            index += 1
                        }
                        lineStart = index
                    } else if !inQuotes {
                        index -= 1
                        break outer
                    }
                }
            }

            dataPosition = index
            let length = index - lineStart
            return length > 0 ? Line(start: lineStart, length: length, equals: equals) : nil
        }

        private static func trimASCIISpaces(_ bytes: ArraySlice<UInt8>) -> ArraySlice<UInt8> {
            var lower = bytes.startIndex
            var upper = bytes.endIndex
            while lower < upper && isTrimSpace(bytes[lower]) { lower += 1 }
            while upper > lower && isTrimSpace(bytes[upper - 1]) { upper -= 1 }
            return bytes[lower..<upper]
        }

        private static func unescapeKey(_ bytes: ArraySlice<UInt8>) -> String {
            let text = String(decoding: bytes, as: UTF8.self)
            let units = Array(text.utf16)
            var result: [UInt16] = []
            var index = 0
            while index < units.count {
                let unit = units[index]
                if unit == 0x5C { // \
                    result.append(0x2F)
                    index += 1
                    continue
                }
                guard unit == 0x25, index + 1 < units.count else { // %
                    result.append(unit)
                    index += 1
                    continue
                }
                var digitStart = index + 1
                var digitCount = 2
                if units[digitStart] == 0x55 { // U
                    digitStart += 1
                    digitCount = 4
                }
                guard digitStart + digitCount <= units.count else {
                    result.append(unit)
                    index += 1
                    continue
                }
                var value: UInt16 = 0
                var valid = true
                for offset in 0..<digitCount {
                    guard let digit = hexValue(units[digitStart + offset]) else {
                        valid = false
                        break
                    }
                    value = value &* 16 &+ UInt16(digit)
                }
                if !valid {
                    result.append(unit)
                    index += 1
                    continue
                }
                result.append(value)
                index = digitStart + digitCount
            }
            return String(decoding: result, as: UTF16.self)
        }

        private static func unescapeValue(
            _ bytes: ArraySlice<UInt8>,
            key: String,
            warnings: inout [String]
        ) -> String {
            let raw = String(decoding: bytes, as: UTF8.self)
            let characters = Array(raw)
            var index = 0
            var inQuotes = false
            var currentQuoted = false
            var result = ""
            var list: [String] = []
            var isStringList = false

            func skipSpaces() {
                while index < characters.count && (characters[index] == " " || characters[index] == "\t") {
                    index += 1
                }
            }
            func trimTrailingSpaces(_ value: inout String) {
                while value.last == " " || value.last == "\t" {
                    value.removeLast()
                }
            }
            func appendCodeUnit(_ unit: UInt16) {
                if let scalar = UnicodeScalar(UInt32(unit)) {
                    result.unicodeScalars.append(scalar)
                } else {
                    result.append("\u{FFFD}")
                }
            }
            func flushListElementIfNeeded() {
                if !isStringList { isStringList = true }
                list.append(result)
                result = ""
            }

            skipSpaces()
            while index < characters.count {
                switch characters[index] {
                case "\\":
                    index += 1
                    guard index < characters.count else { break }
                    let escaped = characters[index]
                    index += 1
                    switch escaped {
                    case "a": result.append("\u{07}")
                    case "b": result.append("\u{08}")
                    case "f": result.append("\u{0C}")
                    case "n": result.append("\n")
                    case "r": result.append("\r")
                    case "t": result.append("\t")
                    case "v": result.append("\u{0B}")
                    case "\"", "?", "'", "\\": result.append(escaped)
                    case "x":
                        var value: UInt16 = 0
                        var sawDigit = false
                        while index < characters.count,
                              let digit = hexValue(character: characters[index]) {
                            value = value &* 16 &+ UInt16(digit)
                            index += 1
                            sawDigit = true
                        }
                        if sawDigit { appendCodeUnit(value) }
                    case "0"..."7":
                        var value = UInt16(escaped.asciiValue! - 48)
                        while index < characters.count,
                              let digit = octalValue(characters[index]) {
                            value = value &* 8 &+ UInt16(digit)
                            index += 1
                        }
                        appendCodeUnit(value)
                    case "\n", "\r":
                        if index < characters.count,
                           (characters[index] == "\n" || characters[index] == "\r"),
                           characters[index] != escaped {
                            index += 1
                        }
                    default:
                        break
                    }
                case "\"":
                    index += 1
                    currentQuoted = true
                    inQuotes.toggle()
                    if !inQuotes { skipSpaces() }
                case "," where !inQuotes:
                    if !currentQuoted { trimTrailingSpaces(&result) }
                    flushListElementIfNeeded()
                    currentQuoted = false
                    index += 1
                    skipSpaces()
                case ",":
                    result.append(",")
                    index += 1
                default:
                    var end = index
                    while end < characters.count,
                          characters[end] != "\\",
                          characters[end] != "\"",
                          characters[end] != "," {
                        end += 1
                    }
                    result.append(contentsOf: characters[index..<end])
                    index = end
                }
            }
            if !currentQuoted { trimTrailingSpaces(&result) }

            if isStringList {
                list.append(result)
                warnings.append("配置项 \(key) 使用了列表值，已按逗号合并。")
                return list
                    .map { convertSpecialValue($0, key: key, warnings: &warnings) }
                    .joined(separator: ", ")
            }
            return convertSpecialValue(result, key: key, warnings: &warnings)
        }

        private static func convertSpecialValue(
            _ value: String,
            key: String,
            warnings: inout [String]
        ) -> String {
            if value.hasPrefix("@@") {
                return String(value.dropFirst())
            }
            if value == "@Invalid()" {
                return ""
            }
            if value.hasPrefix("@ByteArray("), value.hasSuffix(")") {
                // QSettings 的 @ByteArray(...) 里是原始字节，不是 Base64。
                // 密码字段会在这里之后由 decodeSecret 只做一次 Base64 解码。
                return String(value.dropFirst(11).dropLast())
            }
            if value.hasPrefix("@String("), value.hasSuffix(")") {
                return String(value.dropFirst(8).dropLast())
            }
            if value.hasPrefix("@Variant(") || value.hasPrefix("@DateTime(") {
                warnings.append("配置项 \(key) 使用了暂不支持的 Qt 特殊值，已保留原始文本。")
            }
            return value
        }

        private static func hexValue(_ unit: UInt16) -> Int? {
            switch unit {
            case 48...57: Int(unit - 48)
            case 65...70: Int(unit - 55)
            case 97...102: Int(unit - 87)
            default: nil
            }
        }

        private static func hexValue(character: Character) -> Int? {
            guard let ascii = character.asciiValue else { return nil }
            return hexValue(UInt16(ascii))
        }

        private static func octalValue(_ character: Character) -> Int? {
            guard let ascii = character.asciiValue, ascii >= 48, ascii <= 55 else { return nil }
            return Int(ascii - 48)
        }
    }
}
