import Foundation

struct CoreOutputParser {
    enum PromptKind: Equatable {
        case sms, smsWithSkip, totp, random, radius, graphCaptcha

        var title: String {
            switch self {
            case .sms, .smsWithSkip: "短信验证码"
            case .totp: "TOTP 验证码"
            case .random: "随机码"
            case .radius: "RADIUS 动态口令"
            case .graphCaptcha: "图形验证码"
            }
        }

        var allowsSkipping: Bool { self == .smsWithSkip || self == .radius }
    }

    enum Event: Equatable {
        case authenticate(PromptKind)
        case ssoHint(URL?)
        case ssoCallback
        /// Absolute path printed after the core saved a captcha image. The
        /// session never follows this path; it only reads its own private file.
        case graphImage(String)
        /// aTrust asks for coordinate JSON; the image arrived just before.
        case graphCaptchaJSON
        case ready
        /// zju-connect v1.3.1 prints this exact marker on an established
        /// connection, runs cleanup hooks and exits with status 2 so the
        /// wrapper can start a new login.
        case serverShutdownRestart
        case failure(String, CoreSessionError)
    }

    struct Record {
        let text: String?
        let event: Event?
    }

    static let conflictingInput = "核心同时请求了不同的认证输入，请重新连接。"
    static let ssoNotEnabled = "当前连接未启用 SSO 单点登录。"

    private static let privilegeUnsupported = "预览版不支持 sudo 提权或 TUN 模式。"
    private static let graphImageFailed = "图形验证码图片不可用，请重新连接。"
    private static let captchaExpired = "图形验证码不正确或已过期，请重试。"
    private static let graphImageMarker = Data("Graph check code saved to ".utf8)

    private static let interactive = ([
        ("SUDO_ASK_PASS", Event.failure(privilegeUnsupported, .interactiveError)),
        ("failed to write graph code image", Event.failure(graphImageFailed, .captchaFailed)),
        ("Please enter the graph check code JSON:", Event.graphCaptchaJSON),
        ("rand code required, but no graph code file provided", Event.failure(graphImageFailed, .captchaFailed)),
        ("Please enter the callback url:", .ssoCallback),
        ("Please enter the SMS verification code:", .authenticate(.smsWithSkip)),
        ("Please enter your SMS code:", .authenticate(.sms)),
        ("Please enter your TOTP code:", .authenticate(.totp)),
        ("Please enter the TOTP token:", .authenticate(.totp)),
        ("Please enter rand code:", .authenticate(.random)),
        ("Please enter the RADIUS token:", .authenticate(.radius)),
    ] as [(String, Event)]).map { (Data($0.0.utf8), $0.1) }

    private var pending = Data()
    private var discardingLine = false
    private var discardingGraphPath = false

    mutating func append(_ bytes: Data) -> [Record] {
        var records: [Record] = []
        var tail = bytes
        while let newline = tail.firstIndex(of: 10) {
            if let record = frame(tail[..<newline], complete: true) {
                records.append(record)
            }
            tail = tail[tail.index(after: newline)...]
        }
        if !tail.isEmpty, let record = frame(tail, complete: false) {
            records.append(record)
        }
        return records
    }

    mutating func finish() -> Record? {
        frame(Data(), complete: true)
    }

    private mutating func frame(_ bytes: Data, complete: Bool) -> Record? {
        if discardingLine {
            discardingLine = !complete
            return nil
        }
        if discardingGraphPath {
            // The remainder of a split image path, or its newline. It must
            // never be decoded into a log line.
            discardingGraphPath = !complete
            return nil
        }
        guard pending.count + bytes.count <= 16 * 1024 else {
            pending.removeAll(keepingCapacity: true)
            discardingLine = !complete
            return Record(text: "核心输出行过长，已省略。", event: nil)
        }
        pending.append(bytes)
        guard !pending.isEmpty else { return nil }

        if let marker = pending.range(of: Self.graphImageMarker) {
            var path = String(decoding: pending[marker.upperBound...], as: UTF8.self)
            pending.removeAll(keepingCapacity: true)
            if path.hasSuffix("\r") { path.removeLast() }
            path = path.trimmingCharacters(in: .whitespaces)
            // Do not wait for the newline: the path may be split across pipe
            // reads and the tail must not become a log line.
            discardingGraphPath = !complete
            return Record(text: nil, event: .graphImage(path))
        }

        // Match prompts in bytes so decoding never consumes a partial UTF-8 character.
        let matches = Self.interactive.compactMap { marker, event in
            pending.range(of: marker, options: .backwards).map { (end: $0.upperBound, event: event) }
        }
        if let first = matches.first {
            var event = first.event
            if case .authenticate(let kind) = event {
                if matches.contains(where: { $0.event != .authenticate(kind) }) {
                    event = .failure(Self.conflictingInput, .interactiveError)
                }
            } else if event == .ssoCallback,
                      matches.contains(where: { $0.event != .ssoCallback }) {
                event = .failure(Self.conflictingInput, .interactiveError)
            }
            if complete {
                pending.removeAll(keepingCapacity: true)
            } else if case .failure = event {
                pending.removeAll(keepingCapacity: true)
                discardingLine = true // Don't log a following captcha path or SSO URL.
            } else {
                pending.removeSubrange(..<(matches.map(\.end).max() ?? first.end))
            }
            return Record(text: nil, event: event)
        }
        // 含登录地址的提示只发事件，避免带查询参数的原文进入日志。
        if let hint = Self.hintEvent(in: pending) {
            pending.removeAll(keepingCapacity: true)
            return Record(text: nil, event: hint)
        }
        guard complete else { return nil }
        if pending.last == 13 { pending.removeLast() }
        let text = String(decoding: pending, as: UTF8.self)
        pending.removeAll(keepingCapacity: true)
        guard !text.allSatisfy(\.isWhitespace) else { return nil }
        return Record(text: text, event: Self.lineEvent(text))
    }

    private static func hintEvent(in data: Data) -> Event? {
        let suffix = Data(" to login, and catch the callback url".utf8)
        guard let suffixRange = data.range(of: suffix) else { return nil }
        let prefix = Data("Visit ".utf8)
        guard let prefixRange = data.range(of: prefix, options: [], in: data.startIndex..<suffixRange.lowerBound) else {
            return .ssoHint(nil)
        }
        let raw = String(decoding: data[prefixRange.upperBound..<suffixRange.lowerBound], as: UTF8.self)
        guard let url = URL(string: raw),
              url.scheme?.lowercased() == "https",
              url.host != nil else {
            return .ssoHint(nil)
        }
        return .ssoHint(url)
    }

    private static func lineEvent(_ text: String) -> Event? {
        if text.contains("VPN client started") { return .ready }
        if text.contains("WritePackets: server SHUTDOWN; running cleanup hooks and exiting for clean restart") {
            return .serverShutdownRestart
        }
        if text.contains("graph check code still required after second login attempt")
            || text.contains("The characters are incorrect or has expired!") {
            return .failure(captchaExpired, .captchaFailed)
        }
        if text.contains("Access is denied.") { return .failure("服务器拒绝访问。", .accessDenied) }
        if text.contains("listen failed") { return .failure("代理端口监听失败。", .listenFailed) }
        if text.contains("Invalid username or password!") || text.contains("ticket is empty") {
            return .failure("账号、密码或登录凭据无效。", .invalidDetail)
        }
        if text.contains("You are trying brute-force login on this IP address.") {
            return .failure("服务器暂时限制登录，请稍后重试。", .bruteForce)
        }
        if text.contains("Login failed") || text.contains("too many login failures") {
            return .failure("核心登录失败。", .otherLoginFailed)
        }
        if text.contains("unexpected newline") {
            return .failure("核心未接受认证输入。", .interactiveError)
        }
        if text.contains("auth type/login domain combination not found") {
            return .failure("服务器不支持所选登录域或认证类型。", .authNotAvailable)
        }
        if text.contains("invalid SID") || text.contains("l3-tunnel tunnel auth failed:") {
            return .failure("连接认证失效。", .authExpired)
        }
        if text.contains("client setup error") { return .failure("核心连接初始化失败。", .clientFailed) }
        if text.contains("panic") { return .failure("核心发生异常。", .other) }
        return nil
    }
}
