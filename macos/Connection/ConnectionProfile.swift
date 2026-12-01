import Foundation

enum VPNProtocol: String, CaseIterable, Identifiable, Codable {
    case easyConnect = "easyconnect"
    case aTrust = "atrust"

    var id: String { rawValue }
}

enum EasyConnectAuth: String, CaseIterable, Identifiable, Codable {
    case password, certificate

    var id: String { rawValue }
}

struct ConnectionProfile: Codable, Equatable {
    var vpnProtocol: VPNProtocol = .easyConnect
    var server = ""
    var serverPort = 443
    var username = ""
    var password = ""
    var easyConnectAuth: EasyConnectAuth = .password
    var certFile = ""
    var certPassword = ""
    var totpSecret = ""
    var phoneCountryCode = "86"
    var phoneNumber = ""
    var loginDomain = ""
    var authType = ""
    var ssoLoginURL = ""
    var httpPort = 11081
    var socksPort = 11080
    var credentialsAsArguments = false
    var extraArguments = ""
    var autoReconnect = false
    var reconnectDelay = 1
    var networkReconnect = false
    var connectOnLaunch = false
    var checkUpdatesOnLaunch = false
    var autoSystemProxy = false
    var proxyBypass = ""
    var dns = DNSOptions()
    var proxy = ProxyOptions()
    var tunnel = TunnelOptions()
    var behavior = BehaviorOptions()
    var debug = DebugOptions()
    var clientDataFile = ""
    var diagnosticsDirectory: URL?

    // 凭据和可能携带密钥的参数由钥匙串保存。运行路径由配置存储在加载后设置。
    private enum CodingKeys: String, CodingKey {
        case vpnProtocol, server, serverPort, easyConnectAuth, certFile, phoneCountryCode
        case loginDomain, authType, httpPort, socksPort, credentialsAsArguments
        case autoReconnect, reconnectDelay, networkReconnect, connectOnLaunch, checkUpdatesOnLaunch
        case autoSystemProxy, proxyBypass, dns, proxy, tunnel, behavior, debug
    }

    var usesSSO: Bool { vpnProtocol == .aTrust && SSOLoginMethod(authType: authType) != nil }
    var usesCertificate: Bool { vpnProtocol == .easyConnect && easyConnectAuth == .certificate }
    var usesPhone: Bool {
        vpnProtocol == .aTrust && ["smsCheckCode", "auth/smsCheckCode"]
            .contains(authType.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    struct DNSOptions: Codable, Equatable {
        var primary = ""
        var automatic = false
        var secondary = ""
        var ttl = 3600
        var disableRemote = false
        var custom = ""
        var localServer = ""
        var listen = ""
    }

    struct ProxyOptions: Codable, Equatable {
        var outsideAccess = false
        var shadowsocksURL = ""
        var dialDirectProxy = ""
        var all = false
        var customDomains = ""

        private enum CodingKeys: String, CodingKey { case outsideAccess, all, customDomains }
    }

    struct TunnelOptions: Codable, Equatable {
        var enabled = false
        var addRoute = false
        var dnsHijack = false
        var fakeIP = false
        var tcpMode = false
        var tcpForwarding = ""
        var udpForwarding = ""
    }

    struct BehaviorOptions: Codable, Equatable {
        var updateBestNodesInterval = 300
        var disableMultiLine = false
        var disableKeepAlive = false
        var keepAliveURL = ""
        var bindInterface = ""
        var autoDetectInterface = false
        var skipDomainResource = false
        var disableServerConfig = false
        var disableZJUConfig = false
    }

    struct DebugOptions: Codable, Equatable {
        var detailedOutput = false
        var capturePCAP = false
        var exportTLSKeys = false
    }
}

enum ConnectionState: Equatable {
    case disconnected, starting, running, stopping, reconnecting, interrupted, failed
}

struct GraphCaptcha {
    let imageData: Data
    let isText: Bool
}

struct CaptchaPoint: Codable, Equatable {
    let x: Int
    let y: Int
}

struct AuthenticationPrompt: Identifiable {
    let id: UUID
    let title: String
    let allowsSkipping: Bool
    let sso: SSOLoginRequest?
    let captcha: GraphCaptcha?

    init(
        id: UUID = UUID(), title: String, allowsSkipping: Bool,
        sso: SSOLoginRequest? = nil, captcha: GraphCaptcha? = nil
    ) {
        self.id = id
        self.title = title
        self.allowsSkipping = allowsSkipping
        self.sso = sso
        self.captcha = captcha
    }
}
