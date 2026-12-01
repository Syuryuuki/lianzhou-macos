import Foundation

enum SSOLoginMethod: String, Equatable {
    case cas
    case httpsOauth2

    init?(authType: String) {
        switch authType.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "cas", "auth/cas":
            self = .cas
        case "httpsoauth2", "auth/httpsoauth2":
            self = .httpsOauth2
        default:
            return nil
        }
    }

    var callbackPath: String {
        switch self {
        case .cas: "/passport/v1/auth/cas"
        case .httpsOauth2: "/passport/v1/auth/httpsOauth2"
        }
    }

    var callbackQueryName: String {
        switch self {
        case .cas: "ticket"
        case .httpsOauth2: "code"
        }
    }
}

struct SSOLoginRequest: Equatable {
    enum RequestError: LocalizedError, Equatable {
        case missingServer
        case invalidServer
        case invalidPort
        case missingStartURL
        case invalidStartURL
        case callbackAsStartURL

        var errorDescription: String? {
            switch self {
            case .missingServer: "请先填写 VPN 服务器地址。"
            case .invalidServer: "VPN 服务器地址无效，无法确定 SSO 登录来源。"
            case .invalidPort: "VPN 服务器端口超出允许范围。"
            case .missingStartURL: "缺少有效的 SSO 登录页地址，请在设置中填写 HTTPS 登录地址。"
            case .invalidStartURL: "SSO 登录页地址无效，只支持 HTTPS 绝对地址或以 / 开头的相对地址。"
            case .callbackAsStartURL: "SSO 登录页地址不能是登录回跳地址。"
            }
        }
    }

    let method: SSOLoginMethod
    let startURL: URL
    let callbackHost: String
    let callbackPort: Int

    /// 由连接配置解析起始页：已配置地址优先，其次是核心给出的 HTTPS 提示；
    /// CAS 可回退到公开登录页，OAuth2 缺失有效起始页时直接报错，不猜地址。
    init(profile: ConnectionProfile, method: SSOLoginMethod, hintURL: URL? = nil) throws {
        guard (0...65535).contains(profile.serverPort) else { throw RequestError.invalidPort }
        let host = try Self.host(from: profile.server)
        let port = profile.serverPort == 0 ? 443 : profile.serverPort
        let origin = try Self.origin(host: host, port: port)
        let configured = profile.ssoLoginURL.trimmingCharacters(in: .whitespacesAndNewlines)

        let startURL: URL
        if !configured.isEmpty {
            startURL = try Self.resolveConfigured(configured, origin: origin)
        } else if let hintURL, let hint = Self.validHTTPSStart(hintURL),
                  !Self.matchesCallback(hint, method: method, host: host, port: port) {
            startURL = hint
        } else if method == .cas {
            startURL = try Self.casFallback(origin: origin, loginDomain: profile.loginDomain)
        } else {
            throw RequestError.missingStartURL
        }
        guard startURL.scheme?.lowercased() == "https",
              startURL.host != nil,
              startURL.user == nil,
              startURL.password == nil else {
            throw RequestError.invalidStartURL
        }
        guard !Self.matchesCallback(startURL, method: method, host: host, port: port) else {
            throw RequestError.callbackAsStartURL
        }

        self.method = method
        self.startURL = startURL
        self.callbackHost = host
        self.callbackPort = port
    }

    /// 供 CoreLaunchSpec 在 SSO 模式下与回跳 origin 使用同一规范主机。
    static func canonicalHost(_ server: String) -> String? {
        normalizedHost(server)
    }

    /// HTTPS、已配置 VPN 主机和有效端口、协议对应的精确回跳路径。
    /// query、userinfo 和 fragment 不影响命中，供 WebKit 在发请求前阻断终点。
    func isCallbackEndpoint(_ url: URL) -> Bool {
        Self.matchesCallback(url, method: method, host: callbackHost, port: callbackPort)
    }

    /// 严格校验回跳，返回要交给核心的完整地址。用稳定 VPN origin 与
    /// 原 percent-encoded path/query 重拼，query 保持原字节。
    func callbackValue(_ url: URL) -> String? {
        guard isCallbackEndpoint(url),
              url.user == nil,
              url.password == nil,
              url.fragment == nil,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let items = components.queryItems else {
            return nil
        }
        let matches = items.filter { $0.name == method.callbackQueryName }
        guard matches.count == 1,
              let value = matches[0].value,
              !value.isEmpty else {
            return nil
        }
        let query = components.percentEncodedQuery.map { "?" + $0 } ?? ""
        return callbackOrigin + components.percentEncodedPath + query
    }

    private var callbackOrigin: String {
        let authority = callbackHost.contains(":") ? "[\(callbackHost)]" : callbackHost
        return callbackPort == 443 ? "https://\(authority)" : "https://\(authority):\(callbackPort)"
    }

    private static func host(from server: String) throws -> String {
        let trimmed = server.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw RequestError.missingServer }
        guard let host = normalizedHost(trimmed) else { throw RequestError.invalidServer }
        return host
    }

    private static func normalizedHost(_ value: String) -> String? {
        var host = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if host.hasPrefix("["), host.hasSuffix("]") {
            host.removeFirst()
            host.removeLast()
        }
        guard !host.isEmpty,
              !host.contains("/"),
              !host.contains("?"),
              !host.contains("#"),
              !host.contains("@"),
              host.unicodeScalars.allSatisfy({ !CharacterSet.whitespacesAndNewlines.contains($0) }) else {
            return nil
        }
        return host.lowercased()
    }

    private static func origin(host: String, port: Int) throws -> URL {
        let authority = host.contains(":") ? "[\(host)]" : host
        let text = port == 443 ? "https://\(authority)" : "https://\(authority):\(port)"
        guard let url = URL(string: text),
              let parsedHost = url.host,
              normalizedHost(parsedHost) == host else {
            throw RequestError.invalidServer
        }
        return url
    }

    private static func resolveConfigured(_ value: String, origin: URL) throws -> URL {
        // `//host` 会被 URL 当成外源地址，必须按无效相对地址拒绝。
        guard !value.hasPrefix("//") else { throw RequestError.invalidStartURL }
        let resolved: URL?
        if value.hasPrefix("/") {
            resolved = URL(string: value, relativeTo: origin)?.absoluteURL
        } else {
            resolved = URL(string: value)
        }
        guard let url = resolved,
              url.scheme?.lowercased() == "https",
              url.host != nil,
              url.user == nil,
              url.password == nil else {
            throw RequestError.invalidStartURL
        }
        return url
    }

    private static func validHTTPSStart(_ url: URL) -> URL? {
        guard url.scheme?.lowercased() == "https",
              url.host != nil,
              url.user == nil,
              url.password == nil else {
            return nil
        }
        return url
    }

    private static func casFallback(origin: URL, loginDomain: String) throws -> URL {
        guard var components = URLComponents(url: origin, resolvingAgainstBaseURL: false) else {
            throw RequestError.invalidStartURL
        }
        components.path = "/passport/v1/public/casLogin"
        components.queryItems = [
            URLQueryItem(
                name: "sfDomain",
                value: loginDomain.trimmingCharacters(in: .whitespacesAndNewlines)
            ),
        ]
        guard let url = components.url else { throw RequestError.invalidStartURL }
        return url
    }

    private static func matchesCallback(
        _ url: URL,
        method: SSOLoginMethod,
        host: String,
        port: Int
    ) -> Bool {
        guard url.scheme?.lowercased() == "https",
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let candidateHost = components.host,
              normalizedHost(candidateHost) == host,
              components.percentEncodedPath == method.callbackPath else {
            return false
        }
        let effectivePort = components.port ?? 443
        return (1...65535).contains(effectivePort) && effectivePort == port
    }
}
