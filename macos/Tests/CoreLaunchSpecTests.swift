import Foundation
import XCTest
@testable import EZ4Connect

final class CoreLaunchSpecTests: XCTestCase {
    private let shell = URL(fileURLWithPath: "/bin/sh")

    func testEasyConnectArgumentsAndCredentialEnvironment() throws {
        var profile = ConnectionProfile()
        profile.server = " vpn.example.invalid "
        profile.username = "fixture-user"
        profile.password = "fixture-credential"
        profile.loginDomain = "ignored"
        profile.authType = "cas" // aTrust-only parameters must not affect EasyConnect.
        let spec = try CoreLaunchSpec(profile: profile, coreURL: shell, inheritedEnvironment: [
            "HOME": "/fixture/home",
            "ZJU_CONNECT_USERNAME": "stale-user",
            "ZJU_CONNECT_PASSWORD": "stale-credential",
            "ZJU_CONNECT_TOTP_SECRET": "stale-totp",
            "ZJU_CONNECT_CONFIG": "/fixture/old.toml",
            "ZJU_CONNECT_TUN_MODE": "true",
            "SSH_AUTH_SOCK": "/fixture/socket",
            "GH_TOKEN": "fixture-token",
        ])

        XCTAssertEqual(spec.executableURL, shell)
        XCTAssertEqual(spec.arguments, [
            "-protocol", "easyconnect", "-graph-code-file", "/dev/null",
            "-server", "vpn.example.invalid", "-port", "443",
            "-socks-bind", "127.0.0.1:11080", "-http-bind", "127.0.0.1:11081",
        ])
        XCTAssertEqual(spec.environment, [
            "HOME": "/fixture/home", "ZJU_CONNECT_USERNAME": "fixture-user",
            "ZJU_CONNECT_PASSWORD": "fixture-credential",
        ])
        XCTAssertFalse(spec.summary.contains("fixture-user"))
        XCTAssertFalse(spec.summary.contains("fixture-credential"))
    }

    func testATrustArgumentOrderAndOmittedDefaults() throws {
        var profile = ConnectionProfile()
        profile.vpnProtocol = .aTrust
        profile.authType = " auth/psw "
        profile.loginDomain = "Radius"
        profile.server = "2001:db8::1"
        profile.serverPort = 0
        profile.socksPort = 0
        profile.httpPort = 8081
        let spec = try CoreLaunchSpec(profile: profile, coreURL: shell, inheritedEnvironment: [
            "ZJU_CONNECT_USERNAME": "stale-user", "ZJU_CONNECT_PASSWORD": "stale-credential",
            "ZJU_CONNECT_CERT_FILE": "/fixture/stale.p12", "ZJU_CONNECT_CERT_PASSWORD": "stale-cert-credential",
        ])

        XCTAssertEqual(spec.arguments, [
            "-protocol", "atrust", "-graph-code-file", "/dev/null",
            "-auth-type", "auth/psw", "-login-domain", "Radius", "-server", "2001:db8::1",
            "-socks-bind", "127.0.0.1:0", "-http-bind", "127.0.0.1:8081",
        ])
        XCTAssertTrue(spec.environment.isEmpty)
    }

    func testSMSLoginKeepsPhoneOutOfArgumentsByDefault() throws {
        var profile = ConnectionProfile()
        profile.vpnProtocol = .aTrust
        profile.server = "vpn.example.invalid"
        profile.authType = " smsCheckCode "
        profile.phoneNumber = "00000000000"

        let spec = try CoreLaunchSpec(profile: profile, coreURL: shell, inheritedEnvironment: [:])
        XCTAssertEqual(spec.environment, ["ZJU_CONNECT_PHONE": "86-" + profile.phoneNumber])
        XCTAssertFalse(spec.arguments.contains("-phone"))

        profile.credentialsAsArguments = true
        let explicit = try CoreLaunchSpec(profile: profile, coreURL: shell, inheritedEnvironment: [:])
        XCTAssertTrue(explicit.environment.isEmpty)
        XCTAssertEqual(Array(explicit.arguments.prefix(2)), ["-phone", "86-" + profile.phoneNumber])
    }

    func testProxyURLsUseCredentialEnvironmentByDefault() throws {
        var profile = ConnectionProfile()
        profile.server = "vpn.example.invalid"
        profile.proxy.shadowsocksURL = "ss://fixture@example.invalid:1080"
        profile.proxy.dialDirectProxy = "http://fixture@example.invalid:8080"
        let spec = try CoreLaunchSpec(profile: profile, coreURL: shell, inheritedEnvironment: [:])
        XCTAssertEqual(spec.environment, [
            "ZJU_CONNECT_SHADOWSOCKS_URL": profile.proxy.shadowsocksURL,
            "ZJU_CONNECT_DIAL_DIRECT_PROXY": profile.proxy.dialDirectProxy,
        ])
        XCTAssertFalse(spec.arguments.contains("-shadowsocks-url"))
        XCTAssertFalse(spec.arguments.contains("-dial-direct-proxy"))
    }

    func testExtraArgumentsCannotOverrideManagedCredentialsOrRuntimeFiles() throws {
        var profile = ConnectionProfile()
        profile.server = "vpn.example.invalid"
        for name in ["username", "password", "cert-password", "phone", "login-domain", "totp-secret", "cas-ticket", "resource-file"] {
            for form in ["-\(name) value", "--\(name)=value"] {
                profile.extraArguments = form
                XCTAssertThrowsError(try CoreLaunchSpec(profile: profile, coreURL: shell), form) {
                    XCTAssertEqual($0 as? CoreLaunchSpec.LaunchError, .managedArguments)
                }
            }
        }
        profile.extraArguments = "-debug-dump"
        let spec = try CoreLaunchSpec(profile: profile, coreURL: shell)
        XCTAssertEqual(spec.arguments.last, "-debug-dump")
    }

    func testDefaultLookupUsesOnlyTheAppBundle() throws {
        let fixture = try FakeCore("exit 0")
        defer { fixture.remove() }
        let bundle = fixture.directory.appendingPathComponent("Preview.app", isDirectory: true)
        let bundledCore = bundle.appendingPathComponent("Contents/MacOS/zju-connect")
        let environment = ["PATH": fixture.directory.path]
        var profile = ConnectionProfile()
        profile.server = "vpn.example.invalid"

        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: fixture.url.path))
        XCTAssertThrowsError(try CoreLaunchSpec(profile: profile, bundleURL: bundle, inheritedEnvironment: environment)) {
            XCTAssertEqual($0 as? CoreLaunchSpec.LaunchError, .missingCore)
        }
        try FileManager.default.createDirectory(at: bundledCore.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: fixture.url, to: bundledCore)
        let spec = try CoreLaunchSpec(profile: profile, bundleURL: bundle, inheritedEnvironment: environment)
        XCTAssertEqual(spec.executableURL, bundledCore)
    }

    func testInvalidPortAndExplicitSSOArguments() throws {
        var profile = ConnectionProfile()
        profile.server = "vpn.example.invalid"
        profile.httpPort = 65536
        XCTAssertThrowsError(try CoreLaunchSpec(profile: profile, coreURL: shell)) {
            XCTAssertEqual($0 as? CoreLaunchSpec.LaunchError, .invalidPort)
        }
        profile.httpPort = 11081
        profile.vpnProtocol = .aTrust
        profile.server = " VPN.Example.INVALID "
        profile.username = "sso-account"
        profile.password = "sso-credential"
        profile.loginDomain = "Radius"
        profile.ssoLoginURL = "https://vpn.example.invalid/login"

        for (authType, qualifiedType) in [("cas", "auth/cas"), ("auth/httpsOauth2", "auth/httpsOauth2")] {
            profile.authType = authType
            let spec = try CoreLaunchSpec(profile: profile, coreURL: shell, inheritedEnvironment: [
                "HOME": "/fixture/home",
                "ZJU_CONNECT_USERNAME": "stale-user",
                "ZJU_CONNECT_PASSWORD": "stale-credential",
            ])
            XCTAssertEqual(spec.arguments, [
                "-protocol", "atrust", "-graph-code-file", "/dev/null",
                "-auth-type", qualifiedType, "-login-domain", "Radius",
                "-server", "vpn.example.invalid", "-port", "443",
                "-socks-bind", "127.0.0.1:11080", "-http-bind", "127.0.0.1:11081",
            ])
            // SSO 不把账号密码交给核心。
            XCTAssertEqual(spec.environment, ["HOME": "/fixture/home"])
            XCTAssertFalse(spec.summary.contains("sso-account"))
            // 核心收到的 -server 与回跳 origin 使用同一规范主机。
            let request = try SSOLoginRequest(
                profile: profile,
                method: try XCTUnwrap(SSOLoginMethod(authType: authType))
            )
            let serverIndex = try XCTUnwrap(spec.arguments.firstIndex(of: "-server")) + 1
            XCTAssertEqual(spec.arguments[serverIndex], request.callbackHost)
        }
    }

    func testSSOLoginMethodParsingAndProfileDefaults() {
        XCTAssertEqual(SSOLoginMethod(authType: "cas"), .cas)
        XCTAssertEqual(SSOLoginMethod(authType: "auth/cas"), .cas)
        XCTAssertEqual(SSOLoginMethod(authType: " httpsOauth2 "), .httpsOauth2)
        XCTAssertEqual(SSOLoginMethod(authType: "auth/httpsOauth2"), .httpsOauth2)
        XCTAssertNil(SSOLoginMethod(authType: "psw"))
        XCTAssertNil(SSOLoginMethod(authType: ""))
        XCTAssertEqual(ConnectionProfile().ssoLoginURL, "")
    }

    func testSSOStartURLUsesConfiguredValueThenHintThenCASFallback() throws {
        var profile = ConnectionProfile()
        profile.vpnProtocol = .aTrust
        profile.server = "vpn.example.invalid"
        profile.serverPort = 10443
        profile.loginDomain = "Radius"
        profile.authType = "cas"
        profile.ssoLoginURL = " https://login.example.invalid/cas?tenant=one "
        var request = try SSOLoginRequest(profile: profile, method: .cas)
        XCTAssertEqual(request.startURL.absoluteString, "https://login.example.invalid/cas?tenant=one")

        profile.ssoLoginURL = "/passport/v1/public/casLogin?lang=zh"
        request = try SSOLoginRequest(profile: profile, method: .cas)
        XCTAssertEqual(
            request.startURL.absoluteString,
            "https://vpn.example.invalid:10443/passport/v1/public/casLogin?lang=zh"
        )

        for invalid in [
            "//evil.example.invalid/login",
            "http://vpn.example.invalid/login",
            "relative/login",
            "https:///missing-host",
        ] {
            profile.ssoLoginURL = invalid
            XCTAssertThrowsError(try SSOLoginRequest(profile: profile, method: .cas), invalid) {
                XCTAssertEqual($0 as? SSOLoginRequest.RequestError, .invalidStartURL)
            }
        }

        profile.ssoLoginURL = ""
        let hint = URL(string: "https://idp.example.invalid/login?state=hint")!
        let hinted = try SSOLoginRequest(profile: profile, method: .cas, hintURL: hint)
        XCTAssertEqual(hinted.startURL, hint)
        let fallback = try SSOLoginRequest(profile: profile, method: .cas)
        XCTAssertEqual(
            fallback.startURL.absoluteString,
            "https://vpn.example.invalid:10443/passport/v1/public/casLogin?sfDomain=Radius"
        )

        XCTAssertThrowsError(try SSOLoginRequest(profile: profile, method: .httpsOauth2)) {
            XCTAssertEqual($0 as? SSOLoginRequest.RequestError, .missingStartURL)
        }
        let insecureHint = URL(string: "http://idp.example.invalid/login")!
        XCTAssertThrowsError(
            try SSOLoginRequest(profile: profile, method: .httpsOauth2, hintURL: insecureHint)
        ) {
            XCTAssertEqual($0 as? SSOLoginRequest.RequestError, .missingStartURL)
        }

        profile.ssoLoginURL = "https://vpn.example.invalid:10443/passport/v1/auth/cas?ticket=circular"
        XCTAssertThrowsError(try SSOLoginRequest(profile: profile, method: .cas)) {
            XCTAssertEqual($0 as? SSOLoginRequest.RequestError, .callbackAsStartURL)
        }
    }

    func testSSOCallbackMatchesExactOriginPathAndSingleTicket() throws {
        func ssoProfile(authType: String, serverPort: Int = 443) -> ConnectionProfile {
            var profile = ConnectionProfile()
            profile.vpnProtocol = .aTrust
            profile.server = "vpn.example.invalid"
            profile.serverPort = serverPort
            profile.authType = authType
            profile.loginDomain = "Radius"
            profile.ssoLoginURL = "https://vpn.example.invalid/login"
            return profile
        }

        let cas = try SSOLoginRequest(profile: ssoProfile(authType: "cas"), method: .cas)
        let callback = URL(
            string: "https://VPN.example.invalid:443/passport/v1/auth/cas?b=2&ticket=fixture%2Ftoken&a=1"
        )!
        XCTAssertTrue(cas.isCallbackEndpoint(callback))
        XCTAssertEqual(
            cas.callbackValue(callback),
            "https://vpn.example.invalid/passport/v1/auth/cas?b=2&ticket=fixture%2Ftoken&a=1"
        )

        let invalid = [
            "http://vpn.example.invalid/passport/v1/auth/cas?ticket=x",
            "https://evil.example.invalid/passport/v1/auth/cas?ticket=x",
            "https://vpn.example.invalid:444/passport/v1/auth/cas?ticket=x",
            "https://vpn.example.invalid/passport/v1/auth/cas/extra?ticket=x",
            "https://vpn.example.invalid/passport/v1/auth/cas/?ticket=x",
            "https://vpn.example.invalid/passport/v1/auth/%63as?ticket=x",
            "https://vpn.example.invalid/passport/v1/auth/httpsOauth2?ticket=x",
            "https://vpn.example.invalid/passport/v1/auth/cas?sfDomain=Radius",
            "https://vpn.example.invalid/passport/v1/auth/cas?ticket=",
            "https://vpn.example.invalid/passport/v1/auth/cas?ticket=a&ticket=b",
            "https://vpn.example.invalid/passport/v1/auth/cas?%74icket=x&ticket=y",
            "https://vpn.example.invalid/passport/v1/auth/cas?ticket=a#fragment",
            "https://user:credential@vpn.example.invalid/passport/v1/auth/cas?ticket=x",
        ]
        for value in invalid {
            XCTAssertNil(cas.callbackValue(URL(string: value)!), value)
        }
        // 供 WebKit 预拦截：已知终点即使 query/userinfo/fragment 无效也要命中。
        XCTAssertTrue(
            cas.isCallbackEndpoint(URL(string: "https://vpn.example.invalid/passport/v1/auth/cas#frag")!)
        )
        XCTAssertTrue(
            cas.isCallbackEndpoint(
                URL(string: "https://user:credential@vpn.example.invalid/passport/v1/auth/cas")!
            )
        )

        let customPort = try SSOLoginRequest(
            profile: ssoProfile(authType: "cas", serverPort: 10443),
            method: .cas
        )
        XCTAssertNil(
            customPort.callbackValue(
                URL(string: "https://vpn.example.invalid/passport/v1/auth/cas?ticket=x")!
            )
        )
        XCTAssertEqual(
            customPort.callbackValue(
                URL(string: "https://vpn.example.invalid:10443/passport/v1/auth/cas?ticket=x")!
            ),
            "https://vpn.example.invalid:10443/passport/v1/auth/cas?ticket=x"
        )

        let oauth = try SSOLoginRequest(
            profile: ssoProfile(authType: "httpsOauth2"),
            method: .httpsOauth2
        )
        let oauthCallback = URL(
            string: "https://vpn.example.invalid/passport/v1/auth/httpsOauth2?code=abc%2F123&state=null"
        )!
        XCTAssertEqual(
            oauth.callbackValue(oauthCallback),
            "https://vpn.example.invalid/passport/v1/auth/httpsOauth2?code=abc%2F123&state=null"
        )
        XCTAssertNil(oauth.callbackValue(callback))
        XCTAssertNil(cas.callbackValue(oauthCallback))
    }

    func testParserSuppressesSplitSSOHintAndStandaloneCallbackPrompt() {
        var parser = CoreOutputParser()
        XCTAssertTrue(
            parser.append(
                Data("2026/11/30 12:00:00 Visit https://vpn.example.invalid/login?token=secret".utf8)
            ).isEmpty
        )
        let hintRecords = parser.append(
            Data(" to login, and catch the callback url\n".utf8)
        )
        XCTAssertEqual(hintRecords.count, 1)
        XCTAssertNil(hintRecords[0].text)
        XCTAssertEqual(
            hintRecords[0].event,
            .ssoHint(URL(string: "https://vpn.example.invalid/login?token=secret"))
        )

        XCTAssertTrue(parser.append(Data("Please enter the call".utf8)).isEmpty)
        let promptRecords = parser.append(Data("back url:".utf8))
        XCTAssertEqual(promptRecords.map(\.event), [.ssoCallback])
        XCTAssertNil(promptRecords[0].text)
        XCTAssertTrue(parser.append(Data("\n".utf8)).isEmpty)

        var insecure = CoreOutputParser()
        let insecureRecords = insecure.append(
            Data("Visit http://vpn.example.invalid/login to login, and catch the callback url\n".utf8)
        )
        XCTAssertEqual(insecureRecords.map(\.event), [.ssoHint(nil)])
        XCTAssertNil(insecureRecords[0].text)

        var unterminated = CoreOutputParser()
        let unterminatedRecords = unterminated.append(
            Data("Visit https://vpn.example.invalid/login?token=secret to login, and catch the callback url".utf8)
        )
        XCTAssertEqual(
            unterminatedRecords.map(\.event),
            [.ssoHint(URL(string: "https://vpn.example.invalid/login?token=secret"))]
        )
        XCTAssertNil(unterminatedRecords[0].text)
    }
}
