import Combine
import Foundation
import XCTest
@testable import EZ4Connect

final class ConnectionSessionTests: XCTestCase {
    @MainActor
    func testTextPromptsWriteExactBytesAndDoNotLogCredentialsOrAnswers() async throws {
        let rounds = [
            (marker: "Please enter your SMS code:", title: "短信验证码", allowsSkip: false, answer: "普通短信", wire: "普通短信\n"),
            (marker: "Please enter the SMS verification code:", title: "短信验证码", allowsSkip: true, answer: "第二短信", wire: "$第二短信\n"),
            (marker: "Please enter the TOTP token:", title: "TOTP 验证码", allowsSkip: false, answer: "otp-value", wire: "otp-value\n"),
            (marker: "Please enter the RADIUS token:", title: "RADIUS 动态口令", allowsSkip: true, answer: "radius-value", wire: "$radius-value\n"),
            (marker: "Please enter rand code:", title: "随机码", allowsSkip: false, answer: "rand-value", wire: "rand-value\n"),
        ]
        var script = #"printf 'credentials <%s> <%s>\n' "$ZJU_CONNECT_USERNAME" "$ZJU_CONNECT_PASSWORD""#
        for (index, round) in rounds.enumerated() {
            script += "\n" + #"""
            printf '%s' '\#(round.marker)' >&2
            /bin/dd bs=1 count=\#(round.wire.utf8.count) of="$0.round\#(index)" 2>/dev/null
            printf 'response \#(index): '
            /bin/cat "$0.round\#(index)"
            """#
        }
        script += "\n" + #"""
        printf 'VPN client started\n'
        IFS= read -r ignored || :
        """#
        let fixture = try FakeCore(script)
        defer { fixture.remove() }
        let session = ConnectionSession(coreURL: fixture.url)
        defer { session.disconnect() }
        var profile = fixtureProfile()
        profile.username = "offline-account"
        profile.password = "{{SECRET_bwzt3ajs}}"
        session.connect(profile)
        XCTAssertEqual(session.state, .starting)
        var previous: UUID?
        for (index, round) in rounds.enumerated() {
            try await eventually { session.prompt != nil && session.prompt?.id != previous }
            let prompt = try XCTUnwrap(session.prompt)
            XCTAssertEqual(session.state, .starting)
            XCTAssertEqual(prompt.title, round.title)
            XCTAssertEqual(prompt.allowsSkipping, round.allowsSkip)
            XCTAssertNil(prompt.sso)
            if let previous { session.submit("stale-answer", for: previous) }
            session.submit("invalid\r\nanswer", for: prompt.id)
            XCTAssertEqual(session.prompt?.id, prompt.id)
            session.submit(round.answer, for: prompt.id, skip: true)
            session.submit("duplicate-answer", for: prompt.id)
            XCTAssertNil(session.prompt)
            previous = prompt.id
            try await eventually { session.logs.contains(where: { $0.hasPrefix("response \(index): ") }) }
            XCTAssertEqual(try Data(contentsOf: fixture.url.appendingPathExtension("round\(index)")), Data(round.wire.utf8))
        }
        try await eventually { session.state == .running }
        let logs = session.logs.joined(separator: "\n")
        XCTAssertTrue(logs.contains("credentials <[已隐藏]> <[已隐藏]>"))
        for secret in [profile.username, profile.password] + rounds.map(\.answer) {
            XCTAssertFalse(logs.contains(secret))
        }
        session.disconnect()
        try await eventually { !session.isActive }
        XCTAssertEqual(session.state, .disconnected)
    }

    @MainActor
    func testCancelSendsOneCRLFAndOldPromptCannotAffectNextRun() async throws {
        let fixture = try FakeCore(#"""
        printf 'Please enter your TOTP code:' >&2
        /bin/cat > "$0.cancel"
        printf 'cancel-tail' >&2
        """#)
        defer { fixture.remove() }
        let session = ConnectionSession(coreURL: fixture.url)
        defer { session.disconnect() }
        let profile = fixtureProfile()
        session.connect(profile)
        try await eventually { session.prompt != nil }
        let first = try XCTUnwrap(session.prompt?.id)
        session.cancelAuthentication(first)
        session.cancelAuthentication(first)
        session.connect(profile)
        XCTAssertEqual(session.state, .stopping)
        try await eventually { session.state == .disconnected }
        let cancellation = fixture.url.appendingPathExtension("cancel")
        XCTAssertEqual(try Data(contentsOf: cancellation), Data([13, 10]))
        XCTAssertTrue(session.logs.contains("cancel-tail"))

        session.connect(profile)
        try await eventually { session.prompt != nil }
        let next = try XCTUnwrap(session.prompt?.id)
        XCTAssertNotEqual(next, first)
        session.cancelAuthentication(first)
        session.submit("stale-answer", for: first)
        XCTAssertEqual(session.prompt?.id, next)
        session.cancelAuthentication(next)
        try await eventually { session.state == .disconnected }
        XCTAssertEqual(try Data(contentsOf: cancellation), Data([13, 10]))
    }

    @MainActor
    func testRapidStopNeverPromotesLateReadyOrStartsASecondProcess() async throws {
        let fixture = try FakeCore(#"""
        trap 'printf "VPN client started\nlate-stop-tail"; exit 0' TERM
        printf 'waiting\n'
        IFS= read -r ignored || :
        printf 'VPN client started\nlate-stop-tail'
        """#)
        defer { fixture.remove() }
        let session = ConnectionSession(coreURL: fixture.url)
        defer { session.disconnect() }
        let profile = fixtureProfile()
        var transitions: [ConnectionState] = []
        let observer = session.$state.sink { transitions.append($0) }
        defer { observer.cancel() }

        session.connect(profile)
        session.connect(profile)
        session.disconnect()
        session.connect(profile)
        XCTAssertEqual(session.state, .stopping)
        try await eventually { session.state == .disconnected }
        XCTAssertEqual(transitions.filter { $0 == .starting }.count, 1)

        session.connect(profile)
        try await eventually { session.logs.contains("waiting") }
        session.disconnect()
        try await eventually { session.state == .disconnected }
        XCTAssertTrue(session.logs.contains(where: { $0.contains("late-stop-tail") }))
        XCTAssertFalse(transitions.contains(.running))
        XCTAssertNil(session.lastError)
    }

    @MainActor
    func testUnsupportedSudoStopsAndDoesNotExposePayload() async throws {
        let output = "SUDO_ASK_PASS"
        let fixture = try FakeCore("printf '%s' '\(output)' >&2\nIFS= read -r ignored || :")
        defer { fixture.remove() }
        let session = ConnectionSession(coreURL: fixture.url)
        defer { session.disconnect() }
        session.connect(fixtureProfile())
        try await eventually { session.state == .failed }
        XCTAssertTrue(session.lastError?.contains("TUN") == true)
        XCTAssertNil(session.prompt)
        XCTAssertFalse(session.logs.joined().contains(output))
    }

    @MainActor
    func testConflictingPromptsInOneWriteStopWithoutOpeningEitherPrompt() async throws {
        let fixture = try FakeCore(#"""
        printf 'Please enter your TOTP code:Please enter the RADIUS token:' >&2
        IFS= read -r ignored || :
        """#)
        defer { fixture.remove() }
        let session = ConnectionSession(coreURL: fixture.url)
        defer { session.disconnect() }
        var publishedPrompt = false
        let observer = session.$prompt.sink { if $0 != nil { publishedPrompt = true } }
        defer { observer.cancel() }

        session.connect(fixtureProfile())
        try await eventually { session.state == .failed }
        XCTAssertTrue(session.lastError?.contains("不同的认证输入") == true)
        XCTAssertFalse(publishedPrompt)
    }

    @MainActor
    func testExitUsesStderrTailAndBoundsLogs() async throws {
        let fixture = try FakeCore(#"""
        i=0
        while [ "$i" -lt 550 ]; do
            printf 'line %s\n' "$i"
            i=$((i + 1))
        done
        printf '%020000d\nlast ordinary line\n' 0
        printf 'Access is denied.' >&2
        exit 5
        """#)
        defer { fixture.remove() }
        let session = ConnectionSession(coreURL: fixture.url)
        defer { session.disconnect() }
        session.connect(fixtureProfile())
        try await eventually { session.state == .failed }
        XCTAssertEqual(session.lastError, "服务器拒绝访问。")
        XCTAssertFalse(session.logs.contains("line 0"))
        XCTAssertTrue(session.logs.contains("last ordinary line"))
        XCTAssertTrue(session.logs.contains("核心输出行过长，已省略。"))
        XCTAssertLessThanOrEqual(session.logs.count, 500)
        session.clearLogs()
        XCTAssertTrue(session.logs.isEmpty)
    }

    @MainActor
    func testUnknownStartupExitBecomesExplicitFailureWithExitCode() async throws {
        let fixture = try FakeCore(#"""
        printf 'starting without marker\n'
        exit 7
        """#)
        defer { fixture.remove() }
        let session = ConnectionSession(coreURL: fixture.url)
        defer { session.disconnect() }
        session.connect(fixtureProfile())

        try await eventually { session.state == .failed }
        XCTAssertFalse(session.isActive)
        XCTAssertNil(session.prompt)
        XCTAssertEqual(session.lastError, "核心在连接就绪前退出（退出码 7）。")
        let logs = session.logs.joined(separator: "\n")
        XCTAssertTrue(logs.contains("starting without marker"))
        XCTAssertTrue(logs.contains("核心在连接就绪前退出（退出码 7）。"))
    }

    @MainActor
    func testUserStopBeforeReadyDoesNotReportStartupFailure() async throws {
        let fixture = try FakeCore(#"""
        trap '' TERM
        printf 'before-ready-stop\n'
        exec /bin/sleep 10
        """#)
        defer { fixture.remove() }
        let session = ConnectionSession(coreURL: fixture.url)
        defer { session.disconnect() }
        session.connect(fixtureProfile())
        try await eventually { session.logs.contains("before-ready-stop") }
        session.disconnect()

        try await eventually { !session.isActive }
        XCTAssertEqual(session.state, .disconnected)
        XCTAssertNil(session.lastError)
        XCTAssertNil(session.prompt)
    }

    @MainActor
    func testMissingAndUnlaunchableCoreFailWithoutBecomingActive() throws {
        let fixture = try FakeCore("exit 0")
        defer { fixture.remove() }
        let missing = ConnectionSession(coreURL: fixture.directory.appendingPathComponent("missing"))
        missing.connect(fixtureProfile())
        XCTAssertEqual(missing.state, .failed)
        XCTAssertTrue(missing.lastError?.contains("找不到") == true)
        XCTAssertFalse(missing.isActive)

        try "#!/missing-fixture-interpreter\n".write(to: fixture.url, atomically: false, encoding: .utf8)
        let unlaunchable = ConnectionSession(coreURL: fixture.url)
        unlaunchable.connect(fixtureProfile())
        XCTAssertEqual(unlaunchable.state, .failed)
        XCTAssertTrue(unlaunchable.lastError?.contains("无法启动") == true)
        XCTAssertFalse(unlaunchable.isActive)
    }

    @MainActor
    func testCASSSOHintIsSplitThenExactNormalizedCallbackIsWrittenOnce() async throws {
        let expected = "https://vpn.example.invalid/passport/v1/auth/cas?b=2&ticket=fixture%2Ftoken&a=1\n"
        let fixture = try FakeCore(#"""
        printf 'credentials <%s> <%s>\n' "${ZJU_CONNECT_USERNAME:-}" "${ZJU_CONNECT_PASSWORD:-}"
        printf '2026/11/30 12:00:00 Visit https://vpn.example.invalid/login' >&2
        /bin/sleep 0.1
        printf '?token=start-secret to login, and catch the callback url\n' >&2
        printf 'Please enter the call'
        /bin/sleep 0.1
        printf 'back url:'
        /bin/dd bs=1 count=\#(expected.utf8.count) of="$0.callback" 2>/dev/null
        printf 'debug %s\n' "$(/bin/cat "$0.callback")"
        printf 'VPN client started\n'
        IFS= read -r ignored || :
        """#)
        defer { fixture.remove() }
        let session = ConnectionSession(coreURL: fixture.url)
        defer { session.disconnect() }
        var profile = ssoFixtureProfile(authType: "cas")
        profile.username = "sso-account"
        profile.password = "sso-credential"
        session.connect(profile)

        try await eventually { session.prompt != nil }
        let prompt = try XCTUnwrap(session.prompt)
        let request = try XCTUnwrap(prompt.sso)
        XCTAssertEqual(
            request.startURL.absoluteString,
            "https://vpn.example.invalid/login?token=start-secret"
        )
        XCTAssertEqual(prompt.title, "网页单点登录")
        XCTAssertFalse(prompt.allowsSkipping)

        session.submit("ticket", for: prompt.id)
        XCTAssertEqual(session.prompt?.id, prompt.id)

        let callbackFile = fixture.url.appendingPathExtension("callback")
        try await eventually { FileManager.default.fileExists(atPath: callbackFile.path) }
        XCTAssertEqual(try Data(contentsOf: callbackFile), Data())

        for invalid in [
            "http://vpn.example.invalid/passport/v1/auth/cas?ticket=x",
            "https://evil.example.invalid/passport/v1/auth/cas?ticket=x",
            "https://vpn.example.invalid/passport/v1/auth/cas?ticket=a&ticket=b",
        ] {
            XCTAssertFalse(session.submitSSOCallback(URL(string: invalid)!, for: prompt.id))
        }
        XCTAssertEqual(session.prompt?.id, prompt.id)
        XCTAssertEqual(try Data(contentsOf: callbackFile), Data())

        let callback = URL(
            string: "https://VPN.example.invalid:443/passport/v1/auth/cas?b=2&ticket=fixture%2Ftoken&a=1"
        )!
        XCTAssertTrue(session.submitSSOCallback(callback, for: prompt.id))
        XCTAssertFalse(session.submitSSOCallback(callback, for: prompt.id))
        XCTAssertFalse(
            session.submitSSOCallback(
                URL(string: "https://vpn.example.invalid/passport/v1/auth/cas?ticket=stale")!,
                for: UUID()
            )
        )
        XCTAssertNil(session.prompt)
        try await eventually { (try? Data(contentsOf: callbackFile)) == Data(expected.utf8) }
        try await eventually { session.state == .running }

        let logs = session.logs.joined(separator: "\n")
        XCTAssertTrue(logs.contains("credentials <> <>"))
        XCTAssertTrue(logs.contains("需要网页单点登录。"))
        XCTAssertFalse(logs.contains("Visit "))
        for secret in [
            "start-secret", "token=start", "fixture%2Ftoken", "fixture/token",
            "sso-account", "sso-credential",
        ] {
            XCTAssertFalse(logs.contains(secret), secret)
        }

        session.disconnect()
        try await eventually { !session.isActive }
        XCTAssertEqual(session.state, .disconnected)
    }

    @MainActor
    func testOAuth2UsesConfiguredStartAndPreservesCodeQuery() async throws {
        let expected = "https://vpn.example.invalid/passport/v1/auth/httpsOauth2?code=abc%2F123&state=null\n"
        let fixture = try FakeCore(#"""
        printf 'Visit https://idp.example.invalid/login?tenant=idp-secret to login, and catch the callback url\n' >&2
        printf 'Please enter the callback url:'
        /bin/dd bs=1 count=\#(expected.utf8.count) of="$0.callback" 2>/dev/null
        printf 'VPN client started\n'
        IFS= read -r ignored || :
        """#)
        defer { fixture.remove() }
        let session = ConnectionSession(coreURL: fixture.url)
        defer { session.disconnect() }
        var profile = ssoFixtureProfile(authType: "httpsOauth2")
        profile.ssoLoginURL = "https://sso.example.invalid/login?tenant=start-secret"
        session.connect(profile)

        try await eventually { session.prompt != nil }
        let prompt = try XCTUnwrap(session.prompt)
        let request = try XCTUnwrap(prompt.sso)
        XCTAssertEqual(request.startURL.absoluteString, profile.ssoLoginURL)

        let callbackFile = fixture.url.appendingPathExtension("callback")
        XCTAssertTrue(
            session.submitSSOCallback(
                URL(string: "https://vpn.example.invalid/passport/v1/auth/httpsOauth2?code=abc%2F123&state=null")!,
                for: prompt.id
            )
        )
        try await eventually { (try? Data(contentsOf: callbackFile)) == Data(expected.utf8) }
        try await eventually { session.state == .running }

        let logs = session.logs.joined(separator: "\n")
        XCTAssertFalse(logs.contains("Visit "))
        for secret in ["start-secret", "idp-secret", "abc%2F123", "tenant="] {
            XCTAssertFalse(logs.contains(secret), secret)
        }
        session.disconnect()
        try await eventually { !session.isActive }
    }

    @MainActor
    func testOAuth2WithoutHTTPSStartFailsInsteadOfGuessing() async throws {
        let fixture = try FakeCore(#"""
        printf 'Visit http://vpn.example.invalid/login?token=insecure to login, and catch the callback url\n' >&2
        printf 'Please enter the callback url:'
        IFS= read -r ignored || :
        """#)
        defer { fixture.remove() }
        let session = ConnectionSession(coreURL: fixture.url)
        defer { session.disconnect() }
        session.connect(ssoFixtureProfile(authType: "httpsOauth2"))

        try await eventually { session.state == .failed }
        XCTAssertTrue(session.lastError?.contains("登录页地址") == true)
        XCTAssertNil(session.prompt)
        let logs = session.logs.joined(separator: "\n")
        XCTAssertFalse(logs.contains("insecure"))
        XCTAssertFalse(logs.contains("Visit "))
    }

    @MainActor
    func testInvalidSSOCallbackOriginPathAndTicketNeverReachCore() async throws {
        let expected = "https://vpn.example.invalid/passport/v1/auth/cas?ticket=accepted\n"
        let fixture = try FakeCore(#"""
        printf 'Please enter the callback url:'
        /bin/dd bs=1 count=\#(expected.utf8.count) of="$0.callback" 2>/dev/null
        printf 'VPN client started\n'
        IFS= read -r ignored || :
        """#)
        defer { fixture.remove() }
        let session = ConnectionSession(coreURL: fixture.url)
        defer { session.disconnect() }
        session.connect(ssoFixtureProfile(authType: "cas"))

        try await eventually { session.prompt != nil }
        let prompt = try XCTUnwrap(session.prompt)
        let request = try XCTUnwrap(prompt.sso)
        XCTAssertEqual(
            request.startURL.absoluteString,
            "https://vpn.example.invalid/passport/v1/public/casLogin?sfDomain=Radius"
        )
        let callbackFile = fixture.url.appendingPathExtension("callback")
        try await eventually { FileManager.default.fileExists(atPath: callbackFile.path) }
        XCTAssertEqual(try Data(contentsOf: callbackFile), Data())

        let invalid = [
            "http://vpn.example.invalid/passport/v1/auth/cas?ticket=x",
            "https://evil.example.invalid/passport/v1/auth/cas?ticket=x",
            "https://vpn.example.invalid:444/passport/v1/auth/cas?ticket=x",
            "https://vpn.example.invalid/passport/v1/auth/cas/extra?ticket=x",
            "https://vpn.example.invalid/passport/v1/auth/httpsOauth2?ticket=x",
            "https://vpn.example.invalid/passport/v1/auth/cas?sfDomain=Radius",
            "https://vpn.example.invalid/passport/v1/auth/cas?ticket=",
            "https://vpn.example.invalid/passport/v1/auth/cas?ticket=a&ticket=b",
            "https://vpn.example.invalid/passport/v1/auth/cas?%74icket=x&ticket=y",
            "https://vpn.example.invalid/passport/v1/auth/cas?ticket=a#fragment",
            "https://user:credential@vpn.example.invalid/passport/v1/auth/cas?ticket=x",
        ]
        for value in invalid {
            XCTAssertFalse(
                session.submitSSOCallback(try XCTUnwrap(URL(string: value)), for: prompt.id),
                value
            )
            XCTAssertEqual(session.prompt?.id, prompt.id, value)
        }
        XCTAssertEqual(try Data(contentsOf: callbackFile), Data())

        XCTAssertTrue(
            session.submitSSOCallback(
                URL(string: "https://vpn.example.invalid/passport/v1/auth/cas?ticket=accepted")!,
                for: prompt.id
            )
        )
        try await eventually { (try? Data(contentsOf: callbackFile)) == Data(expected.utf8) }
        try await eventually { session.state == .running }
    }

    @MainActor
    func testSSOCancellationStopsAndRejectsStalePromptOnNextRun() async throws {
        let fixture = try FakeCore(#"""
        printf 'Please enter the callback url:'
        /bin/cat > "$0.cancel"
        """#)
        defer { fixture.remove() }
        let session = ConnectionSession(coreURL: fixture.url)
        defer { session.disconnect() }
        let profile = ssoFixtureProfile(authType: "cas")

        session.connect(profile)
        try await eventually { session.prompt != nil }
        let first = try XCTUnwrap(session.prompt?.id)
        XCTAssertNotNil(session.prompt?.sso)
        session.cancelAuthentication(first)
        session.cancelAuthentication(first)
        try await eventually { session.state == .disconnected }
        let cancellation = fixture.url.appendingPathExtension("cancel")
        XCTAssertEqual(try Data(contentsOf: cancellation), Data([13, 10]))

        session.connect(profile)
        try await eventually { session.prompt != nil && session.prompt?.id != first }
        let second = try XCTUnwrap(session.prompt?.id)
        XCTAssertFalse(
            session.submitSSOCallback(
                URL(string: "https://vpn.example.invalid/passport/v1/auth/cas?ticket=stale")!,
                for: first
            )
        )
        session.cancelAuthentication(first)
        XCTAssertEqual(session.prompt?.id, second)
        session.cancelAuthentication(second)
        try await eventually { session.state == .disconnected }
        XCTAssertEqual(try Data(contentsOf: cancellation), Data([13, 10]))
    }

    @MainActor
    func testSSORequiresExplicitATrustCASOrOAuth2() async throws {
        let hint = "Visit https://example.invalid/?ticket=fixture-ticket to login, and catch the callback url"
        let callbackPrompt = "Please enter the callback url:"
        let cases: [(String, (inout ConnectionProfile) -> Void)] = [
            (hint, { _ in }),
            (callbackPrompt, { _ in }),
            (hint, { $0.vpnProtocol = .aTrust; $0.authType = "psw" }),
            (callbackPrompt, { $0.vpnProtocol = .aTrust; $0.authType = "" }),
        ]
        for (output, configure) in cases {
            let fixture = try FakeCore("printf '%s' '\(output)' >&2\nIFS= read -r ignored || :")
            defer { fixture.remove() }
            let session = ConnectionSession(coreURL: fixture.url)
            var profile = fixtureProfile()
            configure(&profile)
            session.connect(profile)
            try await eventually { session.state == .failed }
            XCTAssertTrue(session.lastError?.contains("未启用 SSO") == true, output)
            XCTAssertNil(session.prompt)
            XCTAssertFalse(session.logs.joined().contains(output))
            session.disconnect()
        }
    }

    @MainActor
    func testATrustCoordinateCaptchaCarriesPrivateImageAndSubmitsCompactJSON() async throws {
        let expected = #"{"coordinates":[[12,8],[30,20]],"height":40,"width":120}"#
        let wireCount = expected.utf8.count + 1
        let fixture = try FakeCore(#"""
        graph=""
        while [ "$#" -gt 0 ]; do
            case "$1" in
                -graph-code-file) graph="$2"; shift 2 ;;
                *) shift ;;
            esac
        done
        printf 'fake-png-bytes' > "$graph"
        printf '%s' "$graph" > "$0.graphpath"
        printf 'Graph check code saved to %s\n' "$graph" >&2
        printf 'Please enter the graph check code ' >&2
        /bin/sleep 0.05
        printf 'JSON:' >&2
        /bin/dd bs=1 count=\#(wireCount) of="$0.captcha" 2>/dev/null
        printf 'VPN client started\n'
        IFS= read -r ignored || :
        """#)
        defer { fixture.remove() }
        let session = ConnectionSession(coreURL: fixture.url)
        defer { session.disconnect() }
        var profile = fixtureProfile()
        profile.vpnProtocol = .aTrust
        profile.authType = "psw"
        session.connect(profile)

        try await eventually { session.prompt != nil }
        let prompt = try XCTUnwrap(session.prompt)
        XCTAssertEqual(prompt.title, "图形验证码")
        XCTAssertFalse(prompt.allowsSkipping)
        XCTAssertNil(prompt.sso)
        let captcha = try XCTUnwrap(prompt.captcha)
        XCTAssertFalse(captcha.isText)
        XCTAssertEqual(captcha.imageData, Data("fake-png-bytes".utf8))

        session.submit("A1b2", for: prompt.id)
        XCTAssertEqual(session.prompt?.id, prompt.id)
        XCTAssertTrue(session.logs.contains("请在图形验证码图片上点击坐标后提交。"))

        session.submitCaptcha(
            [CaptchaPoint(x: 12, y: 8), CaptchaPoint(x: 30, y: 20)],
            width: 120, height: 40, for: prompt.id
        )
        XCTAssertNil(session.prompt)
        let captchaFile = fixture.url.appendingPathExtension("captcha")
        try await eventually {
            (try? String(contentsOf: captchaFile, encoding: .utf8)) == expected + "\n"
        }
        XCTAssertEqual(try String(contentsOf: captchaFile, encoding: .utf8), expected + "\n")
        try await eventually { session.state == .running }

        let graphPath = try String(
            contentsOf: fixture.url.appendingPathExtension("graphpath"), encoding: .utf8
        )
        let logs = session.logs.joined(separator: "\n")
        XCTAssertFalse(logs.contains(graphPath))
        XCTAssertFalse(logs.contains("Graph check code saved"))
    }

    @MainActor
    func testEasyConnectCaptchaUsesTrimmedTextAndRetryUsesFreshImage() async throws {
        let fixture = try FakeCore(#"""
        graph=""
        while [ "$#" -gt 0 ]; do
            case "$1" in
                -graph-code-file) graph="$2"; shift 2 ;;
                *) shift ;;
            esac
        done
        printf '%s' "$graph" > "$0.graphpath"
        printf 'first-image' > "$graph"
        printf 'Graph check code saved to %s\n' "$graph" >&2
        printf 'Please enter rand code:'
        /bin/dd bs=1 count=5 of="$0.first" 2>/dev/null
        printf 'The characters are incorrect or has expired!\n' >&2
        printf 'second-image' > "$graph"
        printf 'Graph check code saved to %s\n' "$graph" >&2
        printf 'Please enter rand code:'
        /bin/dd bs=1 count=5 of="$0.second" 2>/dev/null
        printf 'VPN client started\n'
        IFS= read -r ignored || :
        """#)
        defer { fixture.remove() }
        let session = ConnectionSession(coreURL: fixture.url)
        defer { session.disconnect() }
        session.connect(fixtureProfile())

        try await eventually { session.prompt != nil }
        let first = try XCTUnwrap(session.prompt)
        XCTAssertEqual(first.title, "图形验证码")
        XCTAssertTrue(try XCTUnwrap(first.captcha).isText)
        XCTAssertEqual(try XCTUnwrap(first.captcha).imageData, Data("first-image".utf8))

        session.submit(" A1b2 ", for: first.id, skip: true)
        let firstFile = fixture.url.appendingPathExtension("first")
        try await eventually { (try? Data(contentsOf: firstFile)) == Data("A1b2\n".utf8) }
        XCTAssertEqual(try Data(contentsOf: firstFile), Data("A1b2\n".utf8))

        try await eventually { session.prompt != nil && session.prompt?.id != first.id }
        let second = try XCTUnwrap(session.prompt)
        XCTAssertEqual(second.title, "图形验证码")
        XCTAssertEqual(try XCTUnwrap(second.captcha).imageData, Data("second-image".utf8))
        XCTAssertNotEqual(second.id, first.id)

        session.submit("B2c3", for: second.id)
        let secondFile = fixture.url.appendingPathExtension("second")
        try await eventually { (try? Data(contentsOf: secondFile)) == Data("B2c3\n".utf8) }
        XCTAssertEqual(try Data(contentsOf: secondFile), Data("B2c3\n".utf8))
        try await eventually { session.state == .running }

        let graphPath = try String(
            contentsOf: fixture.url.appendingPathExtension("graphpath"), encoding: .utf8
        )
        let logs = session.logs.joined(separator: "\n")
        XCTAssertFalse(logs.contains(graphPath))
        XCTAssertFalse(logs.contains("Graph check code saved"))
        XCTAssertTrue(logs.contains("图形验证码不正确或已过期，请重试。"))
    }

    @MainActor
    func testLateGraphImageFromOtherPipeUpgradesOpenRandomPromptInPlace() async throws {
        let fixture = try FakeCore(#"""
        graph=""
        while [ "$#" -gt 0 ]; do
            case "$1" in
                -graph-code-file) graph="$2"; shift 2 ;;
                *) shift ;;
            esac
        done
        printf '%s' "$graph" > "$0.graphpath"
        printf 'Please enter rand code:'
        while [ ! -f "$0.release-image" ]; do /bin/sleep 0.02; done
        printf 'late-image' > "$graph"
        printf 'Graph check code saved to %s\n' "$graph" >&2
        /bin/dd bs=1 count=5 of="$0.answer" 2>/dev/null
        printf 'VPN client started\n'
        IFS= read -r ignored || :
        """#)
        defer { fixture.remove() }
        let session = ConnectionSession(coreURL: fixture.url)
        defer { session.disconnect() }
        session.connect(fixtureProfile())

        try await eventually { session.prompt != nil }
        let first = try XCTUnwrap(session.prompt)
        XCTAssertEqual(first.title, "随机码")
        XCTAssertNil(first.captcha)

        let release = fixture.url.appendingPathExtension("release-image")
        try Data().write(to: release)
        try await eventually {
            session.prompt?.id == first.id && session.prompt?.captcha != nil
        }
        let upgraded = try XCTUnwrap(session.prompt)
        XCTAssertEqual(upgraded.id, first.id)
        XCTAssertEqual(upgraded.title, "图形验证码")
        XCTAssertFalse(upgraded.allowsSkipping)
        let captcha = try XCTUnwrap(upgraded.captcha)
        XCTAssertTrue(captcha.isText)
        XCTAssertEqual(captcha.imageData, Data("late-image".utf8))

        session.submit(" A1b2 ", for: first.id, skip: true)
        let answerFile = fixture.url.appendingPathExtension("answer")
        try await eventually { (try? Data(contentsOf: answerFile)) == Data("A1b2\n".utf8) }
        XCTAssertEqual(try Data(contentsOf: answerFile), Data("A1b2\n".utf8))
        try await eventually { session.state == .running }
        XCTAssertNil(session.lastError)

        let graphPath = try String(
            contentsOf: fixture.url.appendingPathExtension("graphpath"), encoding: .utf8
        )
        let logs = session.logs.joined(separator: "\n")
        XCTAssertTrue(logs.contains("需要随机码。"))
        XCTAssertTrue(logs.contains("需要图形验证码。"))
        XCTAssertFalse(logs.contains(graphPath))
        XCTAssertFalse(logs.contains("Graph check code saved"))
    }

    @MainActor
    func testCaptchaSymlinkIsRejectedWithoutReadingOrLoggingThePath() async throws {
        let fixture = try FakeCore(#"""
        graph=""
        while [ "$#" -gt 0 ]; do
            case "$1" in
                -graph-code-file) graph="$2"; shift 2 ;;
                *) shift ;;
            esac
        done
        /bin/ln -s /etc/hosts "$graph"
        printf '%s' "$graph" > "$0.graphpath"
        printf 'Graph check code saved to %s\n' "$graph" >&2
        printf 'Please enter the graph check code JSON:' >&2
        /bin/cat > "$0.cancel"
        """#)
        defer { fixture.remove() }
        let session = ConnectionSession(coreURL: fixture.url)
        defer { session.disconnect() }
        var publishedPrompt = false
        let observer = session.$prompt.sink { if $0 != nil { publishedPrompt = true } }
        defer { observer.cancel() }
        var profile = fixtureProfile()
        profile.vpnProtocol = .aTrust
        profile.authType = "psw"
        session.connect(profile)

        try await eventually { session.state == .failed }
        XCTAssertNil(session.prompt)
        XCTAssertFalse(publishedPrompt)
        XCTAssertTrue(session.lastError?.contains("图形验证码图片不可用") == true)
        let graphPath = try String(
            contentsOf: fixture.url.appendingPathExtension("graphpath"), encoding: .utf8
        )
        let logs = session.logs.joined(separator: "\n")
        XCTAssertFalse(logs.contains(graphPath))
        XCTAssertFalse(logs.contains("/etc/hosts"))
        XCTAssertFalse(logs.contains("Graph check code saved"))
    }

    @MainActor
    func testConnectRegistersCorePrintableSecretsAndForwardsRedactedLogs() async throws {
        let fixture = try FakeCore(#"""
        printf 'acct-secret pw-secret cert-secret totp-secret 2025550101 1-2025550101\n'
        printf 'ss://ss-secret@example.invalid:8388 http://dial-secret@proxy.invalid:8080\n'
        printf 'https://sso.example.invalid/login?ticket=sso-query-secret\n'
        printf 'VPN client started\n'
        IFS= read -r ignored || :
        """#)
        defer { fixture.remove() }
        let session = ConnectionSession(coreURL: fixture.url)
        defer { session.disconnect() }
        var forwarded: [String] = []
        session.onLog = { forwarded.append($0) }
        var profile = fixtureProfile()
        profile.vpnProtocol = .aTrust
        profile.authType = "psw"
        profile.username = "acct-secret"
        profile.password = "pw-secret"
        profile.certPassword = "cert-secret"
        profile.totpSecret = "totp-secret"
        profile.phoneCountryCode = "1"
        profile.phoneNumber = "2025550101"
        profile.proxy.shadowsocksURL = "ss://ss-secret@example.invalid:8388"
        profile.proxy.dialDirectProxy = "http://dial-secret@proxy.invalid:8080"
        profile.ssoLoginURL = "https://sso.example.invalid/login?ticket=sso-query-secret"
        session.connect(profile)

        try await eventually { session.state == .running }
        let secrets = [
            "acct-secret", "pw-secret", "cert-secret", "totp-secret",
            "2025550101", "1-2025550101", "ss-secret", "dial-secret", "sso-query-secret",
        ]
        let logs = session.logs.joined(separator: "\n")
        let forwardedLog = forwarded.joined(separator: "\n")
        XCTAssertTrue(logs.contains("[已隐藏]"))
        for secret in secrets {
            XCTAssertFalse(logs.contains(secret), secret)
            XCTAssertFalse(forwardedLog.contains(secret), secret)
        }
        XCTAssertTrue(forwarded.allSatisfy { $0.count <= 2048 })
        XCTAssertFalse(forwarded.isEmpty)
    }
}

private func ssoFixtureProfile(authType: String, serverPort: Int = 443) -> ConnectionProfile {
    var profile = ConnectionProfile()
    profile.vpnProtocol = .aTrust
    profile.server = "vpn.example.invalid"
    profile.serverPort = serverPort
    profile.authType = authType
    profile.loginDomain = "Radius"
    return profile
}
