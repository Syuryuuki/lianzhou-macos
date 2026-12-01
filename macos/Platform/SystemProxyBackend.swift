import Combine
import Foundation
import Security
import SystemConfiguration

enum SystemProxyStatus: Equatable, Sendable {
    case inactive
    case active
    case recoveryNeeded
    case unavailable(SystemProxyUnavailableReason)
}

enum SystemProxyUnavailableReason: Equatable, Sendable {
    case journalCorrupted
    case storageUnavailable
}

struct SystemProxyConflict: Equatable, Sendable {
    let serviceID: String
    let serviceName: String?
    /// 受影响的组，按固定顺序排列。
    let groups: [ProxyGroup]
    /// 每个受影响组在冲突探测时的原始值；UI 必须原样带回给下一次 enable。
    let beforeValues: [ProxyGroup: ProxyGroupValues]

    init(
        serviceID: String,
        serviceName: String?,
        beforeValues: [ProxyGroup: ProxyGroupValues]
    ) {
        self.serviceID = serviceID
        self.serviceName = serviceName
        var orderedGroups: [ProxyGroup] = []
        var normalizedValues: [ProxyGroup: ProxyGroupValues] = [:]
        for group in ProxyGroup.allCases {
            guard let value = beforeValues[group] else { continue }
            orderedGroups.append(group)
            normalizedValues[group] = value
        }
        self.groups = orderedGroups
        self.beforeValues = normalizedValues
    }
}

enum SystemProxyError: LocalizedError, Equatable, Sendable {
    case conflict([SystemProxyConflict])
    case permissionDenied
    case authorizationCancelled
    case authorizationUnavailable(Int32)
    case liveWritesDisabled
    case preferencesBusy
    case preferencesLockFailed(Int32)
    case serviceUnavailable(String)
    case unsupportedService(String)
    case unsupportedValue(String)
    case commitFailed(Int32)
    case applyFailed(Int32)
    case readbackMismatch
    case scFailure(Int32)
    case journalCorrupted
    case journalUnavailable(ProxyJournalError)
    case journalCleanupFailed(ProxyJournalError)
    case recoveryRequired
    case leaseActive
    case incompleteRestore(remaining: Int)
    case invalidConfiguration(String)

    var errorDescription: String? {
        switch self {
        case .conflict:
            return "检测到其他应用或用户设置的代理。确认替换后才能继续。"
        case .permissionDenied:
            return "没有修改系统代理的权限。"
        case .authorizationCancelled:
            return "已取消系统代理授权。"
        case .authorizationUnavailable(let status):
            return "系统代理授权失败（错误码 \(status)）。"
        case .liveWritesDisabled:
            return "系统代理写入尚未通过隔离验收，本次未修改系统设置。"
        case .preferencesBusy:
            return "系统网络设置正被其他进程修改，请稍后重试。"
        case .preferencesLockFailed(let code):
            return "无法锁定系统网络设置（错误码 \(code)）。"
        case .serviceUnavailable(let detail):
            return "网络服务不可用：\(detail)"
        case .unsupportedService(let serviceID):
            return "网络服务缺少代理配置：\(serviceID)"
        case .unsupportedValue(let detail):
            return "系统代理设置包含不支持的值：\(detail)"
        case .commitFailed(let code):
            return "系统代理设置提交失败（错误码 \(code)）。"
        case .applyFailed(let code):
            return "系统代理设置应用失败（错误码 \(code)）。"
        case .readbackMismatch:
            return "系统代理设置在写入后校验不一致。"
        case .scFailure(let code):
            return "系统网络设置操作失败（错误码 \(code)）。"
        case .journalCorrupted:
            return "代理恢复记录已损坏。不会猜测或清除现有代理，请到系统设置中检查。"
        case .journalUnavailable:
            return "无法读写代理恢复记录。"
        case .journalCleanupFailed:
            return "代理已处理，但恢复记录未能清理。"
        case .recoveryRequired:
            return "上一次系统代理修改尚未完成恢复，请先恢复后再启用。"
        case .leaseActive:
            return "已有一套系统代理记录或代理值已被改动，请先恢复再重新启用。"
        case .incompleteRestore(let remaining):
            return "系统代理未能完全恢复，仍有 \(remaining) 项记录待处理。"
        case .invalidConfiguration(let detail):
            return "系统代理参数无效：\(detail)"
        }
    }
}

struct SystemProxyConfiguration: Equatable, Sendable {
    static let loopbackHost = "127.0.0.1"

    let httpPort: Int
    let socksPort: Int
    let bypassDomains: [String]

    init(httpPort: Int, socksPort: Int, bypass: String) throws {
        guard (1...65535).contains(httpPort) else {
            throw SystemProxyError.invalidConfiguration("HTTP 端口超出范围")
        }
        guard (1...65535).contains(socksPort) else {
            throw SystemProxyError.invalidConfiguration("SOCKS 端口超出范围")
        }
        self.httpPort = httpPort
        self.socksPort = socksPort
        self.bypassDomains = Self.parseBypass(bypass)
    }

    func desiredValues(for group: ProxyGroup) -> ProxyGroupValues {
        switch group {
        case .http:
            return .endpoint(enabled: true, host: Self.loopbackHost, port: httpPort)
        case .https:
            return .endpoint(enabled: true, host: Self.loopbackHost, port: httpPort)
        case .socks:
            return .endpoint(enabled: true, host: Self.loopbackHost, port: socksPort)
        case .bypass:
            return .bypass(bypassDomains)
        }
    }

    private static func parseBypass(_ value: String) -> [String] {
        value
            .split(whereSeparator: { $0 == "," || $0 == ";" || $0.isWhitespace })
            .map(String.init)
    }
}

extension ProxyGroupValues {
    func matchesDesired(_ desired: ProxyGroupValues, group: ProxyGroup) -> Bool {
        switch group {
        case .http, .https, .socks:
            return enabled == desired.enabled && host == desired.host && port == desired.port
        case .bypass:
            return (bypassDomains ?? []) == (desired.bypassDomains ?? [])
        }
    }

    func conflicts(with desired: ProxyGroupValues, group: ProxyGroup) -> Bool {
        guard !matchesDesired(desired, group: group) else { return false }
        switch group {
        case .http, .https, .socks:
            return enabled == true || !(host ?? "").isEmpty || port != nil
        case .bypass:
            return !(bypassDomains ?? []).isEmpty
        }
    }
}

struct ProxyServiceSnapshot: Equatable, Sendable {
    let serviceID: String
    let name: String?
    let isEnabled: Bool
    let supportsProxyProtocol: Bool
    let groups: [ProxyGroup: ProxyGroupValues]
}

protocol SystemProxyPreferencesProviding: Sendable {
    /// 只读探测，不触发授权。
    func readSnapshot() throws -> [ProxyServiceSnapshot]
    /// 取得授权并打开可写会话；授权交互必须发生在这一层，且不能在主线程调用。
    func openAuthorizedSession() throws -> any SystemProxyPreferencesSession
}

protocol SystemProxyPreferencesSession: AnyObject {
    func lock() throws
    func reload() throws
    func readSnapshot() throws -> [ProxyServiceSnapshot]
    func write(_ values: ProxyGroupValues, group: ProxyGroup, serviceID: String) throws
    func commit() throws
    func apply() throws
    func close()
}

enum SystemProxyLiveGate {
    static let environmentKey = "EZ4CONNECT_ENABLE_LIVE_SYSTEM_PROXY"

    /// 真机写入的软闸门。P01 的隔离验收完成前，默认不开。
    static var isOpen: Bool {
        ProcessInfo.processInfo.environment[environmentKey] == "1"
    }
}

// MARK: - SystemConfiguration 实现

final class SystemProxySCPreferencesProvider: SystemProxyPreferencesProviding, Sendable {
    private let processName: String
    private let requireLiveOptIn: Bool

    init(processName: String = "EZ4Connect", requireLiveOptIn: Bool = true) {
        self.processName = processName
        self.requireLiveOptIn = requireLiveOptIn
    }

    func readSnapshot() throws -> [ProxyServiceSnapshot] {
        let preferences = try Self.createPreferences()
        return try Self.readSnapshot(from: preferences)
    }

    func openAuthorizedSession() throws -> any SystemProxyPreferencesSession {
        if requireLiveOptIn && !SystemProxyLiveGate.isOpen {
            throw SystemProxyError.liveWritesDisabled
        }
        let authorization = try Self.createAuthorization()
        guard let preferences = SCPreferencesCreateWithAuthorization(
            nil,
            processName as CFString,
            nil,
            authorization
        ) else {
            let code = SCError()
            AuthorizationFree(authorization, [.destroyRights])
            throw Self.mapSCError(code)
        }
        return AuthorizedSystemProxySession(preferences: preferences, authorization: authorization)
    }

    private static func createPreferences() throws -> SCPreferences {
        guard let preferences = SCPreferencesCreate(
            nil,
            "EZ4Connect.SystemProxy.Read" as CFString,
            nil
        ) else {
            throw mapSCError(SCError())
        }
        return preferences
    }

    private static func createAuthorization() throws -> AuthorizationRef {
        var authorization: AuthorizationRef?
        let status: OSStatus = "system.preferences.network".withCString { rightName -> OSStatus in
            var item = AuthorizationItem(
                name: rightName,
                valueLength: 0,
                value: nil,
                flags: 0
            )
            return withUnsafeMutablePointer(to: &item) { itemPointer -> OSStatus in
                var rights = AuthorizationRights(count: 1, items: itemPointer)
                return AuthorizationCreate(
                    &rights,
                    nil,
                    [.interactionAllowed, .extendRights],
                    &authorization
                )
            }
        }
        switch status {
        case errAuthorizationSuccess:
            guard let authorization else {
                throw SystemProxyError.authorizationUnavailable(status)
            }
            return authorization
        case errAuthorizationCanceled:
            throw SystemProxyError.authorizationCancelled
        case errAuthorizationDenied, errAuthorizationInteractionNotAllowed:
            throw SystemProxyError.permissionDenied
        default:
            throw SystemProxyError.authorizationUnavailable(status)
        }
    }

    fileprivate static func mapSCError(_ code: Int32) -> SystemProxyError {
        switch Int(code) {
        case kSCStatusAccessError:
            return .permissionDenied
        case kSCStatusPrefsBusy, kSCStatusLocked:
            return .preferencesBusy
        default:
            return .scFailure(code)
        }
    }

    fileprivate static func readSnapshot(from preferences: SCPreferences) throws -> [ProxyServiceSnapshot] {
        guard let services = SCNetworkServiceCopyAll(preferences) as? [SCNetworkService] else {
            let code = SCError()
            if code != kSCStatusOK {
                throw mapSCError(code)
            }
            return []
        }
        return try services.compactMap { service -> ProxyServiceSnapshot? in
            guard let serviceIDReference = SCNetworkServiceGetServiceID(service) else {
                return nil
            }
            let serviceID = serviceIDReference as String
            let name = SCNetworkServiceGetName(service).map { $0 as String }
            let enabled = SCNetworkServiceGetEnabled(service)
            guard let protocolReference = SCNetworkServiceCopyProtocol(
                service,
                kSCNetworkProtocolTypeProxies
            ) else {
                return ProxyServiceSnapshot(
                    serviceID: serviceID,
                    name: name,
                    isEnabled: enabled,
                    supportsProxyProtocol: false,
                    groups: emptyGroups()
                )
            }
            let raw = SCNetworkProtocolGetConfiguration(protocolReference) as? [String: Any] ?? [:]
            return ProxyServiceSnapshot(
                serviceID: serviceID,
                name: name,
                isEnabled: enabled,
                supportsProxyProtocol: true,
                groups: try decodeGroups(raw, serviceID: serviceID)
            )
        }
    }

    private static func emptyGroups() -> [ProxyGroup: ProxyGroupValues] {
        Dictionary(uniqueKeysWithValues: ProxyGroup.allCases.map { ($0, .empty) })
    }

    private static func decodeGroups(
        _ raw: [String: Any],
        serviceID: String
    ) throws -> [ProxyGroup: ProxyGroupValues] {
        let http = ProxyGroupValues(
            enabled: try decodeBool(raw, key: kSCPropNetProxiesHTTPEnable, serviceID: serviceID),
            host: try decodeString(raw, key: kSCPropNetProxiesHTTPProxy, serviceID: serviceID),
            port: try decodeInteger(raw, key: kSCPropNetProxiesHTTPPort, serviceID: serviceID)
        )
        let https = ProxyGroupValues(
            enabled: try decodeBool(raw, key: kSCPropNetProxiesHTTPSEnable, serviceID: serviceID),
            host: try decodeString(raw, key: kSCPropNetProxiesHTTPSProxy, serviceID: serviceID),
            port: try decodeInteger(raw, key: kSCPropNetProxiesHTTPSPort, serviceID: serviceID)
        )
        let socks = ProxyGroupValues(
            enabled: try decodeBool(raw, key: kSCPropNetProxiesSOCKSEnable, serviceID: serviceID),
            host: try decodeString(raw, key: kSCPropNetProxiesSOCKSProxy, serviceID: serviceID),
            port: try decodeInteger(raw, key: kSCPropNetProxiesSOCKSPort, serviceID: serviceID)
        )
        let bypass = ProxyGroupValues(
            bypassDomains: try decodeStrings(raw, key: kSCPropNetProxiesExceptionsList, serviceID: serviceID)
        )
        return [.http: http, .https: https, .socks: socks, .bypass: bypass]
    }

    private static func decodeBool(
        _ raw: [String: Any],
        key: CFString,
        serviceID: String
    ) throws -> Bool? {
        guard let value = raw[key as String] else { return nil }
        if let number = value as? NSNumber {
            let intValue = number.intValue
            guard intValue == 0 || intValue == 1 else {
                throw unsupportedValue(key, serviceID: serviceID)
            }
            return intValue == 1
        }
        if let bool = value as? Bool {
            return bool
        }
        throw unsupportedValue(key, serviceID: serviceID)
    }

    private static func decodeInteger(
        _ raw: [String: Any],
        key: CFString,
        serviceID: String
    ) throws -> Int? {
        guard let value = raw[key as String] else { return nil }
        guard let number = value as? NSNumber else {
            throw unsupportedValue(key, serviceID: serviceID)
        }
        return number.intValue
    }

    private static func decodeString(
        _ raw: [String: Any],
        key: CFString,
        serviceID: String
    ) throws -> String? {
        guard let value = raw[key as String] else { return nil }
        guard let string = value as? String else {
            throw unsupportedValue(key, serviceID: serviceID)
        }
        return string
    }

    private static func decodeStrings(
        _ raw: [String: Any],
        key: CFString,
        serviceID: String
    ) throws -> [String]? {
        guard let value = raw[key as String] else { return nil }
        if let strings = value as? [String] {
            return strings
        }
        if let array = value as? [Any] {
            var result: [String] = []
            for element in array {
                guard let string = element as? String else {
                    throw unsupportedValue(key, serviceID: serviceID)
                }
                result.append(string)
            }
            return result
        }
        throw unsupportedValue(key, serviceID: serviceID)
    }

    private static func unsupportedValue(_ key: CFString, serviceID: String) -> SystemProxyError {
        .unsupportedValue("\(serviceID) \(key)")
    }
}

private final class AuthorizedSystemProxySession: SystemProxyPreferencesSession {
    private let preferences: SCPreferences
    private let authorization: AuthorizationRef
    private var locked = false
    private var closed = false

    init(preferences: SCPreferences, authorization: AuthorizationRef) {
        self.preferences = preferences
        self.authorization = authorization
    }

    deinit {
        close()
    }

    func lock() throws {
        guard !locked else { return }
        let deadline = DispatchTime.now() + .milliseconds(2000)
        while true {
            if SCPreferencesLock(preferences, false) {
                locked = true
                return
            }
            let code = SCError()
            let busy = Int(code) == kSCStatusPrefsBusy || Int(code) == kSCStatusLocked
            guard busy && DispatchTime.now() < deadline else {
                throw SystemProxySCPreferencesProvider.mapSCError(code)
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
    }

    func reload() throws {
        SCPreferencesSynchronize(preferences)
    }

    func readSnapshot() throws -> [ProxyServiceSnapshot] {
        try SystemProxySCPreferencesProvider.readSnapshot(from: preferences)
    }

    func write(_ values: ProxyGroupValues, group: ProxyGroup, serviceID: String) throws {
        guard !closed else {
            throw SystemProxyError.serviceUnavailable(serviceID)
        }
        guard let service = SCNetworkServiceCopy(preferences, serviceID as CFString) else {
            throw SystemProxyError.serviceUnavailable(serviceID)
        }
        guard let protocolReference = SCNetworkServiceCopyProtocol(
            service,
            kSCNetworkProtocolTypeProxies
        ) else {
            throw SystemProxyError.unsupportedService(serviceID)
        }
        let current = SCNetworkProtocolGetConfiguration(protocolReference) as? [String: Any] ?? [:]
        let updated = NSMutableDictionary(dictionary: current)
        for (key, value) in Self.properties(for: values, group: group) {
            if let value {
                updated[key] = value
            } else {
                updated.removeObject(forKey: key)
            }
        }
        guard SCNetworkProtocolSetConfiguration(protocolReference, updated as CFDictionary) else {
            throw SystemProxySCPreferencesProvider.mapSCError(SCError())
        }
    }

    func commit() throws {
        guard SCPreferencesCommitChanges(preferences) else {
            throw SystemProxyError.commitFailed(SCError())
        }
    }

    func apply() throws {
        guard SCPreferencesApplyChanges(preferences) else {
            throw SystemProxyError.applyFailed(SCError())
        }
    }

    func close() {
        guard !closed else { return }
        if locked {
            _ = SCPreferencesUnlock(preferences)
            locked = false
        }
        closed = true
        AuthorizationFree(authorization, [.destroyRights])
    }

    private static func properties(
        for values: ProxyGroupValues,
        group: ProxyGroup
    ) -> [(String, Any?)] {
        switch group {
        case .http:
            return [
                (kSCPropNetProxiesHTTPEnable as String, values.enabled.map { NSNumber(value: $0) }),
                (kSCPropNetProxiesHTTPProxy as String, values.host.map { $0 as NSString }),
                (kSCPropNetProxiesHTTPPort as String, values.port.map { NSNumber(value: $0) })
            ]
        case .https:
            return [
                (kSCPropNetProxiesHTTPSEnable as String, values.enabled.map { NSNumber(value: $0) }),
                (kSCPropNetProxiesHTTPSProxy as String, values.host.map { $0 as NSString }),
                (kSCPropNetProxiesHTTPSPort as String, values.port.map { NSNumber(value: $0) })
            ]
        case .socks:
            return [
                (kSCPropNetProxiesSOCKSEnable as String, values.enabled.map { NSNumber(value: $0) }),
                (kSCPropNetProxiesSOCKSProxy as String, values.host.map { $0 as NSString }),
                (kSCPropNetProxiesSOCKSPort as String, values.port.map { NSNumber(value: $0) })
            ]
        case .bypass:
            return [
                (kSCPropNetProxiesExceptionsList as String, values.bypassDomains.map { $0 as NSArray })
            ]
        }
    }
}

// MARK: - 事务引擎

enum SystemProxyEnableResult: Equatable, Sendable {
    case enabled(records: Int)
    case alreadyEnabled
}

enum SystemProxyRestoreResult: Equatable, Sendable {
    case restored(records: Int)
    case nothingToRestore
}

final class SystemProxyBackend: Sendable {
    private let provider: any SystemProxyPreferencesProviding
    private let store: ProxyJournalStore

    init(provider: any SystemProxyPreferencesProviding, journal store: ProxyJournalStore) {
        self.provider = provider
        self.store = store
    }

    func enable(
        _ configuration: SystemProxyConfiguration,
        confirmedConflicts: [SystemProxyConflict]?
    ) throws -> SystemProxyEnableResult {
        switch store.load() {
        case .missing:
            break
        case .corrupted:
            throw SystemProxyError.journalCorrupted
        case .unavailable(let error):
            throw SystemProxyError.journalUnavailable(error)
        case .journal(let previous):
            return try continueExistingLease(previous, configuration: configuration)
        }

        let preflight = try provider.readSnapshot()
        let targets = try enabledTargets(in: preflight, configuration: configuration)
        guard !targets.serviceIDs.isEmpty else {
            throw SystemProxyError.serviceUnavailable("没有已启用的网络服务")
        }
        if !targets.conflicts.isEmpty && !conflictsAreConfirmed(targets.conflicts, by: confirmedConflicts) {
            throw SystemProxyError.conflict(targets.conflicts)
        }
        if targets.changes.isEmpty {
            return .alreadyEnabled
        }

        try Task.checkCancellation()
        let session = try provider.openAuthorizedSession()
        defer { session.close() }
        try Task.checkCancellation()
        try session.lock()
        try Task.checkCancellation()
        try session.reload()
        let lockedSnapshot = try session.readSnapshot()
        let locked = try enabledTargets(
            in: lockedSnapshot,
            configuration: configuration,
            restrictingTo: targets.serviceIDs
        )
        if !locked.conflicts.isEmpty && !conflictsAreConfirmed(locked.conflicts, by: confirmedConflicts) {
            // 用户确认的是第一次探测到的值；拿锁后值变了就必须重新确认。
            throw SystemProxyError.conflict(locked.conflicts)
        }
        guard !locked.serviceIDs.isEmpty else {
            throw SystemProxyError.serviceUnavailable("已启用的网络服务已变化")
        }
        let records = locked.changes
        guard !records.isEmpty else {
            return .alreadyEnabled
        }

        var journal = ProxyJournal(
            schemaVersion: ProxyJournal.currentSchemaVersion,
            installID: store.installID,
            leaseID: UUID().uuidString,
            phase: .prepared,
            records: records
        )
        do {
            try store.save(journal)
        } catch let error as ProxyJournalError {
            throw SystemProxyError.journalUnavailable(error)
        }

        do {
            for record in records {
                try session.write(record.expectedAfter, group: record.group, serviceID: record.serviceID)
            }
            try Task.checkCancellation()
            try session.commit()
            try Task.checkCancellation()
            try session.apply()
            try Task.checkCancellation()
            try session.reload()
            let readback = try session.readSnapshot()
            guard recordsMatch(records, in: readback, expected: .expectedAfter) else {
                throw SystemProxyError.readbackMismatch
            }
            try Task.checkCancellation()
            journal.phase = .applied
            try store.save(journal)
            try Task.checkCancellation()
            return .enabled(records: records.count)
        } catch {
            session.close()
            do {
                try restoreRecords(&journal)
            } catch let rollbackError as SystemProxyError {
                if case .journalCleanupFailed = rollbackError {
                    throw rollbackError
                }
                throw SystemProxyError.incompleteRestore(remaining: journal.records.count)
            } catch {
                throw SystemProxyError.incompleteRestore(remaining: journal.records.count)
            }
            if error is CancellationError {
                // 回滚已完成，保留原始取消语义给 AppState。
                throw error
            }
            throw mapFailure(error)
        }
    }

    func restore() throws -> SystemProxyRestoreResult {
        switch store.load() {
        case .missing:
            return .nothingToRestore
        case .corrupted:
            throw SystemProxyError.journalCorrupted
        case .unavailable(let error):
            throw SystemProxyError.journalUnavailable(error)
        case .journal(var journal):
            let count = journal.records.count
            do {
                try restoreRecords(&journal)
            } catch let error as SystemProxyError {
                throw error
            } catch let error as ProxyJournalError {
                throw SystemProxyError.journalCleanupFailed(error)
            } catch {
                throw SystemProxyError.incompleteRestore(remaining: journal.records.count)
            }
            return .restored(records: count)
        }
    }

    // MARK: - 租约与目标计算

    private func continueExistingLease(
        _ previous: ProxyJournal,
        configuration: SystemProxyConfiguration
    ) throws -> SystemProxyEnableResult {
        guard previous.phase == .applied, !previous.records.isEmpty else {
            throw SystemProxyError.recoveryRequired
        }
        for record in previous.records {
            let desired = configuration.desiredValues(for: record.group)
            guard record.expectedAfter.matchesDesired(desired, group: record.group) else {
                throw SystemProxyError.leaseActive
            }
        }

        let snapshot = try provider.readSnapshot()
        for record in previous.records {
            guard let service = snapshot.first(where: { $0.serviceID == record.serviceID }) else {
                // 服务已删或值已被第三方改动：必须先 restore，再带新确认重新启用。
                throw SystemProxyError.leaseActive
            }
            let current = service.groups[record.group] ?? .empty
            guard current.matches(record.expectedAfter, for: record.group) else {
                throw SystemProxyError.leaseActive
            }
        }
        // 同一配置的直接重连保留原租约，不吸收新增服务。
        return .alreadyEnabled
    }

    private func enabledTargets(
        in snapshot: [ProxyServiceSnapshot],
        configuration: SystemProxyConfiguration,
        restrictingTo allowedServiceIDs: Set<String>? = nil
    ) throws -> (serviceIDs: Set<String>, changes: [ProxyJournalRecord], conflicts: [SystemProxyConflict]) {
        var serviceIDs: Set<String> = []
        var changes: [ProxyJournalRecord] = []
        var conflicts: [SystemProxyConflict] = []

        for service in snapshot where service.isEnabled && !service.serviceID.isEmpty {
            if let allowedServiceIDs, !allowedServiceIDs.contains(service.serviceID) {
                continue
            }
            serviceIDs.insert(service.serviceID)
            var conflictedValues: [ProxyGroup: ProxyGroupValues] = [:]
            for group in ProxyGroup.allCases {
                let current = service.groups[group] ?? .empty
                let desired = configuration.desiredValues(for: group)
                if current.matchesDesired(desired, group: group) {
                    continue
                }
                guard service.supportsProxyProtocol else {
                    throw SystemProxyError.unsupportedService(service.serviceID)
                }
                changes.append(
                    ProxyJournalRecord(
                        serviceID: service.serviceID,
                        group: group,
                        before: current,
                        expectedAfter: desired
                    )
                )
                if current.conflicts(with: desired, group: group) {
                    conflictedValues[group] = current
                }
            }
            if !conflictedValues.isEmpty {
                conflicts.append(
                    SystemProxyConflict(
                        serviceID: service.serviceID,
                        serviceName: service.name,
                        beforeValues: conflictedValues
                    )
                )
            }
        }
        return (serviceIDs, changes, conflicts)
    }

    /// 当前冲突的每个组都必须与 UI 带回的探测值逐项相等，才允许替换。
    private func conflictsAreConfirmed(
        _ current: [SystemProxyConflict],
        by confirmed: [SystemProxyConflict]?
    ) -> Bool {
        guard let confirmed, !confirmed.isEmpty else { return false }
        var confirmedValues: [String: ProxyGroupValues] = [:]
        for conflict in confirmed {
            for group in conflict.groups {
                guard let value = conflict.beforeValues[group] else { return false }
                let key = "\(conflict.serviceID)/\(group.rawValue)"
                if let existing = confirmedValues[key], existing != value {
                    return false
                }
                confirmedValues[key] = value
            }
        }
        for conflict in current {
            for group in conflict.groups {
                guard let value = conflict.beforeValues[group],
                      confirmedValues["\(conflict.serviceID)/\(group.rawValue)"] == value else {
                    return false
                }
            }
        }
        return true
    }

    // MARK: - 恢复事务

    private enum ExpectedSide {
        case before
        case expectedAfter
    }

    private func recordsMatch(
        _ records: [ProxyJournalRecord],
        in snapshot: [ProxyServiceSnapshot],
        expected: ExpectedSide
    ) -> Bool {
        for record in records {
            guard let service = snapshot.first(where: { $0.serviceID == record.serviceID }) else {
                return false
            }
            let current = service.groups[record.group] ?? .empty
            let target = expected == .expectedAfter ? record.expectedAfter : record.before
            if !current.matches(target, for: record.group) {
                return false
            }
        }
        return true
    }

    private func restoreRecords(_ journal: inout ProxyJournal) throws {
        guard !journal.records.isEmpty else {
            try removeJournal()
            return
        }

        let snapshot: [ProxyServiceSnapshot]
        do {
            snapshot = try provider.readSnapshot()
        } catch {
            try? persist(&journal)
            throw SystemProxyError.incompleteRestore(remaining: journal.records.count)
        }

        var pending: [ProxyJournalRecord] = []
        for record in journal.records {
            guard let service = snapshot.first(where: { $0.serviceID == record.serviceID }) else {
                continue // 服务已删除，记录随服务消失。
            }
            let current = service.groups[record.group] ?? .empty
            if current.matches(record.expectedAfter, for: record.group) {
                pending.append(record)
            }
            // 等于 before：已恢复；其余：第三方已改，均放弃记录。
        }

        guard !pending.isEmpty else {
            journal.records = []
            try removeJournal()
            return
        }

        let session: any SystemProxyPreferencesSession
        do {
            session = try provider.openAuthorizedSession()
        } catch let error as SystemProxyError {
            journal.records = pending
            try? persist(&journal)
            throw error
        } catch {
            journal.records = pending
            try? persist(&journal)
            throw SystemProxyError.incompleteRestore(remaining: pending.count)
        }
        defer { session.close() }

        let remaining: [ProxyJournalRecord]
        do {
            try session.lock()
            try session.reload()
            let lockedSnapshot = try session.readSnapshot()
            var toWrite: [ProxyJournalRecord] = []
            for record in pending {
                guard let service = lockedSnapshot.first(where: { $0.serviceID == record.serviceID }) else {
                    continue // 已删除。
                }
                let current = service.groups[record.group] ?? .empty
                if current.matches(record.before, for: record.group) {
                    continue // 已恢复。
                }
                if current.matches(record.expectedAfter, for: record.group) {
                    toWrite.append(record)
                }
                // 其余：第三方改值，不动。
            }
            if toWrite.isEmpty {
                remaining = []
            } else {
                for record in toWrite {
                    try session.write(record.before, group: record.group, serviceID: record.serviceID)
                }
                try session.commit()
                try session.apply()
                try session.reload()
                let readback = try session.readSnapshot()
                remaining = toWrite.filter { record in
                    guard let service = readback.first(where: { $0.serviceID == record.serviceID }) else {
                        return false
                    }
                    let current = service.groups[record.group] ?? .empty
                    return !current.matches(record.before, for: record.group)
                }
            }
        } catch let error as SystemProxyError {
            journal.records = pending
            try? persist(&journal)
            throw error
        } catch {
            journal.records = pending
            try? persist(&journal)
            throw SystemProxyError.incompleteRestore(remaining: pending.count)
        }

        guard remaining.isEmpty else {
            journal.records = remaining
            try? persist(&journal)
            throw SystemProxyError.incompleteRestore(remaining: remaining.count)
        }
        journal.records = []
        try removeJournal()
    }

    private func persist(_ journal: inout ProxyJournal) throws {
        do {
            try store.save(journal)
        } catch let error as ProxyJournalError {
            throw SystemProxyError.journalCleanupFailed(error)
        }
    }

    private func removeJournal() throws {
        do {
            try store.removeJournal()
        } catch let error as ProxyJournalError {
            throw SystemProxyError.journalCleanupFailed(error)
        }
    }

    private func mapFailure(_ error: Error) -> SystemProxyError {
        if let error = error as? SystemProxyError {
            return error
        }
        if let error = error as? ProxyJournalError {
            return .journalUnavailable(error)
        }
        return .scFailure(0)
    }
}

// MARK: - 主线程入口

@MainActor
final class SystemProxyController: ObservableObject {
    @Published private(set) var status: SystemProxyStatus

    private let worker: SystemProxyWorker

    init(storageDirectory: URL) {
        let store = ProxyJournalStore(directory: storageDirectory)
        self.status = Self.initialStatus(for: store)
        self.worker = SystemProxyWorker(
            backend: SystemProxyBackend(
                provider: SystemProxySCPreferencesProvider(),
                journal: store
            )
        )
    }

    /// 测试用注入点；生产调用使用 `init(storageDirectory:)`。
    init(storageDirectory: URL, provider: any SystemProxyPreferencesProviding) {
        let store = ProxyJournalStore(directory: storageDirectory)
        self.status = Self.initialStatus(for: store)
        self.worker = SystemProxyWorker(
            backend: SystemProxyBackend(provider: provider, journal: store)
        )
    }

    func enable(
        httpPort: Int,
        socksPort: Int,
        bypass: String,
        confirmedConflicts: [SystemProxyConflict]? = nil
    ) async throws {
        // 记录仍待恢复时，不允许用新配置覆盖或宣称已启用。
        if status == .recoveryNeeded {
            throw SystemProxyError.recoveryRequired
        }
        let configuration = try SystemProxyConfiguration(
            httpPort: httpPort,
            socksPort: socksPort,
            bypass: bypass
        )
        do {
            _ = try await worker.enable(
                configuration,
                confirmedConflicts: confirmedConflicts
            )
            status = .active
        } catch {
            updateStatus(for: error, duringRestore: false)
            throw error
        }
    }

    func restore() async throws {
        do {
            _ = try await worker.restore()
            status = .inactive
        } catch {
            updateStatus(for: error, duringRestore: true)
            throw error
        }
    }

    private nonisolated static func initialStatus(for store: ProxyJournalStore) -> SystemProxyStatus {
        switch store.load() {
        case .journal:
            return .recoveryNeeded
        case .corrupted:
            return .unavailable(.journalCorrupted)
        case .unavailable:
            return .unavailable(.storageUnavailable)
        case .missing:
            return store.storageError == nil ? .inactive : .unavailable(.storageUnavailable)
        }
    }

    private func updateStatus(for error: Error, duringRestore: Bool) {
        guard let error = error as? SystemProxyError else { return }
        switch error {
        case .journalCorrupted:
            status = .unavailable(.journalCorrupted)
        case .journalUnavailable:
            status = .unavailable(.storageUnavailable)
        case .incompleteRestore, .journalCleanupFailed:
            status = .recoveryNeeded
        default:
            if duringRestore {
                status = .recoveryNeeded
            }
        }
    }
}

actor SystemProxyWorker {
    private let backend: SystemProxyBackend

    init(backend: SystemProxyBackend) {
        self.backend = backend
    }

    func enable(
        _ configuration: SystemProxyConfiguration,
        confirmedConflicts: [SystemProxyConflict]?
    ) throws -> SystemProxyEnableResult {
        try backend.enable(configuration, confirmedConflicts: confirmedConflicts)
    }

    func restore() throws -> SystemProxyRestoreResult {
        try backend.restore()
    }
}
