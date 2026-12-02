import Darwin
import Foundation
import ServiceManagement
import XCTest
@testable import EZ4Connect

final class CoreUtilitiesTests: XCTestCase {
    @MainActor
    func testAuthenticationMethodsUsesExactAuthInfoArgumentsAndParsesJSON() async throws {
        let fixture = try FakeCore("""
        printf '%s\\n' "$@" > "$0.args"
        printf '%s' '[{"authName":"密码","authType":"psw","loginDomain":"Radius","loginUrl":""},{"authName":"CAS","authType":"cas","loginDomain":"","loginUrl":"https://idp.example.invalid/login"},{"authName":123,"authType":"radius","loginDomain":null}]'
        """)
        defer { fixture.remove() }
        var profile = aTrustProfile()
        profile.server = " vpn.example.invalid "
        profile.serverPort = 10443
        let utilities = CoreUtilities(coreURL: fixture.url, timeout: .seconds(5))

        let methods = try await utilities.authenticationMethods(for: profile)

        XCTAssertEqual(methods.map(\.authType), ["psw", "cas", "radius"])
        XCTAssertEqual(methods.first?.authName, "密码")
        XCTAssertEqual(methods.first?.loginUrl, "")
        XCTAssertEqual(methods[1].loginUrl, "https://idp.example.invalid/login")
        XCTAssertEqual(methods.last?.authName, "", "缺失的非字符串字段按空值处理")
        XCTAssertEqual(methods.last?.loginDomain, "")
        XCTAssertEqual(methods.last?.loginUrl, "")
        XCTAssertEqual(Set(methods.map(\.id)).count, methods.count)
        let encoded = try JSONEncoder().encode(methods)
        XCTAssertEqual(
            try JSONDecoder().decode([AvailableAuthenticationMethod].self, from: encoded),
            methods
        )
        XCTAssertEqual(try recordedArguments(fixture), [
            "-protocol", "atrust", "-server", "vpn.example.invalid",
            "-port", "10443", "-auth-info",
        ])
    }

    @MainActor
    func testAuthenticationMethodsOmitsPortZeroAndUsesCoreDefault() async throws {
        let fixture = try FakeCore("""
        printf '%s\\n' "$@" > "$0.args"
        printf '%s' '[]'
        """)
        defer { fixture.remove() }
        var profile = aTrustProfile()
        profile.serverPort = 0
        let utilities = CoreUtilities(coreURL: fixture.url, timeout: .seconds(5))

        let methods = try await utilities.authenticationMethods(for: profile)

        XCTAssertTrue(methods.isEmpty)
        XCTAssertEqual(try recordedArguments(fixture), [
            "-protocol", "atrust", "-server", "vpn.example.invalid", "-auth-info",
        ])
    }

    @MainActor
    func testAuthenticationMethodsAcceptsJSONOnStandardError() async throws {
        let fixture = try FakeCore("""
        printf '%s' '[{"authName":"RADIUS","authType":"radius","loginDomain":"Radius"}]' >&2
        """)
        defer { fixture.remove() }
        let utilities = CoreUtilities(coreURL: fixture.url, timeout: .seconds(5))

        let methods = try await utilities.authenticationMethods(for: aTrustProfile())

        XCTAssertEqual(methods, [
            AvailableAuthenticationMethod(
                authName: "RADIUS", authType: "radius",
                loginDomain: "Radius", loginUrl: ""
            ),
        ])
    }

    @MainActor
    func testAuthenticationMethodsRejectsInvalidOutputWithoutLeakingIt() async throws {
        let invalid = try FakeCore("printf 'not-json'")
        defer { invalid.remove() }
        let invalidUtilities = CoreUtilities(coreURL: invalid.url, timeout: .seconds(5))
        await expectError(.invalidAuthenticationMethods) {
            _ = try await invalidUtilities.authenticationMethods(for: self.aTrustProfile())
        }

        let failed = try FakeCore("""
        printf 'core-output-should-not-leak'
        exit 3
        """)
        defer { failed.remove() }
        let failedUtilities = CoreUtilities(coreURL: failed.url, timeout: .seconds(5))
        await expectError(.exitFailure(3)) {
            _ = try await failedUtilities.authenticationMethods(for: self.aTrustProfile())
        }
        do {
            _ = try await failedUtilities.authenticationMethods(for: self.aTrustProfile())
            XCTFail("核心非零退出应当失败")
        } catch {
            XCTAssertFalse(error.localizedDescription.contains("core-output-should-not-leak"))
            XCTAssertFalse(error.localizedDescription.contains("vpn.example.invalid"))
        }
    }

    @MainActor
    func testCoreUtilitiesValidateProfilesBeforeLaunching() async throws {
        let utilities = CoreUtilities(
            coreURL: URL(fileURLWithPath: "/nonexistent/zju-connect"),
            timeout: .seconds(1)
        )
        var profile = ConnectionProfile()
        profile.vpnProtocol = .easyConnect
        profile.server = "vpn.example.invalid"
        await expectError(.unsupportedProtocol) {
            _ = try await utilities.authenticationMethods(for: profile)
        }

        profile.vpnProtocol = .aTrust
        profile.server = "   "
        await expectError(.missingServer) {
            _ = try await utilities.authenticationMethods(for: profile)
        }

        profile.server = "vpn.example.invalid"
        profile.serverPort = 65536
        await expectError(.invalidPort) {
            _ = try await utilities.authenticationMethods(for: profile)
        }

        profile.serverPort = 443
        profile.clientDataFile = ""
        await expectError(.missingClientData) {
            try await utilities.changeDeviceTrust(true, profile: profile)
        }

        profile.clientDataFile = "/tmp/client-data.json"
        await expectError(.missingCore) {
            _ = try await utilities.authenticationMethods(for: profile)
        }
    }

    @MainActor
    func testVersionUsesDashVersionAndMatchesQtOutputRules() async throws {
        let fixture = try FakeCore("""
        printf '%s\\n' "$@" > "$0.args"
        printf 'ZJU Connect v1.3.1\\n'
        """)
        defer { fixture.remove() }
        let utilities = CoreUtilities(coreURL: fixture.url, timeout: .seconds(5))

        let version = try await utilities.version()
        XCTAssertEqual(version, "1.3.1")
        XCTAssertEqual(try recordedArguments(fixture), ["-version"])
    }

    @MainActor
    func testVersionRejectsStandardErrorAndNonZeroExit() async throws {
        let noisy = try FakeCore("""
        printf 'ZJU Connect v1.3.1\\n'
        printf 'operator visible warning\\n' >&2
        """)
        defer { noisy.remove() }
        let noisyUtilities = CoreUtilities(coreURL: noisy.url, timeout: .seconds(5))
        await expectError(.invalidVersion) {
            _ = try await noisyUtilities.version()
        }
        do {
            _ = try await noisyUtilities.version()
            XCTFail("stderr 非空应当失败")
        } catch {
            XCTAssertFalse(error.localizedDescription.contains("operator visible warning"))
        }

        let failed = try FakeCore("""
        printf 'ZJU Connect v1.3.1\\n'
        exit 2
        """)
        defer { failed.remove() }
        let failedUtilities = CoreUtilities(coreURL: failed.url, timeout: .seconds(5))
        await expectError(.exitFailure(2)) {
            _ = try await failedUtilities.version()
        }
    }

    @MainActor
    func testDeviceTrustAndUntrustUseExactArgumentsAndExpectedMarkers() async throws {
        for trusted in [true, false] {
            let marker = trusted ? "Device trusted successfully" : "Device untrusted successfully"
            let fixture = try FakeCore("""
            printf '%s\\n' "$@" > "$0.args"
            printf '%s\\n' '\(marker)' >&2
            """)
            defer { fixture.remove() }
            let clientDataFile = fixture.directory.appendingPathComponent("client-data.json")
            try Data("{}".utf8).write(to: clientDataFile)
            var profile = aTrustProfile()
            profile.server = " vpn.example.invalid "
            profile.serverPort = 10443
            profile.clientDataFile = clientDataFile.path
            let utilities = CoreUtilities(coreURL: fixture.url, timeout: .seconds(5))

            try await utilities.changeDeviceTrust(trusted, profile: profile)

            XCTAssertEqual(try recordedArguments(fixture), [
                "-protocol", "atrust", "-server", "vpn.example.invalid",
                "-port", "10443", "-client-data-file", clientDataFile.path,
                trusted ? "-trust-device" : "-untrust-device",
            ])
        }
    }

    @MainActor
    func testDeviceTrustRequiresSuccessfulCoreExit() async throws {
        let fixture = try FakeCore("printf 'Device trusted successfully' >&2; exit 3")
        defer { fixture.remove() }
        var profile = aTrustProfile()
        profile.clientDataFile = fixture.directory.appendingPathComponent("client-data.json").path
        let utilities = CoreUtilities(coreURL: fixture.url, timeout: .seconds(5))
        await expectError(.exitFailure(3)) {
            try await utilities.changeDeviceTrust(true, profile: profile)
        }
    }

    @MainActor
    func testDeviceTrustFailureHidesCoreOutput() async throws {
        let fixture = try FakeCore("printf 'denied for vpn.example.invalid' >&2")
        defer { fixture.remove() }
        var profile = aTrustProfile()
        profile.clientDataFile = fixture.directory.appendingPathComponent("client-data.json").path
        let utilities = CoreUtilities(coreURL: fixture.url, timeout: .seconds(5))

        await expectError(.deviceTrustFailed(true)) {
            try await utilities.changeDeviceTrust(true, profile: profile)
        }
        do {
            try await utilities.changeDeviceTrust(true, profile: profile)
            XCTFail("缺少成功标记应当失败")
        } catch {
            XCTAssertFalse(error.localizedDescription.contains("vpn.example.invalid"))
            XCTAssertFalse(error.localizedDescription.contains("denied"))
        }
    }

    @MainActor
    func testOperationTimesOutAndWaitsForCoreExit() async throws {
        let fixture = try gracefulExitFixture()
        defer { fixture.remove() }
        let utilities = CoreUtilities(coreURL: fixture.url, timeout: .milliseconds(150))
        let start = Date()

        await expectError(.timedOut) {
            _ = try await utilities.authenticationMethods(for: self.aTrustProfile())
        }

        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
        try assertCoreProcessEnded(fixture)
    }

    @MainActor
    func testCancellationStopsAndWaitsForCoreExit() async throws {
        let fixture = try gracefulExitFixture()
        defer { fixture.remove() }
        let utilities = CoreUtilities(coreURL: fixture.url, timeout: .seconds(10))
        let task = Task { try await utilities.version() }
        let started = fixture.url.appendingPathExtension("started")
        try await eventually { FileManager.default.fileExists(atPath: started.path) }
        let start = Date()

        task.cancel()

        do {
            _ = try await task.value
            XCTFail("取消后不应返回版本")
        } catch {
            XCTAssertEqual(error as? CoreUtilities.OperationError, .cancelled)
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
        try assertCoreProcessEnded(fixture)
    }

    @MainActor
    func testCancelAfterCompletionIsIgnored() async throws {
        let fixture = try FakeCore("printf 'ZJU Connect v1.3.1\\n'")
        defer { fixture.remove() }
        let utilities = CoreUtilities(coreURL: fixture.url, timeout: .seconds(5))
        let task = Task { try await utilities.version() }

        let version = try await task.value
        task.cancel()
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertEqual(version, "1.3.1")
    }

    @MainActor
    func testOutputOverflowStopsAndWaitsForCoreExit() async throws {
        let chunk = String(repeating: "x", count: 100)
        let fixture = try FakeCore("""
        printf '%s' "$$" > "$0.pid"
        trap '/bin/sleep 0.3; printf ended > "$0.ended"; exit 0' TERM
        while :; do
            printf '%s' '\(chunk)'
        done
        """)
        defer { fixture.remove() }
        let utilities = CoreUtilities(coreURL: fixture.url, timeout: .seconds(5))
        let start = Date()

        await expectError(.outputTooLarge) {
            _ = try await utilities.authenticationMethods(for: self.aTrustProfile())
        }

        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
        try assertCoreProcessEnded(fixture)
    }

    /// 收到 TERM 后延迟写结束标记再退出。旧实现在超时/取消时就恢复调用方，
    /// 因此标记文件不会存在；这里要求 await 返回时进程已经写完标记并退出。
    private func gracefulExitFixture() throws -> FakeCore {
        try FakeCore("""
        printf '%s' "$$" > "$0.pid"
        trap '/bin/sleep 0.3; printf ended > "$0.ended"; exit 0' TERM
        : > "$0.started"
        while :; do
            /bin/sleep 0.05
        done
        """)
    }

    @MainActor
    private func assertCoreProcessEnded(
        _ fixture: FakeCore,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let ended = fixture.url.appendingPathExtension("ended")
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: ended.path),
            "await 返回前核心必须已经处理 TERM 并退出",
            file: file,
            line: line
        )
        let pidText = try String(
            contentsOf: fixture.url.appendingPathExtension("pid"),
            encoding: .utf8
        )
        let pid = try XCTUnwrap(Int32(pidText.trimmingCharacters(in: .whitespacesAndNewlines)))
        XCTAssertEqual(kill(pid, 0), -1, "核心进程仍存活", file: file, line: line)
        XCTAssertEqual(errno, ESRCH, "核心进程应已被回收", file: file, line: line)
    }

    @MainActor
    private func expectError(
        _ expected: CoreUtilities.OperationError,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ operation: () async throws -> Void
    ) async {
        do {
            try await operation()
            XCTFail("应当返回 \(expected)", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? CoreUtilities.OperationError, expected, file: file, line: line)
        }
    }

    private func aTrustProfile() -> ConnectionProfile {
        var profile = ConnectionProfile()
        profile.vpnProtocol = .aTrust
        profile.server = "vpn.example.invalid"
        profile.serverPort = 443
        return profile
    }

    private func recordedArguments(_ fixture: FakeCore) throws -> [String] {
        let text = try String(
            contentsOf: fixture.url.appendingPathExtension("args"),
            encoding: .utf8
        )
        var lines = text.components(separatedBy: "\n")
        if lines.last == "" { lines.removeLast() }
        return lines
    }
}

final class AppLoggerTests: XCTestCase {
    func testAppendKeepsExistingLogPrivateAndNormalizesNewlines() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        AppLogger(directory: directory).append("first")
        let logger = AppLogger(directory: directory)

        logger.append("second")
        logger.append("third\n")

        XCTAssertEqual(
            try String(contentsOf: logger.logURL, encoding: .utf8),
            "first\nsecond\nthird\n"
        )
        let attributes = try FileManager.default.attributesOfItem(atPath: logger.logURL.path)
        let permissions = try XCTUnwrap(attributes[.posixPermissions] as? NSNumber).intValue
        XCTAssertEqual(permissions & 0o777, 0o600)
    }

    func testRotationStaysWithinTotalBudgetAndKeepsWholeLines() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let logger = AppLogger(
            directory: directory,
            maximumTotalBytes: 120,
            fileCount: 3
        )

        for index in 0..<50 {
            logger.append("line-\(index)")
        }

        let files = try FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        )
        XCTAssertEqual(files.count, 3)
        var total = 0
        for file in files {
            let values = try file.resourceValues(forKeys: [.fileSizeKey])
            let size = try XCTUnwrap(values.fileSize)
            XCTAssertLessThanOrEqual(size, 40)
            total += size
            let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
            let permissions = try XCTUnwrap(attributes[.posixPermissions] as? NSNumber).intValue
            XCTAssertEqual(permissions & 0o777, 0o600)

            let text = try String(contentsOf: file, encoding: .utf8)
            for line in text.split(separator: "\n") {
                XCTAssertTrue(line.hasPrefix("line-"), "轮转不能截断整行日志")
            }
        }
        XCTAssertLessThanOrEqual(total, 120)
        XCTAssertTrue(FileManager.default.fileExists(atPath: logger.logURL.path))
    }

    func testSingleLongLineIsTruncatedToFileBudget() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let logger = AppLogger(
            directory: directory,
            maximumTotalBytes: 30,
            fileCount: 2
        )

        logger.append(String(repeating: "x", count: 100))

        XCTAssertEqual(
            try String(contentsOf: logger.logURL, encoding: .utf8),
            String(repeating: "x", count: 15)
        )
        let attributes = try FileManager.default.attributesOfItem(atPath: logger.logURL.path)
        let size = try XCTUnwrap(attributes[.size] as? NSNumber).intValue
        XCTAssertEqual(size, 15)
    }

    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("EZ4ConnectAppLogger-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        return directory
    }
}

final class LoginItemTests: XCTestCase {
    @MainActor
    func testEnableDisableRefreshAndOpenSettingsUseInjectedService() throws {
        let service = FakeLoginItemService(status: .notRegistered)
        let item = LoginItem(service: service)
        XCTAssertEqual(item.status, .notRegistered)

        try item.setEnabled(true)
        XCTAssertEqual(service.registerCount, 1)
        XCTAssertEqual(item.status, .requiresApproval)

        try item.setEnabled(true)
        XCTAssertEqual(service.registerCount, 1, "已注册或待批准时不应重复注册")

        item.openSettings()
        XCTAssertEqual(service.openSettingsCount, 1)

        try item.setEnabled(false)
        XCTAssertEqual(service.unregisterCount, 1)
        XCTAssertEqual(item.status, .notRegistered)

        try item.setEnabled(false)
        XCTAssertEqual(service.unregisterCount, 1, "未注册时不应重复取消")

        service.status = .enabled
        item.refresh()
        XCTAssertEqual(item.status, .enabled)
    }

    @MainActor
    func testServiceFailureIsLocalized() {
        let service = FakeLoginItemService(status: .notRegistered)
        service.registerError = URLError(.notConnectedToInternet)
        let item = LoginItem(service: service)

        XCTAssertThrowsError(try item.setEnabled(true)) { error in
            XCTAssertEqual(error as? LoginItemError, .enableFailed)
            XCTAssertTrue(error.localizedDescription.contains("登录项"))
        }
        XCTAssertEqual(service.registerCount, 0)
    }
}

@MainActor
private final class FakeLoginItemService: LoginItemService {
    var status: SMAppService.Status
    var registerCount = 0
    var unregisterCount = 0
    var openSettingsCount = 0
    var registerError: Error?
    var unregisterError: Error?

    init(status: SMAppService.Status) {
        self.status = status
    }

    func register() throws {
        if let registerError { throw registerError }
        registerCount += 1
        status = .requiresApproval
    }

    func unregister() throws {
        if let unregisterError { throw unregisterError }
        unregisterCount += 1
        status = .notRegistered
    }

    func openSettings() {
        openSettingsCount += 1
    }
}

final class UpdateCheckerTests: XCTestCase {
    func testSelectsCompatibleReleaseAcrossPagesUsingPublicAPI() async throws {
        defer { StubURLProtocol.handler = nil }
        let firstPage = try JSONSerialization.data(withJSONObject: [
            release("v0.1.0-preview.2"),
            release("v0.1.1", draft: true),
            release("v0.1.2", architectures: [.x86_64]),
            release("v0.1.3", host: "example.invalid"),
            release("v0.1.4", state: "new"),
            release("v0.1.0-preview.03")
        ])
        let nextPage = try JSONSerialization.data(withJSONObject: [release("v0.1.0-preview.10")])
        let repository = UpdateChecker.applicationRepository
        StubURLProtocol.handler = { request in
            XCTAssertEqual(request.url?.host, "api.github.com")
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            switch request.url?.path {
            case "/repos/\(repository)/releases":
                let query = request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems }
                if query?.contains(URLQueryItem(name: "page", value: "2")) == true {
                    return (200, nextPage, [:])
                }
                return (200, firstPage, ["Link": #"<https://example.invalid/>; rel="next""#])
            default:
                XCTFail("只应请求应用发行 API：\(request.url?.path ?? "")")
                return (500, Data(), [:])
            }
        }
        let checker = makeChecker(architecture: .arm64)
        let newer = await checker.check(installedAppVersion: "0.1.0-preview.1")
        let expectedURL = try XCTUnwrap(URL(string: "https://github.com/\(repository)/releases/download/v0.1.0-preview.10/Lianzhou-0.1.0-preview.10-macos-arm64.dmg"))
        XCTAssertEqual(newer, .available(.init(
            version: "0.1.0-preview.10", downloadURL: expectedURL, architecture: .arm64
        )))

        let same = await checker.check(installedAppVersion: "0.1.0-preview.10")
        XCTAssertEqual(same, .upToDate)
        let stable = await checker.check(installedAppVersion: "0.1.0")
        XCTAssertEqual(stable, .noCompatibleRelease)
    }

    func testStableReleaseReplacesPreviewOfSameVersion() async throws {
        defer { StubURLProtocol.handler = nil }
        let releases = try JSONSerialization.data(withJSONObject: [release("v0.1.0-preview.11"), release("v0.1.0")])
        StubURLProtocol.handler = { _ in (200, releases, [:]) }
        let versions = await makeChecker(architecture: .arm64).check(installedAppVersion: "0.1.0-preview.10")
        guard case .available(let update) = versions else { return XCTFail("应找到 0.1.0 正式版") }
        XCTAssertEqual(update.version, "0.1.0")
    }

    func testCheckDistinguishesAccessDenialRateLimitAndFailure() async {
        defer { StubURLProtocol.handler = nil }
        let checker = makeChecker(architecture: .arm64)
        let errors: [(Int, [String: String], UpdateChecker.ApplicationUpdate)] = [
            (401, [:], .accessDenied),
            (404, [:], .accessDenied),
            (403, ["X-RateLimit-Remaining": "0"], .rateLimited),
            (429, [:], .rateLimited),
            (500, [:], .unavailable),
            (200, [:], .unavailable)
        ]
        for (status, headers, expected) in errors {
            StubURLProtocol.handler = { _ in (status, Data("<html>".utf8), headers) }
            let versions = await checker.check(installedAppVersion: "0.1.0-preview.1")
            XCTAssertEqual(versions, expected)
        }
        StubURLProtocol.handler = { _ in throw URLError(.notConnectedToInternet) }
        let offline = await checker.check(installedAppVersion: "0.1.0-preview.1")
        XCTAssertEqual(offline, .unavailable)
        let invalid = await checker.check(installedAppVersion: "$(LIANZHOU_RELEASE_VERSION)")
        XCTAssertEqual(invalid, .invalidInstalledVersion)
    }

    func testAvailableUpdateCarriesUploadedAppcastOfSelectedRelease() async throws {
        defer { StubURLProtocol.handler = nil }
        let repository = UpdateChecker.applicationRepository
        let releases = try JSONSerialization.data(withJSONObject: [
            release("v0.1.1", extraAssets: [appcastAsset(tag: "v0.1.1")])
        ])
        StubURLProtocol.handler = { _ in (200, releases, [:]) }

        let versions = await makeChecker(architecture: .arm64).check(installedAppVersion: "0.1.0")
        guard case .available(let update) = versions else { return XCTFail("应找到 0.1.1") }
        XCTAssertEqual(update.version, "0.1.1")
        XCTAssertEqual(
            update.appcastURL,
            URL(string: "https://github.com/\(repository)/releases/download/v0.1.1/appcast.xml")
        )
        XCTAssertEqual(
            update.downloadURL,
            URL(string: "https://github.com/\(repository)/releases/download/v0.1.1/Lianzhou-0.1.1-macos-arm64.dmg")
        )
    }

    func testAvailableUpdateWithoutAppcastFallsBackToDMG() async throws {
        defer { StubURLProtocol.handler = nil }
        let releases = try JSONSerialization.data(withJSONObject: [release("v0.1.1")])
        StubURLProtocol.handler = { _ in (200, releases, [:]) }

        let versions = await makeChecker(architecture: .arm64).check(installedAppVersion: "0.1.0")
        guard case .available(let update) = versions else { return XCTFail("应找到 0.1.1") }
        XCTAssertNil(update.appcastURL)
        XCTAssertEqual(update.architecture, .arm64)
        XCTAssertFalse(update.downloadURL.absoluteString.isEmpty)
    }

    func testAvailableUpdateIgnoresInvalidAppcastAssets() async throws {
        defer { StubURLProtocol.handler = nil }
        let repository = UpdateChecker.applicationRepository
        let invalidAssets: [[String: Any]] = [
            appcastAsset(tag: "v0.1.1", architecture: .x86_64),
            appcastAsset(tag: "v0.1.1", host: "example.invalid"),
            appcastAsset(tag: "v0.1.1", state: "new"),
            appcastAsset(tag: "v0.1.0"),
            ["name": "appcast.xml", "state": "uploaded",
             "browser_download_url": "http://github.com/\(repository)/releases/download/v0.1.1/appcast.xml"],
            ["name": "appcast.xml", "state": "uploaded",
             "browser_download_url": "https://github.com/\(repository)/releases/download/v0.1.1/appcast.xml?download=1"],
            ["name": "appcast.sig", "state": "uploaded",
             "browser_download_url": "https://github.com/\(repository)/releases/download/v0.1.1/appcast.sig"]
        ]
        let releases = try JSONSerialization.data(withJSONObject: [
            release("v0.1.1", extraAssets: invalidAssets)
        ])
        StubURLProtocol.handler = { _ in (200, releases, [:]) }

        let versions = await makeChecker(architecture: .arm64).check(installedAppVersion: "0.1.0")
        guard case .available(let update) = versions else { return XCTFail("应找到 0.1.1") }
        XCTAssertNil(update.appcastURL, "非法、非当前架构或非当前发行版的 appcast 必须回退到 DMG")
        XCTAssertEqual(
            update.downloadURL,
            URL(string: "https://github.com/\(repository)/releases/download/v0.1.1/Lianzhou-0.1.1-macos-arm64.dmg")
        )
    }

    func testAvailableUpdateDoesNotBorrowAppcastFromAnotherRelease() async throws {
        defer { StubURLProtocol.handler = nil }
        let repository = UpdateChecker.applicationRepository
        let releases = try JSONSerialization.data(withJSONObject: [
            release("v0.1.1", extraAssets: [appcastAsset(tag: "v0.1.1")]),
            release("v0.1.2")
        ])
        StubURLProtocol.handler = { _ in (200, releases, [:]) }

        let versions = await makeChecker(architecture: .arm64).check(installedAppVersion: "0.1.0")
        guard case .available(let update) = versions else { return XCTFail("应找到 0.1.2") }
        XCTAssertEqual(update.version, "0.1.2")
        XCTAssertNil(update.appcastURL, "不能借用其他发行版的 appcast")
        XCTAssertEqual(
            update.downloadURL,
            URL(string: "https://github.com/\(repository)/releases/download/v0.1.2/Lianzhou-0.1.2-macos-arm64.dmg")
        )
    }

    func testAppcastURLValidationRequiresExactGitHubReleaseAsset() throws {
        let repository = UpdateChecker.applicationRepository
        let allowed = URL(string: "https://github.com/\(repository)/releases/download/v0.1.1/appcast.xml")
        XCTAssertEqual(UpdateChecker.isAllowedAppcastURL(try XCTUnwrap(allowed)), true)
        let allowedX86 = URL(string: "https://github.com/\(repository)/releases/download/v0.1.1/appcast-x86_64.xml")
        XCTAssertEqual(UpdateChecker.isAllowedAppcastURL(try XCTUnwrap(allowedX86)), true)
        let rejected = [
            "http://github.com/\(repository)/releases/download/v0.1.1/appcast.xml",
            "https://example.invalid/\(repository)/releases/download/v0.1.1/appcast.xml",
            "https://github.com/\(repository)/releases/download/v0.1.1/appcast.sig",
            "https://github.com/\(repository)/releases/download/v0.1.1/appcast-arm64.xml",
            "https://github.com/\(repository)/releases/download/v0.1.1/appcast-x86_64.xml?download=1",
            "https://github.com/\(repository)/releases/download/v0.1.1/appcast.xml?download=1",
            "https://github.com/\(repository)/releases/download/v0.1.1/appcast.xml#fragment",
            "https://github.com/another/repo/releases/download/v0.1.1/appcast.xml",
            "https://github.com/\(repository)/releases/download/v0.1.1/extra/appcast.xml",
            "https://user@github.com/\(repository)/releases/download/v0.1.1/appcast.xml",
            "https://github.com:443/\(repository)/releases/download/v0.1.1/appcast.xml",
            "https://github.com/\(repository)/releases/download//appcast-x86_64.xml"
        ]
        for raw in rejected {
            XCTAssertFalse(UpdateChecker.isAllowedAppcastURL(try XCTUnwrap(URL(string: raw))), raw)
        }
    }

    func testInjectedArchitectureSelectsMatchingDMGAndAppcast() async throws {
        defer { StubURLProtocol.handler = nil }
        let repository = UpdateChecker.applicationRepository
        let releases = try JSONSerialization.data(withJSONObject: [
            release("v0.1.1", architectures: [.arm64, .x86_64], extraAssets: [
                appcastAsset(tag: "v0.1.1", architecture: .arm64),
                appcastAsset(tag: "v0.1.1", architecture: .x86_64),
            ])
        ])
        StubURLProtocol.handler = { _ in (200, releases, [:]) }
        let base = "https://github.com/\(repository)/releases/download/v0.1.1/"

        for architecture in UpdateChecker.Architecture.allCases {
            let versions = await makeChecker(architecture: architecture)
                .check(installedAppVersion: "0.1.0")
            guard case .available(let update) = versions else {
                return XCTFail("\(architecture.rawValue) 应找到 0.1.1")
            }
            XCTAssertEqual(update.architecture, architecture)
            XCTAssertEqual(
                update.downloadURL,
                URL(string: base + UpdateChecker.dmgName(version: "0.1.1", architecture: architecture))
            )
            XCTAssertEqual(
                update.appcastURL,
                URL(string: base + UpdateChecker.appcastName(for: architecture))
            )
        }
        XCTAssertEqual(UpdateChecker.Architecture.allCases, [.arm64, .x86_64])
    }

    func testMissingArchitectureAppcastFallsBackToSameArchitectureDMG() async throws {
        defer { StubURLProtocol.handler = nil }
        let repository = UpdateChecker.applicationRepository
        let releases = try JSONSerialization.data(withJSONObject: [
            release("v0.1.1", architectures: [.arm64, .x86_64], extraAssets: [
                appcastAsset(tag: "v0.1.1", architecture: .arm64),
            ])
        ])
        StubURLProtocol.handler = { _ in (200, releases, [:]) }

        let versions = await makeChecker(architecture: .x86_64).check(installedAppVersion: "0.1.0")
        guard case .available(let update) = versions else { return XCTFail("x86_64 应找到 0.1.1") }
        XCTAssertEqual(update.architecture, .x86_64)
        XCTAssertNil(update.appcastURL, "不能借用 arm64 的 appcast")
        XCTAssertEqual(
            update.downloadURL,
            URL(string: "https://github.com/\(repository)/releases/download/v0.1.1/"
                + UpdateChecker.dmgName(version: "0.1.1", architecture: .x86_64))
        )
    }

    func testMissingArchitectureDMGAndUnexpectedNameAreNotOffered() async throws {
        defer { StubURLProtocol.handler = nil }
        let releases = try JSONSerialization.data(withJSONObject: [
            release("v0.1.1", architectures: [.arm64], extraAssets: [
                appcastAsset(tag: "v0.1.1", architecture: .x86_64),
                asset(name: "Lianzhou-v0.1.1-macos-x86_64.dmg", tag: "v0.1.1"),
            ])
        ])
        StubURLProtocol.handler = { _ in (200, releases, [:]) }

        let x86 = await makeChecker(architecture: .x86_64).check(installedAppVersion: "0.1.0")
        XCTAssertEqual(x86, .noCompatibleRelease, "只有 arm64 包或文件名不符时不能给 x86_64 选包")
        let arm64 = await makeChecker(architecture: .arm64).check(installedAppVersion: "0.1.0")
        guard case .available(let update) = arm64 else { return XCTFail("arm64 应找到 0.1.1") }
        XCTAssertEqual(update.architecture, .arm64)
        XCTAssertNil(update.appcastURL, "没有 arm64 的 appcast 时只允许手动下载")
    }

    func testCurrentArchitectureFollowsCompiledSlice() {
        #if arch(arm64)
        XCTAssertEqual(UpdateChecker.Architecture.current, .arm64)
        #elseif arch(x86_64)
        XCTAssertEqual(UpdateChecker.Architecture.current, .x86_64)
        #else
        XCTFail("未覆盖的编译架构")
        #endif
        let checker = UpdateChecker(session: URLSession(configuration: .ephemeral))
        XCTAssertEqual(checker.architecture, UpdateChecker.Architecture.current,
                       "默认更新架构必须跟随编译切片")
    }

    /// 手动检查只发布结果；新检查开始即清掉旧结果；只有自动检查发现新版本才弹提示。
    @MainActor
    func testAppStatePublishesUpdateResultAndOnlyAutomaticChecksNotify() async throws {
        defer { StubURLProtocol.handler = nil }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let app = AppState(directory: root, updateChecker: makeChecker(architecture: .current))
        let installed = app.appVersion
        XCTAssertFalse(installed.isEmpty, "测试宿主应带可识别的应用版本")

        let architecture = UpdateChecker.Architecture.current
        let upToDateResponse = try JSONSerialization.data(withJSONObject: [
            release("v\(installed)", architectures: [architecture])
        ])
        let newer = nextVersion(after: installed)
        let availableResponse = try JSONSerialization.data(withJSONObject: [
            release("v\(newer)", architectures: [architecture])
        ])
        let expectedURL = try XCTUnwrap(URL(string:
            "https://github.com/\(UpdateChecker.applicationRepository)/releases/download/"
                + "v\(newer)/\(UpdateChecker.dmgName(version: newer, architecture: architecture))"))
        let expected = UpdateChecker.AvailableUpdate(
            version: newer, downloadURL: expectedURL, architecture: architecture
        )

        // 自动检查已是最新版本：发布 .upToDate，不弹提示。
        StubURLProtocol.handler = { _ in (200, upToDateResponse, [:]) }
        app.checkUpdates(manually: false)
        try await eventually { !app.isCheckingUpdates }
        XCTAssertEqual(app.updateResult, .upToDate)
        XCTAssertNil(app.notice)

        // 手动检查发现新版本：开始即清旧结果，完成后发布真实 enum，但不弹提示。
        StubURLProtocol.handler = { _ in (200, availableResponse, [:]) }
        app.checkUpdates()
        XCTAssertNil(app.updateResult, "开始新检查时应立即清掉旧结果")
        try await eventually { !app.isCheckingUpdates }
        XCTAssertEqual(app.updateResult, .available(expected))
        XCTAssertNil(app.notice, "手动检查不应弹提示")

        // 检查失败：同样发布真实结果，并再次验证新检查会清掉上一次结果。
        StubURLProtocol.handler = { _ in throw URLError(.notConnectedToInternet) }
        app.checkUpdates()
        XCTAssertNil(app.updateResult)
        try await eventually { !app.isCheckingUpdates }
        XCTAssertEqual(app.updateResult, .unavailable)
        XCTAssertNil(app.notice)

        // 自动检查重新发现新版本才弹提示。
        StubURLProtocol.handler = { _ in (200, availableResponse, [:]) }
        app.checkUpdates(manually: false)
        XCTAssertNil(app.updateResult)
        try await eventually { !app.isCheckingUpdates }
        XCTAssertEqual(app.updateResult, .available(expected))
        XCTAssertEqual(app.notice?.title, "有新版本")
    }

    private func nextVersion(after installed: String) -> String {
        let core = installed.split(separator: "-").first.map(String.init) ?? installed
        var components = core.split(separator: ".").compactMap { UInt64($0) }
        guard components.count == 3 else { return "9.9.9" }
        components[2] += 1
        return components.map(String.init).joined(separator: ".")
    }

    private func asset(
        name: String, tag: String, host: String = "github.com", state: String = "uploaded"
    ) -> [String: Any] {
        [
            "name": name, "state": state,
            "browser_download_url":
                "https://\(host)/\(UpdateChecker.applicationRepository)/releases/download/\(tag)/\(name)"
        ]
    }

    private func appcastAsset(
        tag: String, architecture: UpdateChecker.Architecture = .arm64,
        host: String = "github.com", state: String = "uploaded"
    ) -> [String: Any] {
        asset(name: UpdateChecker.appcastName(for: architecture), tag: tag, host: host, state: state)
    }

    private func release(
        _ tag: String, draft: Bool = false,
        architectures: [UpdateChecker.Architecture] = [.arm64],
        host: String = "github.com", state: String = "uploaded",
        extraAssets: [[String: Any]] = []
    ) -> [String: Any] {
        // 默认 fixture 只含 arm64 包；测试通过 makeChecker 明确注入所测架构。
        let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
        var assets = architectures.map { architecture in
            asset(name: UpdateChecker.dmgName(version: version, architecture: architecture),
                  tag: tag, host: host, state: state)
        }
        assets.append(contentsOf: extraAssets)
        return [
            "tag_name": tag, "draft": draft, "prerelease": tag.contains("-"),
            "assets": assets
        ]
    }

    private func makeChecker(architecture: UpdateChecker.Architecture) -> UpdateChecker {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        configuration.timeoutIntervalForRequest = 2
        return UpdateChecker(session: URLSession(configuration: configuration),
                             architecture: architecture)
    }
}

final class AppUpdateInstallerTests: XCTestCase {
    func testInstallerOnlyAcceptsBase64EncodedEd25519Key() {
        XCTAssertTrue(AppUpdateInstaller.isEd25519PublicKey(Data(repeating: 7, count: 32).base64EncodedString()))
        XCTAssertFalse(AppUpdateInstaller.isEd25519PublicKey(nil))
        XCTAssertFalse(AppUpdateInstaller.isEd25519PublicKey(42))
        XCTAssertFalse(AppUpdateInstaller.isEd25519PublicKey(""))
        XCTAssertFalse(AppUpdateInstaller.isEd25519PublicKey("not base64!"))
        XCTAssertFalse(AppUpdateInstaller.isEd25519PublicKey(Data(repeating: 7, count: 31).base64EncodedString()))
        XCTAssertFalse(AppUpdateInstaller.isEd25519PublicKey(Data(repeating: 7, count: 33).base64EncodedString()))
        XCTAssertFalse(AppUpdateInstaller.isEd25519PublicKey(Data(repeating: 7, count: 32)), "公钥必须是字符串")
    }

    @MainActor
    func testInstallerRejectsMissingAndUntrustedAppcastBeforeStarting() throws {
        let installer = AppUpdateInstaller(architecture: .arm64)
        let downloadURL = try releaseURL("v0.1.1", "Lianzhou-0.1.1-macos-arm64.dmg")

        let missing = UpdateChecker.AvailableUpdate(
            version: "0.1.1", downloadURL: downloadURL, architecture: .arm64
        )
        XCTAssertThrowsError(try installer.install(missing)) { error in
            XCTAssertEqual(error as? AppUpdateInstaller.InstallError,
                           AppUpdateInstaller.InstallError.missingAppcast)
        }

        let untrustedURL = try XCTUnwrap(URL(string: "https://example.invalid/appcast.xml"))
        let untrusted = UpdateChecker.AvailableUpdate(
            version: "0.1.1", downloadURL: downloadURL, architecture: .arm64, appcastURL: untrustedURL
        )
        XCTAssertThrowsError(try installer.install(untrusted)) { error in
            XCTAssertEqual(error as? AppUpdateInstaller.InstallError, .untrustedAppcast)
        }

        let otherRelease = UpdateChecker.AvailableUpdate(
            version: "0.1.1", downloadURL: downloadURL, architecture: .arm64,
            appcastURL: try releaseURL("v0.1.2", "appcast.xml")
        )
        XCTAssertThrowsError(try installer.install(otherRelease)) { error in
            XCTAssertEqual(error as? AppUpdateInstaller.InstallError, .untrustedAppcast)
        }
    }

    @MainActor
    func testInstallerRequiresEmbeddedPublicKey() throws {
        for architecture in UpdateChecker.Architecture.allCases {
            let installer = AppUpdateInstaller(bundle: Bundle(for: Self.self), architecture: architecture)
            let version = "0.1.2"
            let update = UpdateChecker.AvailableUpdate(
                version: version,
                downloadURL: try releaseURL(
                    "v\(version)",
                    UpdateChecker.dmgName(version: version, architecture: architecture)
                ),
                architecture: architecture,
                appcastURL: try releaseURL("v\(version)", UpdateChecker.appcastName(for: architecture))
            )
            XCTAssertFalse(installer.hasPublicKey)
            XCTAssertThrowsError(try installer.install(update)) { error in
                XCTAssertEqual(error as? AppUpdateInstaller.InstallError, .invalidPublicKey)
            }
        }
    }

    @MainActor
    func testInstallerRechecksVersionReleaseArchitectureAndNames() throws {
        let installer = AppUpdateInstaller(architecture: .arm64)
        @MainActor
        func assertInstallError(
            _ update: UpdateChecker.AvailableUpdate,
            _ expected: AppUpdateInstaller.InstallError,
            file: StaticString = #filePath,
            line: UInt = #line
        ) {
            XCTAssertThrowsError(try installer.install(update), file: file, line: line) { error in
                XCTAssertEqual(error as? AppUpdateInstaller.InstallError, expected,
                               file: file, line: line)
            }
        }

        assertInstallError(
            UpdateChecker.AvailableUpdate(
                version: "0.1.1",
                downloadURL: try releaseURL("v0.1.1", "Lianzhou-0.1.1-macos-x86_64.dmg"),
                architecture: .x86_64,
                appcastURL: try releaseURL("v0.1.1", "appcast-x86_64.xml")
            ),
            .architectureMismatch
        )
        assertInstallError(
            UpdateChecker.AvailableUpdate(
                version: "preview",
                downloadURL: try releaseURL("v0.1.1", "Lianzhou-0.1.1-macos-arm64.dmg"),
                architecture: .arm64,
                appcastURL: try releaseURL("v0.1.1", "appcast.xml")
            ),
            .invalidVersion
        )
        assertInstallError(
            UpdateChecker.AvailableUpdate(
                version: "0.1.1",
                downloadURL: try releaseURL("v0.1.2", "Lianzhou-0.1.2-macos-arm64.dmg"),
                architecture: .arm64,
                appcastURL: try releaseURL("v0.1.2", "appcast.xml")
            ),
            .updateMismatch
        )
        assertInstallError(
            UpdateChecker.AvailableUpdate(
                version: "0.1.1",
                downloadURL: try releaseURL("v0.1.1", "Lianzhou-0.1.1-macos-x86_64.dmg"),
                architecture: .arm64,
                appcastURL: try releaseURL("v0.1.1", "appcast.xml")
            ),
            .updateMismatch
        )
        assertInstallError(
            UpdateChecker.AvailableUpdate(
                version: "0.1.1",
                downloadURL: try releaseURL("v0.1.1", "Lianzhou-0.1.1-macos-arm64.dmg"),
                architecture: .arm64,
                appcastURL: try releaseURL("v0.1.1", "appcast-x86_64.xml")
            ),
            .untrustedAppcast
        )
        assertInstallError(
            UpdateChecker.AvailableUpdate(
                version: "0.1.1",
                downloadURL: try releaseURL("v0.1.1", "Lianzhou-0.1.1-macos-arm64.dmg"),
                architecture: .arm64,
                appcastURL: try releaseURL("v0.1.2", "appcast.xml")
            ),
            .untrustedAppcast
        )
    }

    func testSparkleEnclosureMustMatchSelectedPackage() throws {
        let update = UpdateChecker.AvailableUpdate(
            version: "0.1.1",
            downloadURL: try releaseURL("v0.1.1", "Lianzhou-0.1.1-macos-arm64.dmg"),
            architecture: .arm64,
            appcastURL: try releaseURL("v0.1.1", "appcast.xml")
        )
        XCTAssertTrue(AppUpdateInstaller.isExpectedEnclosure(update.downloadURL, for: update))
        let otherArchitectureURL = try releaseURL("v0.1.1", "Lianzhou-0.1.1-macos-x86_64.dmg")
        XCTAssertFalse(AppUpdateInstaller.isExpectedEnclosure(otherArchitectureURL, for: update),
                       "不能安装另一架构的包")
        let otherReleaseURL = try releaseURL("v0.1.2", "Lianzhou-0.1.2-macos-arm64.dmg")
        XCTAssertFalse(AppUpdateInstaller.isExpectedEnclosure(otherReleaseURL, for: update),
                       "不能安装另一发行版的包")
        XCTAssertFalse(AppUpdateInstaller.isExpectedEnclosure(nil, for: update))
    }

    private func releaseURL(_ tag: String, _ name: String) throws -> URL {
        try XCTUnwrap(URL(string:
            "https://github.com/\(UpdateChecker.applicationRepository)/releases/download/\(tag)/\(name)"))
    }
}

private final class StubURLProtocol: URLProtocol {
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (Int, Data, [String: String]))?

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (status, data, headers) = try handler(request)
            guard let url = request.url,
                  let response = HTTPURLResponse(
                      url: url,
                      statusCode: status,
                      httpVersion: nil,
                      headerFields: headers
                  ) else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                return
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}
