import Foundation
import XCTest
@testable import EZ4Connect

final class CoreProcessTests: XCTestCase {
    @MainActor
    func testRealPipesFrameSplitOutputAndDrainAfterProcessExit() async throws {
        let fixture = try FakeCore(#"""
        printf '\344'
        /bin/dd bs=1 count=1 of=/dev/null 2>/dev/null
        printf '\275\240\345\245\275\r\n'
        printf 'Please enter the RADIUS ' >&2
        /bin/dd bs=1 count=1 of=/dev/null 2>/dev/null
        printf 'token:' >&2
        /bin/dd bs=1 count=5 of="$0.answer" 2>/dev/null
        ( /bin/sleep 0.2; printf 'stderr-tail' >&2 ) >/dev/null &
        printf 'stdout-tail'
        exit 7
        """#)
        defer { fixture.remove() }
        let runID = UUID()
        var parsers: [CoreProcessRunner.Stream: CoreOutputParser] = [:]
        var seenBytes: [CoreProcessRunner.Stream: Data] = [:]
        var lines: [CoreProcessRunner.Stream: [String]] = [:]
        var prompt: CoreOutputParser.Event?
        var eof: Set<CoreProcessRunner.Stream> = []
        var statuses: [Int32] = []
        let runner = CoreProcessRunner(runID: runID) { id, event in
            XCTAssertEqual(id, runID)
            switch event {
            case .bytes(let stream, let bytes):
                seenBytes[stream, default: Data()].append(bytes)
                for record in parsers[stream, default: CoreOutputParser()].append(bytes) {
                    if let text = record.text { lines[stream, default: []].append(text) }
                    if let event = record.event { prompt = event }
                }
            case .endOfOutput(let stream):
                XCTAssertTrue(eof.insert(stream).inserted)
                if let final = parsers[stream]?.finish(), let text = final.text {
                    lines[stream, default: []].append(text)
                }
            case .warning(let message):
                XCTFail(message)
            case .callbackWriteFailed:
                XCTFail("普通输入不应进入网页登录回跳写入")
            case .exited(let termination):
                XCTAssertEqual(eof, [.stdout, .stderr])
                XCTAssertEqual(lines[.stdout], ["你好", "stdout-tail"])
                XCTAssertEqual(lines[.stderr], ["stderr-tail"])
                XCTAssertEqual(termination.reason, .exit)
                statuses.append(termination.status)
            }
        }
        defer { runner.stop() }
        try runner.start(CoreLaunchSpec(profile: fixtureProfile(), coreURL: fixture.url))

        try await eventually { seenBytes[.stdout]?.count == 1 }
        XCTAssertNil(lines[.stdout], "A partial UTF-8 character must not be decoded.")
        XCTAssertTrue(runner.write(Data([65])))
        try await eventually { seenBytes[.stderr] == Data("Please enter the RADIUS ".utf8) }
        XCTAssertNil(prompt)
        XCTAssertTrue(runner.write(Data([66])))
        try await eventually { prompt == .authenticate(.radius) }
        let response = Data("$\u{4e8c}\n".utf8)
        XCTAssertTrue(runner.write(response))

        try await eventually { !statuses.isEmpty }
        XCTAssertEqual(statuses, [7])
        XCTAssertEqual(try Data(contentsOf: fixture.url.appendingPathExtension("answer")), response)
    }

    @MainActor
    func testClosedStdinIsReportedWithoutKillingTheApp() async throws {
        let fixture = try FakeCore(#"""
        exec 0<&-
        printf 'stdin-closed\n'
        exec /bin/sleep 10
        """#)
        defer { fixture.remove() }
        var output = Data()
        var exited = false
        let runner = CoreProcessRunner(runID: UUID()) { _, event in
            if case .bytes(.stdout, let bytes) = event { output.append(bytes) }
            if case .exited = event { exited = true }
        }
        defer { runner.stop() }
        try runner.start(CoreLaunchSpec(profile: fixtureProfile(), coreURL: fixture.url))
        try await eventually { output == Data("stdin-closed\n".utf8) }
        XCTAssertFalse(runner.write(Data("answer\n".utf8)))
        runner.stop()
        try await eventually { exited }
    }

    @MainActor
    func testLongSSOCallbackReachesStdinWithoutTruncation() async throws {
        let fixture = try FakeCore(#"""
        printf 'waiting\n'
        IFS= read -r callback
        printf '%s\n' "$callback" > "$0.answer"
        """#)
        defer { fixture.remove() }
        var isWaiting = false
        var termination: CoreProcessRunner.Termination?
        let runner = CoreProcessRunner(runID: UUID()) { _, event in
            if case .bytes(.stdout, _) = event { isWaiting = true }
            if case .exited(let result) = event { termination = result }
            if case .callbackWriteFailed = event { XCTFail("未能写完网页登录回跳") }
        }
        defer { runner.stop() }
        try runner.start(CoreLaunchSpec(profile: fixtureProfile(), coreURL: fixture.url))
        try await eventually { isWaiting }
        let line = "https://vpn.example.invalid/passport/v1/auth/httpsOauth2?code=test&state="
            + String(repeating: "x", count: 2048) + "\n"
        let bytes = Data(line.utf8)
        XCTAssertGreaterThan(bytes.count, CoreProcessRunner.maximumInputBytes)
        XCTAssertTrue(runner.writeSSOCallback(bytes))
        XCTAssertFalse(runner.writeSSOCallback(bytes))
        XCTAssertFalse(runner.write(Data("unexpected\n".utf8)))
        try await eventually { termination != nil }
        XCTAssertEqual(termination?.status, 0)
        XCTAssertEqual(termination?.reason, .exit)
        XCTAssertEqual(try Data(contentsOf: fixture.url.appendingPathExtension("answer")), bytes)
    }

    @MainActor
    func testStopForcesExitIfOwnedProcessIgnoresTerminate() async throws {
        let fixture = try FakeCore(#"""
        trap '' TERM
        printf 'ignoring-term\n'
        exec /bin/sleep 10
        """#)
        defer { fixture.remove() }
        var output = Data()
        var termination: CoreProcessRunner.Termination?
        let runner = CoreProcessRunner(runID: UUID()) { _, event in
            if case .bytes(.stdout, let bytes) = event { output.append(bytes) }
            if case .exited(let result) = event { termination = result }
        }
        defer { runner.stop() }
        try runner.start(CoreLaunchSpec(profile: fixtureProfile(), coreURL: fixture.url))
        try await eventually { output == Data("ignoring-term\n".utf8) }
        runner.stop()
        try await eventually { termination != nil }
        XCTAssertEqual(termination?.status, SIGKILL)
        XCTAssertEqual(termination?.reason, .uncaughtSignal)
    }
}

struct FakeCore {
    let directory: URL
    let url: URL

    init(_ script: String) throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        url = directory.appendingPathComponent("zju-connect")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        do {
            try ("#!/bin/sh\nset -eu\n" + script + "\n").write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    func remove() {
        try? FileManager.default.removeItem(at: directory)
    }
}

func fixtureProfile() -> ConnectionProfile {
    var profile = ConnectionProfile()
    profile.server = "vpn.example.invalid"
    return profile
}

@MainActor
func eventually(
    _ condition: () -> Bool,
    file: StaticString = #filePath,
    line: UInt = #line
) async throws {
    let deadline = ContinuousClock.now + .seconds(5)
    while !condition() && ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(10))
    }
    _ = try XCTUnwrap(condition() ? true : nil, "Timed out waiting for the fake core.", file: file, line: line)
}
