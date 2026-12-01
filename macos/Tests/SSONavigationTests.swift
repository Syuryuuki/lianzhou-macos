import WebKit
import XCTest
@testable import EZ4Connect

final class SSONavigationTests: XCTestCase {
    @MainActor
    func testOnlyMainFrameGETCanOfferConfirmation() async throws {
        let core = try FakeCore("printf 'Please enter the callback url:' >&2; IFS= read -r ignored || :")
        defer { core.remove() }
        let session = ConnectionSession(coreURL: core.url)
        defer { session.disconnect() }
        var profile = fixtureProfile()
        profile.vpnProtocol = .aTrust
        profile.authType = "cas"
        profile.server = "vpn.example.invalid"
        session.connect(profile)
        try await eventually { session.prompt?.sso != nil }
        let request = try XCTUnwrap(session.prompt?.sso)
        let callback = try XCTUnwrap(URL(string: "https://vpn.example.invalid/passport/v1/auth/cas?ticket=local-test"))

        func decide(_ type: WKNavigationType, mainFrame: Bool = true, method: String = "GET") -> SSONavigationDecision {
            SSONavigationPolicy.decision(for: callback, mainFrame: mainFrame, navigationType: type, method: method, request: request)
        }

        XCTAssertEqual(decide(.other), .confirm(callback))
        XCTAssertEqual(decide(.other, mainFrame: false), .cancel)
        XCTAssertEqual(decide(.other, method: "POST"), .cancel)
        for type in [WKNavigationType.linkActivated, .formSubmitted, .reload, .backForward] {
            XCTAssertEqual(decide(type), .cancel)
        }
        session.disconnect()
        try await eventually { !session.isActive }
    }

    @MainActor
    func testOrdinaryPageAndInvalidExchangeDoNotOfferConfirmation() async throws {
        let core = try FakeCore("printf 'Please enter the callback url:' >&2; IFS= read -r ignored || :")
        defer { core.remove() }
        let session = ConnectionSession(coreURL: core.url)
        defer { session.disconnect() }
        var profile = fixtureProfile()
        profile.vpnProtocol = .aTrust
        profile.authType = "httpsOauth2"
        profile.server = "vpn.example.invalid"
        profile.ssoLoginURL = "https://login.example.invalid/sign-in"
        session.connect(profile)
        try await eventually { session.prompt?.sso != nil }
        let request = try XCTUnwrap(session.prompt?.sso)

        func decide(_ address: String) throws -> SSONavigationDecision {
            let url = try XCTUnwrap(URL(string: address))
            return SSONavigationPolicy.decision(for: url, mainFrame: true, navigationType: .other, method: "GET", request: request)
        }

        XCTAssertEqual(try decide("https://login.example.invalid/sign-in"), .allow)
        XCTAssertEqual(try decide("https://vpn.example.invalid/some-page?code=local-test"), .allow)
        XCTAssertEqual(try decide("https://vpn.example.invalid/passport/v1/auth/httpsOauth2?code="), .cancel)
        XCTAssertEqual(try decide("http://vpn.example.invalid/passport/v1/auth/httpsOauth2?code=local-test"), .cancel)
        let wrongHost = "https://other.example.invalid/passport/v1/auth/httpsOauth2?code=local-test"
        if case .confirm = try decide(wrongHost) { XCTFail("其他主机不应产生待提交结果") }
        session.disconnect()
        try await eventually { !session.isActive }
    }
}
