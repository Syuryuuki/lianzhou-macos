import Foundation
import XCTest
@testable import EZ4Connect

final class NetworkReconnectTests: XCTestCase {
    func testStateMachinePortsLifecycleReconnectRulesAndExitBoundary() {
        var state = ConnectionSessionState()
        XCTAssertTrue(state.requestStart(ReconnectPolicy(enabled: true, delay: .milliseconds(2500))))
        XCTAssertEqual(state.state, .starting)
        XCTAssertTrue(state.isActive)

        state.connectionEstablished()
        XCTAssertEqual(state.state, .running)
        state.recordError(.authExpired)
        state.recordError(.other)
        XCTAssertEqual(state.error, .authExpired)

        XCTAssertEqual(state.processFinished(), .reconnect)
        XCTAssertEqual(state.state, .reconnecting)
        XCTAssertEqual(state.reconnectDelay, .milliseconds(2500))
        state.beginReconnect()
        XCTAssertEqual(state.state, .starting)
        XCTAssertNil(state.error)

        state.recordError(.invalidDetail)
        XCTAssertEqual(state.processFinished(), .complete)
        XCTAssertEqual(state.state, .failed)
        XCTAssertFalse(state.isActive)
        XCTAssertFalse(state.wantsConnection)

        var network = ConnectionSessionState()
        XCTAssertTrue(network.requestStart(ReconnectPolicy()))
        XCTAssertTrue(network.queueNetworkReconnect())
        XCTAssertFalse(network.stopForNetworkReconnect())
        network.connectionEstablished()
        XCTAssertTrue(network.queueNetworkReconnect())
        XCTAssertTrue(network.stopForNetworkReconnect())
        XCTAssertEqual(network.state, .stopping)
        XCTAssertTrue(network.wantsConnection)
        network.beginReconnect()
        XCTAssertEqual(network.processFinished(), .reconnect)
        XCTAssertEqual(network.state, .reconnecting)
        network.beginReconnect()
        XCTAssertEqual(network.state, .starting)
        XCTAssertTrue(network.wantsConnection)
        XCTAssertFalse(network.hasNetworkReconnect)

        var manual = ConnectionSessionState()
        XCTAssertTrue(manual.requestStart(ReconnectPolicy()))
        manual.connectionEstablished()
        XCTAssertTrue(manual.queueNetworkReconnect())
        XCTAssertTrue(manual.stopForNetworkReconnect())
        XCTAssertTrue(manual.requestStop())
        XCTAssertFalse(manual.wantsConnection)
        XCTAssertFalse(manual.hasNetworkReconnect)
        XCTAssertEqual(manual.processFinished(waitForNetworkChange: true), .complete)
        XCTAssertEqual(manual.state, .disconnected)
    }

    func testEstablishedConnectionEndsInterruptedAndManualStopCancelsQueuedReconnect() {
        var state = ConnectionSessionState()
        XCTAssertTrue(state.requestStart(ReconnectPolicy(enabled: true, delay: .zero)))
        state.connectionEstablished()
        state.recordError(.accessDenied)
        XCTAssertEqual(state.processFinished(), .complete)
        XCTAssertEqual(state.state, .interrupted)
        XCTAssertFalse(state.isActive)

        var queued = ConnectionSessionState()
        XCTAssertTrue(queued.requestStart(ReconnectPolicy()))
        queued.connectionEstablished()
        XCTAssertTrue(queued.queueNetworkReconnect())
        XCTAssertEqual(queued.processFinished(), .reconnect)
        XCTAssertEqual(queued.state, .reconnecting)
        XCTAssertFalse(queued.requestStop())
        XCTAssertEqual(queued.state, .disconnected)
        XCTAssertFalse(queued.wantsConnection)
        XCTAssertFalse(queued.hasNetworkReconnect)
    }

    func testSnapshotNormalizesAddressesAndSelectsUsablePhysicalPaths() {
        var service = wifiService()
        service.ipv4Addresses = ["192.0.2.8", "192.0.2.2", "192.0.2.2"]
        service.ipv6Addresses = ["2001:0db8:0:0::2", "fe80::1234%en0", "::1", "::"]
        service.ipv6Router = "fe80:0:0:0::1%en0"
        let before = PhysicalNetworkSnapshot.fromServices(
            [service], serviceOrder: ["wifi"], primaryIPv4Interface: "en0", primaryIPv6Interface: "en0"
        )
        service.ipv4Addresses = ["192.0.2.2", "192.0.2.8"]
        service.ipv6Addresses = ["2001:db8::2"]
        service.ipv6Router = "fe80::1%en0"
        let after = PhysicalNetworkSnapshot.fromServices(
            [service], serviceOrder: ["wifi"], primaryIPv4Interface: "en0", primaryIPv6Interface: "en0"
        )
        XCTAssertEqual(before, after)
        XCTAssertTrue(before.isAvailable)
        XCTAssertEqual(before.ipv6.addresses, ["2001:db8::2"])
        XCTAssertEqual(before.ipv6.router, "fe80::1")

        service.interfaceName = "utun8"
        XCTAssertFalse(PhysicalNetworkSnapshot.fromServices(
            [service], serviceOrder: [], primaryIPv4Interface: "utun8", primaryIPv6Interface: "utun8"
        ).isAvailable)

        service = wifiService()
        service.ipv4Addresses = ["0.0.0.0", "169.254.1.1", "127.0.0.1", "224.0.0.1"]
        XCTAssertFalse(PhysicalNetworkSnapshot.fromServices(
            [service], serviceOrder: [], primaryIPv4Interface: "en0", primaryIPv6Interface: ""
        ).isAvailable)

        service.ipv4Addresses = ["192.0.2.2"]
        service.ipv4Router = ""
        XCTAssertFalse(PhysicalNetworkSnapshot.fromServices(
            [service], serviceOrder: [], primaryIPv4Interface: "en0", primaryIPv6Interface: ""
        ).isAvailable)
    }

    @MainActor
    func testInitialSubscriptionRecordsBaselineAndSameSnapshotDoesNotReconnect() async throws {
        let core = try NetworkFakeCore(Self.readyAndWaitScript)
        defer { core.remove() }
        let monitor = ManualNetworkMonitor()
        let scheduler = ManualReconnectScheduler()
        let session = makeSession(core: core, monitor: monitor, scheduler: scheduler)
        defer { session.disconnect() }
        XCTAssertEqual(monitor.startCalls, 0)

        var profile = reconnectProfile()
        profile.networkReconnect = true
        session.connect(profile)
        try await waitUntil { session.state == .running && core.startCount == 1 }
        XCTAssertEqual(monitor.startCalls, 1)
        XCTAssertEqual(monitor.stopCalls, 0)
        XCTAssertEqual(scheduler.pendingCount, 0)

        monitor.notify()
        XCTAssertEqual(scheduler.pendingCount, 0)
        XCTAssertEqual(core.startCount, 1)

        session.disconnect()
        try await waitUntil { session.state == .disconnected }
        XCTAssertEqual(monitor.stopCalls, 1)
    }

    @MainActor
    func testAddressChangeWaitsForOldCoreExitAndSchedulesSingleRestart() async throws {
        let core = try NetworkFakeCore(Self.readyAndWaitScript)
        defer { core.remove() }
        let monitor = ManualNetworkMonitor()
        let scheduler = ManualReconnectScheduler()
        let session = makeSession(core: core, monitor: monitor, scheduler: scheduler)
        defer { session.disconnect() }

        var profile = reconnectProfile()
        profile.networkReconnect = true
        session.connect(profile)
        try await waitUntil { session.state == .running && core.startCount == 1 }

        monitor.services[0].ipv4Addresses = ["198.51.100.2"]
        monitor.notify()
        XCTAssertEqual(scheduler.pendingCount, 1)
        XCTAssertEqual(scheduler.lastDelay, .milliseconds(30))
        XCTAssertTrue(scheduler.fire())

        try await waitUntil { session.state == .reconnecting && scheduler.pendingCount == 1 }
        XCTAssertEqual(core.startCount, 1)
        XCTAssertEqual(core.orderedLines, ["start 1", "exit 1"])
        XCTAssertEqual(scheduler.lastDelay, .zero)
        XCTAssertNil(session.lastError)

        XCTAssertTrue(scheduler.fire())
        try await waitUntil { session.state == .running && core.startCount == 2 }
        XCTAssertEqual(core.orderedLines, ["start 1", "exit 1", "start 2"])
        XCTAssertEqual(monitor.startCalls, 1)
    }

    @MainActor
    func testVirtualAndUnusedInterfacesDoNotPostponePhysicalReconnect() async throws {
        let core = try NetworkFakeCore(Self.readyAndWaitScript)
        defer { core.remove() }
        let monitor = ManualNetworkMonitor()
        let scheduler = ManualReconnectScheduler()
        let session = makeSession(core: core, monitor: monitor, scheduler: scheduler)
        defer { session.disconnect() }

        var profile = reconnectProfile()
        profile.networkReconnect = true
        session.connect(profile)
        try await waitUntil { session.state == .running && core.startCount == 1 }

        monitor.services.append(ethernetService())
        monitor.primaryIPv4Interface = "utun8"
        monitor.services.append(virtualService())
        monitor.notify()
        XCTAssertEqual(scheduler.pendingCount, 0)

        monitor.services[0].ipv6Addresses = ["fe80::5678%en0"]
        monitor.notify()
        XCTAssertEqual(scheduler.pendingCount, 0)

        monitor.primaryIPv4Interface = "en1"
        monitor.notify()
        XCTAssertEqual(scheduler.pendingCount, 1)
        XCTAssertEqual(scheduler.lastDelay, .milliseconds(30))
    }

    @MainActor
    func testOutageWaitsAndSameAddressRecoveryReconnectsOnce() async throws {
        let core = try NetworkFakeCore(Self.readyAndWaitScript)
        defer { core.remove() }
        let monitor = ManualNetworkMonitor()
        let scheduler = ManualReconnectScheduler()
        let session = makeSession(core: core, monitor: monitor, scheduler: scheduler)
        defer { session.disconnect() }

        var profile = reconnectProfile()
        profile.networkReconnect = true
        session.connect(profile)
        try await waitUntil { session.state == .running && core.startCount == 1 }

        monitor.services[0].linkActive = false
        monitor.notify()
        XCTAssertEqual(scheduler.pendingCount, 0)
        XCTAssertEqual(session.state, .running)
        XCTAssertEqual(core.startCount, 1)

        monitor.notify()
        XCTAssertEqual(scheduler.pendingCount, 0)
        XCTAssertEqual(core.startCount, 1)

        monitor.services[0].linkActive = true
        monitor.notify()
        XCTAssertEqual(scheduler.pendingCount, 1)
        XCTAssertTrue(scheduler.fire())
        try await waitUntil { session.state == .reconnecting && scheduler.pendingCount == 1 }
        XCTAssertTrue(scheduler.fire())
        try await waitUntil { session.state == .running && core.startCount == 2 }
        XCTAssertEqual(core.startCount, 2)
    }

    @MainActor
    func testInteractivePromptDefersStableChangeAndSubmissionConnectsOnlyOnce() async throws {
        let core = try NetworkFakeCore(#"""
        count=0
        if [ -f "$0.starts" ]; then count=$(/bin/cat "$0.starts"); fi
        count=$((count + 1))
        printf '%s' "$count" > "$0.starts"
        printf 'start %s\n' "$count" >> "$0.order"
        trap 'printf "exit %s\n" "$count" >> "$0.order"; exit 0' TERM
        if [ "$count" -eq 1 ]; then
            printf 'VPN client started\n'
            printf 'Please enter your TOTP code:'
            /bin/dd bs=1 count=7 of="$0.answer" 2>/dev/null
        else
            printf 'VPN client started\n'
        fi
        while :; do /bin/sleep 0.05; done
        """#)
        defer { core.remove() }
        let monitor = ManualNetworkMonitor()
        let scheduler = ManualReconnectScheduler()
        let session = makeSession(core: core, monitor: monitor, scheduler: scheduler)
        defer { session.disconnect() }

        var profile = reconnectProfile()
        profile.networkReconnect = true
        session.connect(profile)
        try await waitUntil { session.state == .running && session.prompt != nil }
        let prompt = try XCTUnwrap(session.prompt)

        monitor.services[0].ipv4Addresses = ["198.51.100.4"]
        monitor.notify()
        XCTAssertEqual(scheduler.pendingCount, 1)
        XCTAssertTrue(scheduler.fire())
        XCTAssertEqual(session.state, .running)
        XCTAssertEqual(session.prompt?.id, prompt.id)
        XCTAssertEqual(scheduler.pendingCount, 0)
        XCTAssertEqual(core.startCount, 1)
        XCTAssertEqual(core.orderedLines, ["start 1"])

        session.submit("123456", for: prompt.id)
        try await waitUntil { scheduler.pendingCount == 1 }
        XCTAssertEqual(scheduler.lastDelay, .zero)
        let answerFile = core.url.appendingPathExtension("answer")
        try await eventually { (try? Data(contentsOf: answerFile)) == Data("123456\n".utf8) }
        XCTAssertEqual(try Data(contentsOf: answerFile), Data("123456\n".utf8))

        XCTAssertTrue(scheduler.fire())
        try await waitUntil { session.state == .reconnecting && scheduler.pendingCount == 1 }
        XCTAssertTrue(scheduler.fire())
        try await waitUntil { session.state == .running && core.startCount == 2 }
        XCTAssertEqual(session.state, .running)
    }

    @MainActor
    func testDisconnectBeforeQueuedRestartCancelsTimerAndMonitor() async throws {
        let core = try NetworkFakeCore(Self.readyAndWaitScript)
        defer { core.remove() }
        let monitor = ManualNetworkMonitor()
        let scheduler = ManualReconnectScheduler()
        let session = makeSession(core: core, monitor: monitor, scheduler: scheduler)
        defer { session.disconnect() }

        var profile = reconnectProfile()
        profile.networkReconnect = true
        session.connect(profile)
        try await waitUntil { session.state == .running && core.startCount == 1 }

        monitor.services[0].ipv4Addresses = ["198.51.100.5"]
        monitor.notify()
        XCTAssertTrue(scheduler.fire())
        try await waitUntil { session.state == .reconnecting && scheduler.pendingCount == 1 }
        session.disconnect()
        XCTAssertEqual(session.state, .disconnected)
        XCTAssertEqual(scheduler.pendingCount, 0)
        XCTAssertEqual(monitor.stopCalls, 1)
        XCTAssertEqual(core.startCount, 1)
        XCTAssertFalse(scheduler.fire())
    }

    @MainActor
    func testMonitorRegistrationFailureDegradesWithoutBreakingTheConnection() async throws {
        let core = try NetworkFakeCore(Self.readyAndWaitScript)
        defer { core.remove() }
        let monitor = ManualNetworkMonitor()
        monitor.canStart = false
        let scheduler = ManualReconnectScheduler()
        let session = makeSession(core: core, monitor: monitor, scheduler: scheduler)
        defer { session.disconnect() }

        var profile = reconnectProfile()
        profile.networkReconnect = true
        session.connect(profile)
        try await waitUntil { session.state == .running && core.startCount == 1 }
        XCTAssertEqual(monitor.startCalls, 1)
        XCTAssertTrue(session.logs.contains("无法监听网络切换，本次不会自动重连。"))

        monitor.services[0].ipv4Addresses = ["198.51.100.9"]
        monitor.notify()
        XCTAssertEqual(scheduler.pendingCount, 0)
        XCTAssertEqual(core.startCount, 1)
    }

    @MainActor
    func testUnexpectedExitAfterRunningBecomesInterruptedWithoutReconnect() async throws {
        let core = try NetworkFakeCore(#"""
        printf 'VPN client started\n'
        /bin/sleep 0.2
        exit 7
        """#)
        defer { core.remove() }
        let scheduler = ManualReconnectScheduler()
        let session = makeSession(core: core, monitor: nil, scheduler: scheduler)
        defer { session.disconnect() }

        session.connect(reconnectProfile())
        try await waitUntil { session.state == .interrupted }
        XCTAssertFalse(session.isActive)
        XCTAssertNil(session.lastError)
        XCTAssertEqual(scheduler.pendingCount, 0)
        XCTAssertTrue(session.logs.contains(where: { $0.contains("核心已退出（状态 7）") }))
    }

    func testReadyClearsResolvedCaptchaErrorForLaterNetworkReconnect() {
        var stale = ConnectionSessionState()
        XCTAssertTrue(stale.requestStart(ReconnectPolicy()))
        stale.connectionEstablished()
        stale.recordError(.captchaFailed)
        XCTAssertTrue(stale.queueNetworkReconnect())
        XCTAssertEqual(stale.processFinished(), .complete)
        XCTAssertEqual(stale.state, .interrupted)

        var resolved = ConnectionSessionState()
        XCTAssertTrue(resolved.requestStart(ReconnectPolicy()))
        resolved.connectionEstablished()
        resolved.recordError(.captchaFailed)
        resolved.clearResolvedError()
        XCTAssertNil(resolved.error)
        XCTAssertTrue(resolved.queueNetworkReconnect())
        XCTAssertEqual(resolved.processFinished(), .reconnect)
        XCTAssertEqual(resolved.state, .reconnecting)
    }

    @MainActor
    func testCaptchaRetrySuccessThenNetworkChangeReconnects() async throws {
        let core = try NetworkFakeCore(#"""
        count=0
        if [ -f "$0.starts" ]; then count=$(/bin/cat "$0.starts"); fi
        count=$((count + 1))
        printf '%s' "$count" > "$0.starts"
        trap 'exit 0' TERM
        graph=""
        while [ "$#" -gt 0 ]; do
            case "$1" in
                -graph-code-file) graph="$2"; shift 2 ;;
                *) shift ;;
            esac
        done
        if [ "$count" -eq 1 ]; then
            printf 'first-image' > "$graph"
            printf 'Graph check code saved to %s\n' "$graph" >&2
            printf 'Please enter rand code:'
            /bin/dd bs=1 count=5 of="$0.first" 2>/dev/null
            printf 'The characters are incorrect or has expired!\n' >&2
            printf 'second-image' > "$graph"
            printf 'Graph check code saved to %s\n' "$graph" >&2
            printf 'Please enter rand code:'
            /bin/dd bs=1 count=5 of="$0.second" 2>/dev/null
        fi
        printf 'VPN client started\n'
        while :; do /bin/sleep 0.05; done
        """#)
        defer { core.remove() }
        let monitor = ManualNetworkMonitor()
        let scheduler = ManualReconnectScheduler()
        let session = makeSession(core: core, monitor: monitor, scheduler: scheduler)
        defer { session.disconnect() }

        var profile = reconnectProfile()
        profile.networkReconnect = true
        session.connect(profile)

        try await waitUntil { session.prompt != nil }
        let first = try XCTUnwrap(session.prompt)
        XCTAssertTrue(try XCTUnwrap(first.captcha).isText)
        XCTAssertEqual(try XCTUnwrap(first.captcha).imageData, Data("first-image".utf8))
        session.submit("A1b2", for: first.id)

        try await waitUntil { session.prompt != nil && session.prompt?.id != first.id }
        let second = try XCTUnwrap(session.prompt)
        XCTAssertEqual(try XCTUnwrap(second.captcha).imageData, Data("second-image".utf8))
        session.submit("B2c3", for: second.id)

        try await waitUntil { session.state == .running && core.startCount == 1 }
        XCTAssertNil(session.lastError)
        XCTAssertTrue(session.logs.contains("图形验证码不正确或已过期，请重试。"))

        monitor.services[0].ipv4Addresses = ["198.51.100.6"]
        monitor.notify()
        XCTAssertEqual(scheduler.pendingCount, 1)
        XCTAssertTrue(scheduler.fire())
        try await waitUntil { session.state == .reconnecting && scheduler.pendingCount == 1 }
        XCTAssertTrue(scheduler.fire())
        try await waitUntil { session.state == .running && core.startCount == 2 }
        XCTAssertEqual(core.startCount, 2)
    }

    @MainActor
    func testUnknownStartupExitDoesNotAutoReconnect() async throws {
        let core = try NetworkFakeCore(#"""
        count=0
        if [ -f "$0.starts" ]; then count=$(/bin/cat "$0.starts"); fi
        count=$((count + 1))
        printf '%s' "$count" > "$0.starts"
        printf 'unknown-startup-exit\n' >&2
        exit 7
        """#)
        defer { core.remove() }
        let scheduler = ManualReconnectScheduler()
        let session = makeSession(core: core, monitor: nil, scheduler: scheduler)
        defer { session.disconnect() }

        var profile = reconnectProfile()
        profile.autoReconnect = true
        profile.reconnectDelay = 0
        session.connect(profile)

        try await waitUntil { session.state == .failed }
        XCTAssertEqual(core.startCount, 1)
        XCTAssertEqual(scheduler.pendingCount, 0)
        XCTAssertFalse(session.isActive)
        XCTAssertEqual(session.lastError, "核心在连接就绪前退出（退出码 7）。")
    }

    @MainActor
    func testQueuedNetworkChangeSurvivesUnknownNonZeroStartupExit() async throws {
        let core = try NetworkFakeCore(#"""
        count=0
        if [ -f "$0.starts" ]; then count=$(/bin/cat "$0.starts"); fi
        count=$((count + 1))
        printf '%s' "$count" > "$0.starts"
        if [ "$count" -eq 1 ]; then
            printf 'not ready\n' >&2
            while [ ! -f "$0.release-exit" ]; do /bin/sleep 0.02; done
            exit 7
        fi
        printf 'VPN client started\n'
        while :; do /bin/sleep 0.05; done
        """#)
        defer { core.remove() }
        let monitor = ManualNetworkMonitor()
        let scheduler = ManualReconnectScheduler()
        let session = makeSession(core: core, monitor: monitor, scheduler: scheduler)
        defer { session.disconnect() }

        var profile = reconnectProfile()
        profile.networkReconnect = true
        session.connect(profile)
        try await waitUntil { session.state == .starting && core.startCount == 1 }

        monitor.services[0].ipv4Addresses = ["198.51.100.7"]
        monitor.notify()
        XCTAssertEqual(scheduler.pendingCount, 1)
        XCTAssertTrue(scheduler.fire())
        XCTAssertEqual(session.state, .starting)
        XCTAssertEqual(scheduler.pendingCount, 0)
        XCTAssertEqual(core.startCount, 1)

        let release = core.url.appendingPathExtension("release-exit")
        try Data().write(to: release)
        try await waitUntil { session.state == .reconnecting && scheduler.pendingCount == 1 }
        XCTAssertNil(session.lastError)
        XCTAssertNil(session.prompt)

        XCTAssertTrue(scheduler.fire())
        try await waitUntil { session.state == .running && core.startCount == 2 }
        XCTAssertEqual(core.startCount, 2)
    }

    @MainActor
    func testOrdinaryReconnectUsesIndependentDelayAndWaitsForExit() async throws {
        let core = try NetworkFakeCore(#"""
        count=0
        if [ -f "$0.starts" ]; then count=$(/bin/cat "$0.starts"); fi
        count=$((count + 1))
        printf '%s' "$count" > "$0.starts"
        if [ "$count" -eq 1 ]; then
            printf 'panic: fixture\n' >&2
            exit 3
        fi
        printf 'VPN client started\n'
        while :; do /bin/sleep 0.05; done
        """#)
        defer { core.remove() }
        let scheduler = ManualReconnectScheduler()
        let session = makeSession(core: core, monitor: nil, scheduler: scheduler)
        defer { session.disconnect() }

        var profile = reconnectProfile()
        profile.autoReconnect = true
        profile.reconnectDelay = 0
        session.connect(profile)
        try await waitUntil { session.state == .reconnecting && scheduler.pendingCount == 1 }
        XCTAssertTrue(session.isActive)
        XCTAssertEqual(core.startCount, 1)
        XCTAssertEqual(scheduler.lastDelay, .zero)

        XCTAssertTrue(scheduler.fire())
        try await waitUntil { session.state == .running && core.startCount == 2 }
        XCTAssertEqual(core.startCount, 2)
    }

    @MainActor
    func testServerShutdownCleanRestartWaitsForExitThenReconnectsOnceWithConfiguredDelay() async throws {
        let core = try NetworkFakeCore(Self.cleanRestartScript)
        defer { core.remove() }
        let scheduler = ManualReconnectScheduler()
        let session = makeSession(core: core, monitor: nil, scheduler: scheduler)
        defer { session.disconnect() }

        var profile = reconnectProfile()
        profile.autoReconnect = true
        profile.reconnectDelay = 2
        session.connect(profile)

        try await waitUntil { session.state == .reconnecting && scheduler.pendingCount == 1 }
        XCTAssertTrue(session.isActive)
        XCTAssertEqual(core.startCount, 1)
        XCTAssertEqual(scheduler.lastDelay, .seconds(2))
        XCTAssertNil(session.lastError)
        let logs = session.logs.joined(separator: "\n")
        XCTAssertTrue(logs.contains(
            "SendConn: server returned SHUTDOWN (cmd 0x08); session terminated by server"
        ))
        XCTAssertTrue(logs.contains(
            "WritePackets: server SHUTDOWN; running cleanup hooks and exiting for clean restart"
        ))

        XCTAssertTrue(scheduler.fire())
        try await waitUntil { session.state == .running && core.startCount == 2 }
        XCTAssertEqual(scheduler.pendingCount, 0)
        XCTAssertEqual(core.startCount, 2)
    }

    @MainActor
    func testServerShutdownCleanRestartDoesNotReconnectWhenAutoReconnectIsOff() async throws {
        let core = try NetworkFakeCore(Self.cleanRestartScript)
        defer { core.remove() }
        let scheduler = ManualReconnectScheduler()
        let session = makeSession(core: core, monitor: nil, scheduler: scheduler)
        defer { session.disconnect() }

        var profile = reconnectProfile()
        profile.reconnectDelay = 3
        session.connect(profile)

        try await waitUntil { session.state == .interrupted }
        XCTAssertFalse(session.isActive)
        XCTAssertEqual(core.startCount, 1)
        XCTAssertEqual(scheduler.pendingCount, 0)
        XCTAssertFalse(scheduler.fire())
        XCTAssertNil(session.lastError)
        let logs = session.logs.joined(separator: "\n")
        XCTAssertTrue(logs.contains("SendConn: server returned SHUTDOWN (cmd 0x08); session terminated by server"))
        XCTAssertTrue(logs.contains(
            "WritePackets: server SHUTDOWN; running cleanup hooks and exiting for clean restart"
        ))
    }

    @MainActor
    func testOrdinaryStatus2ExitWithoutCleanRestartMarkerIsNotRetried() async throws {
        let core = try NetworkFakeCore(#"""
        count=0
        if [ -f "$0.starts" ]; then count=$(/bin/cat "$0.starts"); fi
        count=$((count + 1))
        printf '%s' "$count" > "$0.starts"
        if [ "$count" -eq 1 ]; then
            printf 'VPN client started\n'
            printf 'unclassified exit\n' >&2
            exit 2
        fi
        printf 'VPN client started\n'
        while :; do /bin/sleep 0.05; done
        """#)
        defer { core.remove() }
        let scheduler = ManualReconnectScheduler()
        let session = makeSession(core: core, monitor: nil, scheduler: scheduler)
        defer { session.disconnect() }

        var profile = reconnectProfile()
        profile.autoReconnect = true
        profile.reconnectDelay = 0
        session.connect(profile)

        try await waitUntil { session.state == .interrupted }
        XCTAssertFalse(session.isActive)
        XCTAssertEqual(core.startCount, 1)
        XCTAssertEqual(scheduler.pendingCount, 0)
        XCTAssertNil(session.lastError)
        XCTAssertTrue(session.logs.contains(where: { $0.contains("核心已退出（状态 2）") }))
    }

    @MainActor
    func testQueuedCleanRestartIsCanceledByManualDisconnect() async throws {
        let core = try NetworkFakeCore(Self.cleanRestartScript)
        defer { core.remove() }
        let scheduler = ManualReconnectScheduler()
        let session = makeSession(core: core, monitor: nil, scheduler: scheduler)
        defer { session.disconnect() }

        var profile = reconnectProfile()
        profile.autoReconnect = true
        profile.reconnectDelay = 2
        session.connect(profile)
        try await waitUntil { session.state == .reconnecting && scheduler.pendingCount == 1 }

        session.disconnect()
        XCTAssertEqual(session.state, .disconnected)
        XCTAssertEqual(scheduler.pendingCount, 0)
        XCTAssertFalse(scheduler.fire())
        XCTAssertEqual(core.startCount, 1)
    }

    @MainActor
    func testCleanRestartMarkerDoesNotLeakIntoALaterManualConnection() async throws {
        let core = try NetworkFakeCore(#"""
        count=0
        if [ -f "$0.starts" ]; then count=$(/bin/cat "$0.starts"); fi
        count=$((count + 1))
        printf '%s' "$count" > "$0.starts"
        if [ "$count" -eq 1 ]; then
            printf 'VPN client started\n'
            printf 'SendConn: server returned SHUTDOWN (cmd 0x08); session terminated by server\n'
            printf 'WritePackets: server SHUTDOWN; running cleanup hooks and exiting for clean restart\n'
            exit 3
        fi
        printf 'VPN client started\n'
        exit 2
        """#)
        defer { core.remove() }
        let scheduler = ManualReconnectScheduler()
        let session = makeSession(core: core, monitor: nil, scheduler: scheduler)
        defer { session.disconnect() }

        var profile = reconnectProfile()
        profile.autoReconnect = true
        profile.reconnectDelay = 0
        session.connect(profile)

        // The marker from a run that did not exit with status 2 must not make
        // the next manually started run reconnect on its own status 2 exit.
        try await waitUntil { session.state == .interrupted }
        XCTAssertEqual(core.startCount, 1)
        XCTAssertEqual(scheduler.pendingCount, 0)

        session.connect(profile)
        try await waitUntil { session.state == .interrupted && core.startCount == 2 }
        XCTAssertEqual(scheduler.pendingCount, 0)
        XCTAssertFalse(session.isActive)
        XCTAssertFalse(scheduler.fire())
    }

    @MainActor
    func testSignalExitAfterCleanRestartMarkerDoesNotReconnect() async throws {
        let core = try NetworkFakeCore(#"""
        printf 'VPN client started\n'
        printf 'WritePackets: server SHUTDOWN; running cleanup hooks and exiting for clean restart\n'
        kill -INT $$
        # 信号未生效时用 88 暴露错误路径
        exit 88
        """#)
        defer { core.remove() }
        let scheduler = ManualReconnectScheduler()
        let session = makeSession(core: core, monitor: nil, scheduler: scheduler)
        defer { session.disconnect() }

        var profile = reconnectProfile()
        profile.autoReconnect = true
        session.connect(profile)

        try await waitUntil { !session.isActive || session.state == .reconnecting }
        XCTAssertEqual(session.state, .interrupted)
        XCTAssertEqual(scheduler.pendingCount, 0)
        XCTAssertFalse(scheduler.fire())
        XCTAssertNil(session.lastError)
        // 信号退出的数字状态同样是 2，必须确认这里真的是状态 2 而不是别的退出码。
        let logs = session.logs.joined(separator: "\n")
        XCTAssertTrue(logs.contains("核心已退出（状态 2）"))
    }

    @MainActor
    func testAuthenticationFailureIsNotRetried() async throws {
        let core = try NetworkFakeCore(#"""
        printf 'Invalid username or password!\n' >&2
        exit 2
        """#)
        defer { core.remove() }
        let scheduler = ManualReconnectScheduler()
        let session = makeSession(core: core, monitor: nil, scheduler: scheduler)
        defer { session.disconnect() }

        var profile = reconnectProfile()
        profile.autoReconnect = true
        profile.reconnectDelay = 0
        session.connect(profile)
        try await waitUntil { session.state == .failed }
        XCTAssertEqual(scheduler.pendingCount, 0)
        XCTAssertFalse(session.isActive)
        XCTAssertEqual(scheduler.fire(), false)
        XCTAssertTrue(session.lastError?.contains("无效") == true)
    }

    private static let cleanRestartScript = #"""
    count=0
    if [ -f "$0.starts" ]; then count=$(/bin/cat "$0.starts"); fi
    count=$((count + 1))
    printf '%s' "$count" > "$0.starts"
    if [ "$count" -eq 1 ]; then
        printf 'VPN client started\n'
        printf 'SendConn: server returned SHUTDOWN (cmd 0x08); session terminated by server\n'
        printf 'WritePackets: server SHUTDOWN; running cleanup hooks and exiting for clean restart\n'
        exit 2
    fi
    printf 'VPN client started\n'
    while :; do /bin/sleep 0.05; done
    """#

    private static let readyAndWaitScript = #"""
    count=0
    if [ -f "$0.starts" ]; then count=$(/bin/cat "$0.starts"); fi
    count=$((count + 1))
    printf '%s' "$count" > "$0.starts"
    printf 'start %s\n' "$count" >> "$0.order"
    trap 'printf "exit %s\n" "$count" >> "$0.order"; exit 0' TERM
    printf 'VPN client started\n'
    while :; do /bin/sleep 0.05; done
    """#

    @MainActor
    private func makeSession(
        core: NetworkFakeCore,
        monitor: ManualNetworkMonitor?,
        scheduler: ManualReconnectScheduler
    ) -> ConnectionSession {
        ConnectionSession(
            coreURL: core.url,
            networkMonitor: monitor,
            scheduler: scheduler,
            stabilizationInterval: .milliseconds(30)
        )
    }
}

private func reconnectProfile() -> ConnectionProfile {
    var profile = ConnectionProfile()
    profile.server = "vpn.example.invalid"
    return profile
}

private func wifiService() -> NetworkServiceState {
    var service = NetworkServiceState()
    service.serviceID = "wifi"
    service.interfaceName = "en0"
    service.physical = true
    service.linkActive = true
    service.ipv4Addresses = ["192.0.2.2"]
    service.ipv4Router = "192.0.2.1"
    return service
}

private func ethernetService() -> NetworkServiceState {
    var service = NetworkServiceState()
    service.serviceID = "ethernet"
    service.interfaceName = "en1"
    service.physical = true
    service.linkActive = true
    service.ipv4Addresses = ["203.0.113.2"]
    service.ipv4Router = "203.0.113.1"
    return service
}

private func virtualService() -> NetworkServiceState {
    var service = NetworkServiceState()
    service.serviceID = "tunnel"
    service.interfaceName = "utun8"
    service.physical = false
    service.linkActive = true
    service.ipv4Addresses = ["100.64.0.2"]
    service.ipv4Router = "100.64.0.1"
    return service
}

@MainActor
private final class ManualNetworkMonitor: NetworkChangeMonitor {
    var onNetworkChanged: (@MainActor () -> Void)?

    var services: [NetworkServiceState] = [wifiService()]
    var serviceOrder = ["wifi", "ethernet", "tunnel"]
    var primaryIPv4Interface = "en0"
    var primaryIPv6Interface = ""
    var canStart = true
    private(set) var startCalls = 0
    private(set) var stopCalls = 0
    private(set) var listening = false
    private var previous = PhysicalNetworkSnapshot()

    func start() -> Bool {
        startCalls += 1
        listening = canStart
        return listening
    }

    func stop() {
        stopCalls += 1
        listening = false
        previous = PhysicalNetworkSnapshot()
    }

    func currentSnapshot() -> PhysicalNetworkSnapshot {
        previous = PhysicalNetworkSnapshot.fromServices(
            services,
            serviceOrder: serviceOrder,
            primaryIPv4Interface: primaryIPv4Interface,
            primaryIPv6Interface: primaryIPv6Interface,
            previous: previous
        )
        return previous
    }

    func notify() {
        guard listening else { return }
        onNetworkChanged?()
    }
}

@MainActor
private final class ManualReconnectScheduler: ReconnectScheduler {
    private struct Scheduled {
        let delay: Duration
        let action: @MainActor () -> Void
    }

    private var scheduled: [Scheduled] = []

    var pendingCount: Int { scheduled.count }
    var lastDelay: Duration? { scheduled.last?.delay }

    func schedule(after delay: Duration, action: @escaping @MainActor () -> Void) {
        cancel()
        scheduled.append(Scheduled(delay: delay, action: action))
    }

    func cancel() {
        scheduled.removeAll()
    }

    @discardableResult
    func fire() -> Bool {
        guard !scheduled.isEmpty else { return false }
        let next = scheduled.removeFirst()
        next.action()
        return true
    }
}

private struct NetworkFakeCore {
    let directory: URL
    let url: URL

    init(_ script: String) throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        url = directory.appendingPathComponent("zju-connect")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        do {
            try ("#!/bin/sh\nset -eu\n" + script + "\n").write(
                to: url, atomically: true, encoding: .utf8
            )
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    var startCount: Int {
        guard let text = try? String(
            contentsOf: url.appendingPathExtension("starts"), encoding: .utf8
        ) else { return 0 }
        return Int(text.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
    }

    var orderedLines: [String] {
        guard let text = try? String(
            contentsOf: url.appendingPathExtension("order"), encoding: .utf8
        ) else { return [] }
        return text.split(separator: "\n").map(String.init)
    }

    func remove() {
        try? FileManager.default.removeItem(at: directory)
    }
}

@MainActor
private func waitUntil(
    _ condition: () -> Bool,
    file: StaticString = #filePath,
    line: UInt = #line
) async throws {
    let deadline = ContinuousClock.now + .seconds(5)
    while !condition() && ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(10))
    }
    _ = try XCTUnwrap(
        condition() ? true : nil,
        "Timed out waiting for reconnect fixture.",
        file: file, line: line
    )
}
