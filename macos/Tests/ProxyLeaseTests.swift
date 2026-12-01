import Foundation
import XCTest
@testable import EZ4Connect

private final class FakeProxySystem: @unchecked Sendable {
    struct ServiceState {
        var name: String
        var enabled: Bool
        var groups: [ProxyGroup: ProxyGroupValues]
        var otherValues: [String: Any]
    }

    private let lock = NSLock()
    private var serviceOrder: [String] = []
    private var services: [String: ServiceState] = [:]

    private var authorizationFailure: SystemProxyError?
    private var lockFailure: SystemProxyError?
    private var pendingWriteFailures: [(serviceID: String, group: ProxyGroup)] = []
    private var groupChangeOnNextSessionOpen: (serviceID: String, group: ProxyGroup, values: ProxyGroupValues)?
    private var cancelOnNextSessionOpen = false
    private var cancelOnNextApply = false
    private var commitFailuresRemaining = 0
    private var applyFailuresRemaining = 0
    private var authorizationCount = 0
    private var writeAttemptCount = 0

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    func addService(
        id: String,
        name: String,
        enabled: Bool = true,
        groups: [ProxyGroup: ProxyGroupValues] = [:],
        otherValues: [String: Any] = [:]
    ) {
        locked {
            if services[id] == nil {
                serviceOrder.append(id)
            }
            services[id] = ServiceState(
                name: name,
                enabled: enabled,
                groups: Self.complete(groups),
                otherValues: otherValues
            )
        }
    }

    func removeService(id: String) {
        locked {
            services.removeValue(forKey: id)
            serviceOrder.removeAll { $0 == id }
        }
    }

    func setGroup(_ values: ProxyGroupValues, group: ProxyGroup, serviceID: String) {
        locked {
            guard var service = services[serviceID] else { return }
            service.groups[group] = values
            services[serviceID] = service
        }
    }

    func group(_ group: ProxyGroup, serviceID: String) -> ProxyGroupValues {
        locked { services[serviceID]?.groups[group] ?? .empty }
    }

    func otherValue(serviceID: String, key: String) -> Any? {
        locked { services[serviceID]?.otherValues[key] }
    }

    func setAuthorizationFailure(_ error: SystemProxyError?) {
        locked { authorizationFailure = error }
    }

    func setLockFailure(_ error: SystemProxyError?) {
        locked { lockFailure = error }
    }

    func failNextWrite(serviceID: String, group: ProxyGroup) {
        locked { pendingWriteFailures.append((serviceID: serviceID, group: group)) }
    }

    func changeGroupOnNextSessionOpen(
        serviceID: String,
        group: ProxyGroup,
        values: ProxyGroupValues
    ) {
        locked {
            groupChangeOnNextSessionOpen = (serviceID: serviceID, group: group, values: values)
        }
    }

    func cancelTaskOnNextSessionOpen() {
        locked { cancelOnNextSessionOpen = true }
    }

    func cancelTaskOnNextApply() {
        locked { cancelOnNextApply = true }
    }

    func cancelTaskIfRequestedOnApply() {
        let shouldCancel = locked { () -> Bool in
            let flag = cancelOnNextApply
            cancelOnNextApply = false
            return flag
        }
        if shouldCancel {
            withUnsafeCurrentTask { $0?.cancel() }
        }
    }

    func setCommitFailures(_ count: Int) {
        locked { commitFailuresRemaining = count }
    }

    func setApplyFailures(_ count: Int) {
        locked { applyFailuresRemaining = count }
    }

    func authorizationCountValue() -> Int {
        locked { authorizationCount }
    }

    func writeAttemptCountValue() -> Int {
        locked { writeAttemptCount }
    }

    func snapshot() throws -> [ProxyServiceSnapshot] {
        locked { Self.snapshots(services: services, order: serviceOrder) }
    }

    func openSession() throws -> any SystemProxyPreferencesSession {
        let result: (session: Session, cancel: Bool) = try locked {
            authorizationCount += 1
            if let authorizationFailure {
                throw authorizationFailure
            }
            if let change = groupChangeOnNextSessionOpen {
                groupChangeOnNextSessionOpen = nil
                if var service = services[change.serviceID] {
                    service.groups[change.group] = change.values
                    services[change.serviceID] = service
                }
            }
            let session = Session(system: self, services: services, order: serviceOrder)
            let cancel = cancelOnNextSessionOpen
            cancelOnNextSessionOpen = false
            return (session, cancel)
        }
        if result.cancel {
            withUnsafeCurrentTask { $0?.cancel() }
        }
        return result.session
    }

    func sessionLock() throws {
        try locked {
            if let lockFailure {
                throw lockFailure
            }
        }
    }

    func recordWriteAttempt(serviceID: String, group: ProxyGroup) throws {
        try locked {
            writeAttemptCount += 1
            if let index = pendingWriteFailures.firstIndex(where: {
                $0.serviceID == serviceID && $0.group == group
            }) {
                pendingWriteFailures.remove(at: index)
                throw SystemProxyError.scFailure(42)
            }
        }
    }

    func consumeCommitFailure() throws {
        try locked {
            guard commitFailuresRemaining == 0 else {
                commitFailuresRemaining -= 1
                throw SystemProxyError.commitFailed(42)
            }
        }
    }

    func consumeApplyFailure() throws {
        try locked {
            guard applyFailuresRemaining == 0 else {
                applyFailuresRemaining -= 1
                throw SystemProxyError.applyFailed(42)
            }
        }
    }

    func replaceCommitted(with services: [String: ServiceState]) {
        locked { self.services = services }
    }

    static func snapshots(
        services: [String: ServiceState],
        order: [String]
    ) -> [ProxyServiceSnapshot] {
        order.compactMap { id in
            guard let service = services[id] else { return nil }
            return ProxyServiceSnapshot(
                serviceID: id,
                name: service.name,
                isEnabled: service.enabled,
                supportsProxyProtocol: true,
                groups: complete(service.groups)
            )
        }
    }

    static func complete(_ groups: [ProxyGroup: ProxyGroupValues]) -> [ProxyGroup: ProxyGroupValues] {
        var result = Dictionary(
            uniqueKeysWithValues: ProxyGroup.allCases.map { ($0, ProxyGroupValues.empty) }
        )
        for (group, values) in groups {
            result[group] = values
        }
        return result
    }

    final class Session: SystemProxyPreferencesSession {
        private let system: FakeProxySystem
        private var working: [String: ServiceState]
        private let order: [String]

        init(
            system: FakeProxySystem,
            services: [String: ServiceState],
            order: [String]
        ) {
            self.system = system
            self.working = services
            self.order = order
        }

        func lock() throws {
            try system.sessionLock()
        }

        func reload() throws {}

        func readSnapshot() throws -> [ProxyServiceSnapshot] {
            FakeProxySystem.snapshots(services: working, order: order)
        }

        func write(_ values: ProxyGroupValues, group: ProxyGroup, serviceID: String) throws {
            try system.recordWriteAttempt(serviceID: serviceID, group: group)
            guard var service = working[serviceID] else {
                throw SystemProxyError.serviceUnavailable(serviceID)
            }
            var groups = service.groups
            groups[group] = values
            service.groups = groups
            working[serviceID] = service
        }

        func commit() throws {
            try system.consumeCommitFailure()
            system.replaceCommitted(with: working)
        }

        func apply() throws {
            try system.consumeApplyFailure()
            system.cancelTaskIfRequestedOnApply()
        }

        func close() {}
    }
}

private final class FakeProxyProvider: SystemProxyPreferencesProviding, @unchecked Sendable {
    let system: FakeProxySystem

    init(_ system: FakeProxySystem) {
        self.system = system
    }

    func readSnapshot() throws -> [ProxyServiceSnapshot] {
        try system.snapshot()
    }

    func openAuthorizedSession() throws -> any SystemProxyPreferencesSession {
        try system.openSession()
    }
}

final class ProxyLeaseTests: XCTestCase {
    @MainActor
    func testEnableJournalsThenAppliesAndKeepsPACUntouched() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let system = FakeProxySystem()
        system.addService(
            id: "wifi",
            name: "Wi-Fi",
            otherValues: [
                "ProxyAutoConfigEnable": 1,
                "ProxyAutoConfigURLString": "https://pac.example/proxy.pac",
                "ProxyAutoDiscoveryEnable": 1
            ]
        )
        let controller = makeController(system, directory: directory)

        try await controller.enable(
            httpPort: 11081,
            socksPort: 11080,
            bypass: "localhost; *.local,foo.example bar.example"
        )

        XCTAssertEqual(controller.status, .active)
        XCTAssertEqual(
            system.group(.http, serviceID: "wifi"),
            .endpoint(enabled: true, host: "127.0.0.1", port: 11081)
        )
        XCTAssertEqual(
            system.group(.https, serviceID: "wifi"),
            .endpoint(enabled: true, host: "127.0.0.1", port: 11081)
        )
        XCTAssertEqual(
            system.group(.socks, serviceID: "wifi"),
            .endpoint(enabled: true, host: "127.0.0.1", port: 11080)
        )
        XCTAssertEqual(
            system.group(.bypass, serviceID: "wifi"),
            .bypass(["localhost", "*.local", "foo.example", "bar.example"])
        )
        XCTAssertEqual(system.otherValue(serviceID: "wifi", key: "ProxyAutoConfigEnable") as? Int, 1)
        XCTAssertEqual(
            system.otherValue(serviceID: "wifi", key: "ProxyAutoConfigURLString") as? String,
            "https://pac.example/proxy.pac"
        )

        let store = ProxyJournalStore(directory: directory)
        guard case .journal(let journal) = store.load() else {
            return XCTFail("expected a persisted journal")
        }
        XCTAssertEqual(journal.schemaVersion, 1)
        XCTAssertEqual(journal.installID, store.installID)
        XCTAssertEqual(journal.phase, .applied)
        XCTAssertEqual(journal.records.count, 4)
        XCTAssertEqual(Set(journal.records.map(\.group)), Set(ProxyGroup.allCases))
        XCTAssertFalse(journal.leaseID.isEmpty)

        let data = try Data(contentsOf: store.journalURL)
        let text = try XCTUnwrap(String(data: data, encoding: .utf8))
        for key in ["schemaVersion", "installID", "leaseID", "phase", "records"] {
            XCTAssertTrue(text.contains("\"\(key)\""), "missing journal key \(key)")
        }
        let directoryAttributes = try FileManager.default.attributesOfItem(atPath: directory.path)
        XCTAssertEqual((directoryAttributes[.posixPermissions] as? NSNumber)?.intValue, 0o700)
        let fileAttributes = try FileManager.default.attributesOfItem(atPath: store.journalURL.path)
        XCTAssertEqual((fileAttributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    }

    @MainActor
    func testThirdPartyProxyRequiresConsentAndRestoresOriginalValues() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let system = FakeProxySystem()
        let original = ProxyGroupValues.endpoint(enabled: true, host: "proxy.example", port: 8080)
        system.addService(id: "wifi", name: "Wi-Fi", groups: [.http: original])
        let controller = makeController(system, directory: directory)

        var confirmedConflicts: [SystemProxyConflict] = []
        do {
            try await controller.enable(httpPort: 11081, socksPort: 11080, bypass: "")
            XCTFail("enable should have thrown a conflict")
        } catch let error as SystemProxyError {
            guard case .conflict(let conflicts) = error else {
                return XCTFail("unexpected error: \(error)")
            }
            confirmedConflicts = conflicts
            XCTAssertEqual(conflicts.count, 1)
            XCTAssertEqual(conflicts.first?.serviceID, "wifi")
            XCTAssertEqual(conflicts.first?.groups, [.http])
            XCTAssertEqual(conflicts.first?.beforeValues[.http], original)
        }
        XCTAssertEqual(system.authorizationCountValue(), 0)
        XCTAssertEqual(system.group(.http, serviceID: "wifi"), original)
        XCTAssertFalse(journalExists(directory))
        XCTAssertEqual(controller.status, .inactive)

        try await controller.enable(
            httpPort: 11081,
            socksPort: 11080,
            bypass: "",
            confirmedConflicts: confirmedConflicts
        )
        XCTAssertEqual(
            system.group(.http, serviceID: "wifi"),
            .endpoint(enabled: true, host: "127.0.0.1", port: 11081)
        )
        let store = ProxyJournalStore(directory: directory)
        guard case .journal(let journal) = store.load() else {
            return XCTFail("expected a persisted journal")
        }
        let httpRecord = try XCTUnwrap(journal.records.first { $0.group == .http })
        XCTAssertEqual(httpRecord.before, original)
        XCTAssertEqual(httpRecord.expectedAfter, .endpoint(enabled: true, host: "127.0.0.1", port: 11081))

        try await controller.restore()
        XCTAssertEqual(controller.status, .inactive)
        XCTAssertEqual(system.group(.http, serviceID: "wifi"), original)
        XCTAssertFalse(journalExists(directory))
    }

    @MainActor
    func testConflictValueChangedBetweenCallsRequiresNewConfirmation() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let system = FakeProxySystem()
        let original = ProxyGroupValues.endpoint(enabled: true, host: "proxy.example", port: 8080)
        let changed = ProxyGroupValues.endpoint(enabled: true, host: "other.example", port: 9090)
        system.addService(id: "wifi", name: "Wi-Fi", groups: [.http: original])
        let controller = makeController(system, directory: directory)

        var firstConflicts: [SystemProxyConflict] = []
        do {
            try await controller.enable(httpPort: 11081, socksPort: 11080, bypass: "")
            XCTFail("enable should have thrown a conflict")
        } catch let error as SystemProxyError {
            guard case .conflict(let conflicts) = error else {
                return XCTFail("unexpected error: \(error)")
            }
            firstConflicts = conflicts
        }
        XCTAssertEqual(firstConflicts.first?.beforeValues[.http], original)
        XCTAssertEqual(system.authorizationCountValue(), 0)

        system.setGroup(changed, group: .http, serviceID: "wifi")

        var refreshedConflicts: [SystemProxyConflict] = []
        do {
            try await controller.enable(
                httpPort: 11081,
                socksPort: 11080,
                bypass: "",
                confirmedConflicts: firstConflicts
            )
            XCTFail("changed conflict value must produce a new conflict")
        } catch let error as SystemProxyError {
            guard case .conflict(let conflicts) = error else {
                return XCTFail("unexpected error: \(error)")
            }
            refreshedConflicts = conflicts
            XCTAssertEqual(conflicts.first?.groups, [.http])
            XCTAssertEqual(conflicts.first?.beforeValues[.http], changed)
        }
        XCTAssertEqual(system.authorizationCountValue(), 0)
        XCTAssertEqual(system.group(.http, serviceID: "wifi"), changed)
        XCTAssertFalse(journalExists(directory))
        XCTAssertEqual(controller.status, .inactive)

        try await controller.enable(
            httpPort: 11081,
            socksPort: 11080,
            bypass: "",
            confirmedConflicts: refreshedConflicts
        )
        XCTAssertEqual(
            system.group(.http, serviceID: "wifi"),
            .endpoint(enabled: true, host: "127.0.0.1", port: 11081)
        )
        let store = ProxyJournalStore(directory: directory)
        guard case .journal(let journal) = store.load() else {
            return XCTFail("expected a persisted journal")
        }
        XCTAssertEqual(journal.records.first { $0.group == .http }?.before, changed)

        try await controller.restore()
        XCTAssertEqual(system.group(.http, serviceID: "wifi"), changed)
    }

    @MainActor
    func testConflictValueChangedDuringAuthorizationRequiresReconfirmation() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let system = FakeProxySystem()
        let original = ProxyGroupValues.endpoint(enabled: true, host: "proxy.example", port: 8080)
        let changed = ProxyGroupValues.endpoint(enabled: true, host: "other.example", port: 9090)
        system.addService(id: "wifi", name: "Wi-Fi", groups: [.http: original])
        let controller = makeController(system, directory: directory)

        var firstConflicts: [SystemProxyConflict] = []
        do {
            try await controller.enable(httpPort: 11081, socksPort: 11080, bypass: "")
            XCTFail("enable should have thrown a conflict")
        } catch let error as SystemProxyError {
            guard case .conflict(let conflicts) = error else {
                return XCTFail("unexpected error: \(error)")
            }
            firstConflicts = conflicts
        }
        XCTAssertEqual(firstConflicts.first?.beforeValues[.http], original)

        system.changeGroupOnNextSessionOpen(serviceID: "wifi", group: .http, values: changed)

        var refreshedConflicts: [SystemProxyConflict] = []
        do {
            try await controller.enable(
                httpPort: 11081,
                socksPort: 11080,
                bypass: "",
                confirmedConflicts: firstConflicts
            )
            XCTFail("changed conflict value must be reconfirmed after locking")
        } catch let error as SystemProxyError {
            guard case .conflict(let conflicts) = error else {
                return XCTFail("unexpected error: \(error)")
            }
            refreshedConflicts = conflicts
            XCTAssertEqual(conflicts.first?.groups, [.http])
            XCTAssertEqual(conflicts.first?.beforeValues[.http], changed)
        }
        XCTAssertEqual(system.authorizationCountValue(), 1)
        XCTAssertEqual(system.group(.http, serviceID: "wifi"), changed)
        XCTAssertFalse(journalExists(directory))
        XCTAssertEqual(controller.status, .inactive)

        try await controller.enable(
            httpPort: 11081,
            socksPort: 11080,
            bypass: "",
            confirmedConflicts: refreshedConflicts
        )
        XCTAssertEqual(
            system.group(.http, serviceID: "wifi"),
            .endpoint(enabled: true, host: "127.0.0.1", port: 11081)
        )
        let store = ProxyJournalStore(directory: directory)
        guard case .journal(let journal) = store.load() else {
            return XCTFail("expected a persisted journal")
        }
        XCTAssertEqual(journal.records.first { $0.group == .http }?.before, changed)

        try await controller.restore()
        XCTAssertEqual(system.group(.http, serviceID: "wifi"), changed)
    }

    @MainActor
    func testPermissionDeniedLeavesSystemAndJournalUntouched() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let system = FakeProxySystem()
        system.addService(id: "wifi", name: "Wi-Fi")
        system.setAuthorizationFailure(.permissionDenied)
        let controller = makeController(system, directory: directory)

        do {
            try await controller.enable(httpPort: 11081, socksPort: 11080, bypass: "")
            XCTFail("enable should have thrown")
        } catch let error as SystemProxyError {
            XCTAssertEqual(error, .permissionDenied)
            XCTAssertNotNil(error.errorDescription)
        }
        XCTAssertEqual(system.authorizationCountValue(), 1)
        XCTAssertEqual(system.writeAttemptCountValue(), 0)
        XCTAssertEqual(system.group(.http, serviceID: "wifi"), .empty)
        XCTAssertFalse(journalExists(directory))
        XCTAssertEqual(controller.status, .inactive)
    }

    @MainActor
    func testCancellationAfterAuthorizationDoesNotWriteOrJournal() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let system = FakeProxySystem()
        system.addService(id: "wifi", name: "Wi-Fi")
        system.cancelTaskOnNextSessionOpen()
        let controller = makeController(system, directory: directory)

        let result = await Task { @MainActor in
            try await controller.enable(httpPort: 11081, socksPort: 11080, bypass: "localhost")
        }.result

        switch result {
        case .success:
            XCTFail("enable should have been cancelled after authorization")
        case .failure(let error):
            XCTAssertTrue(error is CancellationError, "unexpected error: \(error)")
        }
        XCTAssertEqual(system.authorizationCountValue(), 1)
        XCTAssertEqual(system.writeAttemptCountValue(), 0)
        XCTAssertEqual(system.group(.http, serviceID: "wifi"), .empty)
        XCTAssertFalse(journalExists(directory))
        XCTAssertEqual(controller.status, .inactive)
    }

    @MainActor
    func testCancellationAfterApplyRollsBackAndPreservesCancellationError() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let system = FakeProxySystem()
        system.addService(id: "wifi", name: "Wi-Fi")
        system.cancelTaskOnNextApply()
        let controller = makeController(system, directory: directory)

        let result = await Task { @MainActor in
            try await controller.enable(httpPort: 11081, socksPort: 11080, bypass: "localhost")
        }.result

        switch result {
        case .success:
            XCTFail("enable should have been cancelled after commit")
        case .failure(let error):
            XCTAssertTrue(error is CancellationError, "unexpected error: \(error)")
        }
        XCTAssertEqual(system.authorizationCountValue(), 2)
        XCTAssertEqual(system.writeAttemptCountValue(), 8)
        XCTAssertEqual(system.group(.http, serviceID: "wifi"), .empty)
        XCTAssertEqual(system.group(.https, serviceID: "wifi"), .empty)
        XCTAssertEqual(system.group(.socks, serviceID: "wifi"), .empty)
        XCTAssertEqual(system.group(.bypass, serviceID: "wifi"), .empty)
        XCTAssertFalse(journalExists(directory))
        XCTAssertEqual(controller.status, .inactive)
    }

    @MainActor
    func testCommitFailureRollsBackAndRemovesJournal() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let system = FakeProxySystem()
        system.addService(id: "wifi", name: "Wi-Fi")
        system.setCommitFailures(1)
        let controller = makeController(system, directory: directory)

        do {
            try await controller.enable(httpPort: 11081, socksPort: 11080, bypass: "localhost")
            XCTFail("enable should have thrown")
        } catch let error as SystemProxyError {
            guard case .commitFailed = error else {
                return XCTFail("unexpected error: \(error)")
            }
        }
        XCTAssertEqual(system.group(.http, serviceID: "wifi"), .empty)
        XCTAssertEqual(system.group(.socks, serviceID: "wifi"), .empty)
        XCTAssertEqual(system.group(.bypass, serviceID: "wifi"), .empty)
        XCTAssertFalse(journalExists(directory))
        XCTAssertEqual(controller.status, .inactive)
    }

    @MainActor
    func testApplyFailureRestoresCommittedValuesAndRemovesJournal() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let system = FakeProxySystem()
        system.addService(id: "wifi", name: "Wi-Fi")
        system.setApplyFailures(1)
        let controller = makeController(system, directory: directory)

        do {
            try await controller.enable(httpPort: 11081, socksPort: 11080, bypass: "localhost")
            XCTFail("enable should have thrown")
        } catch let error as SystemProxyError {
            guard case .applyFailed = error else {
                return XCTFail("unexpected error: \(error)")
            }
        }
        XCTAssertEqual(system.group(.http, serviceID: "wifi"), .empty)
        XCTAssertEqual(system.group(.https, serviceID: "wifi"), .empty)
        XCTAssertEqual(system.group(.socks, serviceID: "wifi"), .empty)
        XCTAssertEqual(system.group(.bypass, serviceID: "wifi"), .empty)
        XCTAssertFalse(journalExists(directory))
        XCTAssertEqual(controller.status, .inactive)
        XCTAssertEqual(system.authorizationCountValue(), 2)
    }

    @MainActor
    func testPartialWriteFailureLeavesNoSystemChanges() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let system = FakeProxySystem()
        system.addService(id: "wifi", name: "Wi-Fi")
        system.addService(id: "ethernet", name: "USB LAN")
        system.failNextWrite(serviceID: "ethernet", group: .socks)
        let controller = makeController(system, directory: directory)

        do {
            try await controller.enable(httpPort: 11081, socksPort: 11080, bypass: "localhost")
            XCTFail("enable should have thrown")
        } catch let error as SystemProxyError {
            guard case .scFailure(42) = error else {
                return XCTFail("unexpected error: \(error)")
            }
        }
        for serviceID in ["wifi", "ethernet"] {
            XCTAssertEqual(system.group(.http, serviceID: serviceID), .empty)
            XCTAssertEqual(system.group(.https, serviceID: serviceID), .empty)
            XCTAssertEqual(system.group(.socks, serviceID: serviceID), .empty)
            XCTAssertEqual(system.group(.bypass, serviceID: serviceID), .empty)
        }
        XCTAssertFalse(journalExists(directory))
        XCTAssertEqual(controller.status, .inactive)
    }

    @MainActor
    func testRestoreSkipsGroupsChangedByThirdParty() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let system = FakeProxySystem()
        system.addService(id: "wifi", name: "Wi-Fi")
        let controller = makeController(system, directory: directory)
        try await controller.enable(httpPort: 11081, socksPort: 11080, bypass: "localhost")

        let thirdParty = ProxyGroupValues.endpoint(enabled: true, host: "other.example", port: 9999)
        system.setGroup(thirdParty, group: .socks, serviceID: "wifi")

        do {
            try await controller.enable(httpPort: 11081, socksPort: 11080, bypass: "localhost")
            XCTFail("active lease with a changed group must not be silently re-enabled")
        } catch let error as SystemProxyError {
            XCTAssertEqual(error, .leaseActive)
        }

        try await controller.restore()

        XCTAssertEqual(controller.status, .inactive)
        XCTAssertEqual(system.group(.http, serviceID: "wifi"), .empty)
        XCTAssertEqual(system.group(.https, serviceID: "wifi"), .empty)
        XCTAssertEqual(system.group(.socks, serviceID: "wifi"), thirdParty)
        XCTAssertEqual(system.group(.bypass, serviceID: "wifi"), .empty)
        XCTAssertFalse(journalExists(directory))
    }

    @MainActor
    func testRestoreDoesNotAuthorizeWhenAllOwnedGroupsWereChanged() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let system = FakeProxySystem()
        system.addService(id: "wifi", name: "Wi-Fi")
        let controller = makeController(system, directory: directory)
        try await controller.enable(httpPort: 11081, socksPort: 11080, bypass: "localhost")
        let authorizationCount = system.authorizationCountValue()

        let http = ProxyGroupValues.endpoint(enabled: true, host: "third.http", port: 1111)
        let https = ProxyGroupValues.endpoint(enabled: true, host: "third.https", port: 2222)
        let socks = ProxyGroupValues.endpoint(enabled: true, host: "third.socks", port: 3333)
        let bypass = ProxyGroupValues.bypass(["third.example"])
        system.setGroup(http, group: .http, serviceID: "wifi")
        system.setGroup(https, group: .https, serviceID: "wifi")
        system.setGroup(socks, group: .socks, serviceID: "wifi")
        system.setGroup(bypass, group: .bypass, serviceID: "wifi")

        try await controller.restore()

        XCTAssertEqual(controller.status, .inactive)
        XCTAssertEqual(system.authorizationCountValue(), authorizationCount)
        XCTAssertEqual(system.group(.http, serviceID: "wifi"), http)
        XCTAssertEqual(system.group(.https, serviceID: "wifi"), https)
        XCTAssertEqual(system.group(.socks, serviceID: "wifi"), socks)
        XCTAssertEqual(system.group(.bypass, serviceID: "wifi"), bypass)
        XCTAssertFalse(journalExists(directory))
    }

    @MainActor
    func testRestoreHandlesDeletedService() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let system = FakeProxySystem()
        system.addService(id: "wifi", name: "Wi-Fi")
        system.addService(id: "ethernet", name: "USB LAN")
        let controller = makeController(system, directory: directory)
        try await controller.enable(httpPort: 11081, socksPort: 11080, bypass: "localhost")

        system.removeService(id: "ethernet")
        try await controller.restore()

        XCTAssertEqual(controller.status, .inactive)
        XCTAssertEqual(system.group(.http, serviceID: "wifi"), .empty)
        XCTAssertEqual(system.group(.socks, serviceID: "wifi"), .empty)
        XCTAssertFalse(journalExists(directory))
    }

    @MainActor
    func testRelaunchRequiresRecoveryAndReconnectDoesNotExtendNewServices() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let system = FakeProxySystem()
        system.addService(id: "wifi", name: "Wi-Fi")
        let controller = makeController(system, directory: directory)
        try await controller.enable(httpPort: 11081, socksPort: 11080, bypass: "localhost")

        system.addService(id: "ethernet", name: "USB LAN")
        let authCount = system.authorizationCountValue()
        try await controller.enable(httpPort: 11081, socksPort: 11080, bypass: "localhost")
        XCTAssertEqual(controller.status, .active)
        XCTAssertEqual(system.group(.http, serviceID: "ethernet"), .empty)
        XCTAssertEqual(system.authorizationCountValue(), authCount)

        let relaunched = makeController(system, directory: directory)
        XCTAssertEqual(relaunched.status, .recoveryNeeded)
        do {
            try await relaunched.enable(httpPort: 11081, socksPort: 11080, bypass: "localhost")
            XCTFail("enable should require recovery first")
        } catch let error as SystemProxyError {
            XCTAssertEqual(error, .recoveryRequired)
        }
        XCTAssertEqual(system.authorizationCountValue(), authCount)

        try await relaunched.restore()
        let authAfterRecovery = system.authorizationCountValue()
        XCTAssertGreaterThan(authAfterRecovery, authCount)
        XCTAssertEqual(relaunched.status, .inactive)
        XCTAssertEqual(system.group(.http, serviceID: "wifi"), .empty)
        XCTAssertFalse(journalExists(directory))

        try await relaunched.restore()
        XCTAssertEqual(relaunched.status, .inactive)
        XCTAssertEqual(system.authorizationCountValue(), authAfterRecovery)
    }

    @MainActor
    func testPreparedJournalFromInterruptedEnableIsRecovered() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let system = FakeProxySystem()
        system.addService(id: "wifi", name: "Wi-Fi")
        let store = ProxyJournalStore(directory: directory)
        let before = ProxyGroupValues.empty
        let after = ProxyGroupValues.endpoint(enabled: true, host: "127.0.0.1", port: 11081)
        let record = ProxyJournalRecord(
            serviceID: "wifi",
            group: .http,
            before: before,
            expectedAfter: after
        )
        try store.save(
            ProxyJournal(
                schemaVersion: 1,
                installID: store.installID,
                leaseID: "interrupted-enable",
                phase: .prepared,
                records: [record]
            )
        )
        system.setGroup(after, group: .http, serviceID: "wifi")

        let controller = makeController(system, directory: directory)
        XCTAssertEqual(controller.status, .recoveryNeeded)
        try await controller.restore()

        XCTAssertEqual(controller.status, .inactive)
        XCTAssertEqual(system.group(.http, serviceID: "wifi"), before)
        XCTAssertFalse(journalExists(directory))
    }

    @MainActor
    func testCorruptJournalIsReportedWithoutGuessingOrClearing() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let system = FakeProxySystem()
        system.addService(id: "wifi", name: "Wi-Fi")
        let store = ProxyJournalStore(directory: directory)
        try Data("not-a-journal".utf8).write(to: store.journalURL)

        let controller = makeController(system, directory: directory)
        XCTAssertEqual(controller.status, .unavailable(.journalCorrupted))
        do {
            try await controller.restore()
            XCTFail("restore should refuse a corrupt journal")
        } catch let error as SystemProxyError {
            XCTAssertEqual(error, .journalCorrupted)
        }
        XCTAssertTrue(journalExists(directory))
        XCTAssertEqual(system.authorizationCountValue(), 0)
        XCTAssertEqual(system.group(.http, serviceID: "wifi"), .empty)
    }

    @MainActor
    func testIncompleteRollbackKeepsJournalAndLaterRestoreSucceeds() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let system = FakeProxySystem()
        system.addService(id: "wifi", name: "Wi-Fi")
        system.setApplyFailures(2)
        let controller = makeController(system, directory: directory)

        do {
            try await controller.enable(httpPort: 11081, socksPort: 11080, bypass: "localhost")
            XCTFail("enable should have thrown")
        } catch let error as SystemProxyError {
            guard case .incompleteRestore(let remaining) = error else {
                return XCTFail("unexpected error: \(error)")
            }
            XCTAssertEqual(remaining, 4)
        }
        XCTAssertEqual(controller.status, .recoveryNeeded)
        XCTAssertTrue(journalExists(directory))
        guard case .journal(let journal) = ProxyJournalStore(directory: directory).load() else {
            return XCTFail("expected the journal to be retained")
        }
        XCTAssertEqual(journal.records.count, 4)

        system.setApplyFailures(0)
        try await controller.restore()
        XCTAssertEqual(controller.status, .inactive)
        XCTAssertEqual(system.group(.http, serviceID: "wifi"), .empty)
        XCTAssertFalse(journalExists(directory))
    }

    @MainActor
    func testJournalCleanupFailureReportsRecoveryNeededAndCanBeRetried() async throws {
        let directory = temporaryDirectory()
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o700],
                ofItemAtPath: directory.path
            )
            try? FileManager.default.removeItem(at: directory)
        }
        let system = FakeProxySystem()
        system.addService(id: "wifi", name: "Wi-Fi")
        let controller = makeController(system, directory: directory)
        try await controller.enable(httpPort: 11081, socksPort: 11080, bypass: "localhost")

        try FileManager.default.setAttributes(
            [.posixPermissions: 0o500],
            ofItemAtPath: directory.path
        )
        do {
            try await controller.restore()
            XCTFail("restore should report the journal cleanup failure")
        } catch let error as SystemProxyError {
            guard case .journalCleanupFailed = error else {
                return XCTFail("unexpected error: \(error)")
            }
        }
        XCTAssertEqual(controller.status, .recoveryNeeded)
        XCTAssertTrue(journalExists(directory))
        XCTAssertEqual(system.group(.http, serviceID: "wifi"), .empty)

        try FileManager.default.setAttributes(
            [.posixPermissions: 0o700],
            ofItemAtPath: directory.path
        )
        try await controller.restore()
        XCTAssertEqual(controller.status, .inactive)
        XCTAssertFalse(journalExists(directory))
    }

    @MainActor
    func testNoActualChangeNeedsNoJournalOrAuthorization() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let system = FakeProxySystem()
        system.addService(
            id: "wifi",
            name: "Wi-Fi",
            groups: [
                .http: .endpoint(enabled: true, host: "127.0.0.1", port: 11081),
                .https: .endpoint(enabled: true, host: "127.0.0.1", port: 11081),
                .socks: .endpoint(enabled: true, host: "127.0.0.1", port: 11080),
                .bypass: .bypass([])
            ]
        )
        let controller = makeController(system, directory: directory)

        try await controller.enable(httpPort: 11081, socksPort: 11080, bypass: "")

        XCTAssertEqual(controller.status, .active)
        XCTAssertEqual(system.authorizationCountValue(), 0)
        XCTAssertFalse(journalExists(directory))

        try await controller.restore()
        XCTAssertEqual(controller.status, .inactive)
        XCTAssertEqual(system.authorizationCountValue(), 0)
        XCTAssertEqual(
            system.group(.http, serviceID: "wifi"),
            .endpoint(enabled: true, host: "127.0.0.1", port: 11081)
        )
    }
}

// MARK: - Helpers

private func temporaryDirectory() -> URL {
    FileManager.default.temporaryDirectory
        .appendingPathComponent("ProxyLeaseTests-\(UUID().uuidString)", isDirectory: true)
}

@MainActor
private func makeController(
    _ system: FakeProxySystem,
    directory: URL
) -> SystemProxyController {
    SystemProxyController(storageDirectory: directory, provider: FakeProxyProvider(system))
}

private func journalExists(_ directory: URL) -> Bool {
    FileManager.default.fileExists(
        atPath: directory.appendingPathComponent(ProxyJournalStore.journalFileName).path
    )
}
