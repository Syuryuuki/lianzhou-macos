import Darwin
import Foundation
import SystemConfiguration

/// One network service as reported by SystemConfiguration.
struct NetworkServiceState: Equatable, Sendable {
    var serviceID = ""
    var interfaceName = ""
    var physical = false
    var linkActive = false
    var ipv4Addresses: [String] = []
    var ipv6Addresses: [String] = []
    var ipv4Router = ""
    var ipv6Router = ""
}

struct PhysicalNetworkPath: Equatable, Sendable {
    var interfaceName = ""
    var addresses: [String] = []
    var router = ""
}

struct PhysicalNetworkSnapshot: Equatable, Sendable {
    var ipv4 = PhysicalNetworkPath()
    var ipv6 = PhysicalNetworkPath()

    var isAvailable: Bool {
        !ipv4.interfaceName.isEmpty || !ipv6.interfaceName.isEmpty
    }

    /// Selects the physical egress for each address family, mirroring
    /// `core/physicalnetworksnapshot.cpp`.
    static func fromServices(
        _ services: [NetworkServiceState],
        serviceOrder: [String],
        primaryIPv4Interface: String,
        primaryIPv6Interface: String,
        previous: PhysicalNetworkSnapshot = PhysicalNetworkSnapshot()
    ) -> PhysicalNetworkSnapshot {
        PhysicalNetworkSnapshot(
            ipv4: selectPath(
                services, serviceOrder: serviceOrder, primaryInterface: primaryIPv4Interface,
                previous: previous.ipv4, ipv6: false
            ),
            ipv6: selectPath(
                services, serviceOrder: serviceOrder, primaryInterface: primaryIPv6Interface,
                previous: previous.ipv6, ipv6: true
            )
        )
    }

    private static let virtualPrefixes = [
        "lo", "utun", "tun", "tap", "bridge", "awdl", "llw", "ap",
        "vmenet", "vmnet", "feth", "gif", "stf", "ipsec", "ppp",
    ]

    private static func selectPath(
        _ services: [NetworkServiceState],
        serviceOrder: [String],
        primaryInterface: String,
        previous: PhysicalNetworkPath,
        ipv6: Bool
    ) -> PhysicalNetworkPath {
        struct Candidate {
            let serviceID: String
            let path: PhysicalNetworkPath
        }

        var candidates: [Candidate] = []
        for service in services {
            // The platform decides which interfaces are physical; tunnels and
            // system-created helper interfaces are excluded here as well.
            guard service.physical, service.linkActive, !service.interfaceName.isEmpty,
                  !virtualPrefixes.contains(where: { service.interfaceName.hasPrefix($0) }) else {
                continue
            }
            var path = PhysicalNetworkPath()
            path.interfaceName = service.interfaceName
            path.router = normalizedAddress(
                ipv6 ? service.ipv6Router : service.ipv4Router, ipv6: ipv6, router: true
            ) ?? ""
            var addresses: [String] = []
            for value in ipv6 ? service.ipv6Addresses : service.ipv4Addresses {
                if let address = normalizedAddress(value, ipv6: ipv6, router: false) {
                    addresses.append(address)
                }
            }
            path.addresses = Array(Set(addresses)).sorted()
            guard !path.addresses.isEmpty, !path.router.isEmpty else { continue }
            candidates.append(Candidate(serviceID: service.serviceID, path: path))
        }

        candidates.sort { left, right in
            let leftRank = serviceOrder.firstIndex(of: left.serviceID) ?? serviceOrder.count
            let rightRank = serviceOrder.firstIndex(of: right.serviceID) ?? serviceOrder.count
            return leftRank == rightRank ? left.serviceID < right.serviceID : leftRank < rightRank
        }
        if let primary = candidates.first(where: { $0.path.interfaceName == primaryInterface }) {
            return primary.path
        }
        // The global primary route may be taken over by utun; keep a usable
        // physical egress if one was already selected.
        if let prior = candidates.first(where: { $0.path.interfaceName == previous.interfaceName }) {
            return prior.path
        }
        return candidates.first?.path ?? PhysicalNetworkPath()
    }

    private static func normalizedAddress(_ value: String, ipv6: Bool, router: Bool) -> String? {
        let address = value.split(separator: "%", maxSplits: 1, omittingEmptySubsequences: false)
            .first.map(String.init) ?? value
        guard !address.isEmpty else { return nil }

        if ipv6 {
            var bytes = in6_addr()
            guard address.withCString({ inet_pton(AF_INET6, $0, &bytes) }) == 1 else { return nil }
            let raw = withUnsafeBytes(of: &bytes) { Array($0) }
            guard raw.count == 16,
                  !raw.allSatisfy({ $0 == 0 }), // ::
                  !(raw[0..<15].allSatisfy({ $0 == 0 }) && raw[15] == 1), // ::1
                  raw[0] != 0xff, // ff00::/8
                  !(!router && raw[0] == 0xfe && (raw[1] & 0xc0) == 0x80) else { return nil } // fe80::/10
            var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            guard inet_ntop(AF_INET6, &bytes, &buffer, socklen_t(INET6_ADDRSTRLEN)) != nil else { return nil }
            return string(from: buffer)
        }

        var bytes = in_addr()
        guard address.withCString({ inet_pton(AF_INET, $0, &bytes) }) == 1 else { return nil }
        let host = UInt32(bigEndian: bytes.s_addr)
        guard host != 0,
              host & 0xff00_0000 != 0x7f00_0000, // 127.0.0.0/8
              host & 0xf000_0000 != 0xe000_0000, // 224.0.0.0/4
              router || host & 0xffff_0000 != 0xa9fe_0000 else { return nil } // 169.254.0.0/16
        var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard inet_ntop(AF_INET, &bytes, &buffer, socklen_t(INET_ADDRSTRLEN)) != nil else { return nil }
        return string(from: buffer)
    }

    private static func string(from buffer: [CChar]) -> String {
        String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}

/// Abstraction over the platform monitor so tests can drive snapshots by hand.
@MainActor
protocol NetworkChangeMonitor: AnyObject {
    var onNetworkChanged: (@MainActor () -> Void)? { get set }

    func start() -> Bool
    func stop()
    func currentSnapshot() -> PhysicalNetworkSnapshot
}

/// Port of `MacNetworkChangeMonitor`: subscribes to SystemConfiguration and
/// reads the physical path only, without polling the network.
@MainActor
final class SystemNetworkChangeMonitor: NetworkChangeMonitor {
    var onNetworkChanged: (@MainActor () -> Void)?

    private var store: SCDynamicStore?
    private var lastSnapshot = PhysicalNetworkSnapshot()

    func start() -> Bool {
        guard store == nil else { return true }

        var context = SCDynamicStoreContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )
        guard let store = SCDynamicStoreCreate(
            nil,
            "EZ4Connect Network Switch" as CFString,
            { _, _, info in
                guard let info else { return }
                let monitor = Unmanaged<SystemNetworkChangeMonitor>.fromOpaque(info).takeUnretainedValue()
                MainActor.assumeIsolated {
                    monitor.onNetworkChanged?()
                }
            },
            &context
        ) else {
            return false
        }

        let subscribed = SCDynamicStoreSetNotificationKeys(
            store, Self.queryKeys(), Self.queryPatterns()
        )
        guard subscribed, SCDynamicStoreSetDispatchQueue(store, DispatchQueue.main) else {
            SCDynamicStoreSetNotificationKeys(store, nil, nil)
            return false
        }
        self.store = store
        return true
    }

    func stop() {
        guard let store else { return }
        SCDynamicStoreSetDispatchQueue(store, nil)
        SCDynamicStoreSetNotificationKeys(store, nil, nil)
        self.store = nil
        lastSnapshot = PhysicalNetworkSnapshot()
    }

    func currentSnapshot() -> PhysicalNetworkSnapshot {
        guard let store else { return PhysicalNetworkSnapshot() }
        let keys = Self.queryKeys()
        let patterns = Self.queryPatterns()
        guard let data = SCDynamicStoreCopyMultiple(store, keys, patterns) as NSDictionary? else {
            return PhysicalNetworkSnapshot()
        }

        let physical = Self.physicalInterfaces()
        var serviceIDs = Set<String>()
        for case let key as String in data.keyEnumerator() where key.hasPrefix("State:/Network/Service/") {
            let components = key.split(separator: "/", omittingEmptySubsequences: false)
            if components.count > 3 {
                serviceIDs.insert(String(components[3]))
            }
        }

        var services: [NetworkServiceState] = []
        for serviceID in serviceIDs {
            let prefix = "State:/Network/Service/\(serviceID)/"
            let ipv4 = Self.dictionaryValue(data, prefix + "IPv4")
            let ipv6 = Self.dictionaryValue(data, prefix + "IPv6")
            var service = NetworkServiceState()
            service.serviceID = serviceID
            service.interfaceName = Self.stringValue(ipv4, key: kSCPropInterfaceName)
            if service.interfaceName.isEmpty {
                service.interfaceName = Self.stringValue(ipv6, key: kSCPropInterfaceName)
            }
            service.physical = physical.contains(service.interfaceName)
            guard service.physical else { continue }

            let interfacePrefix = "State:/Network/Interface/\(service.interfaceName)/"
            let link = Self.dictionaryValue(data, interfacePrefix + "Link")
            let linkActive = link?[kSCPropNetLinkActive as String] as? NSNumber
            let linkDetaching = link?[kSCPropNetLinkDetaching as String] as? NSNumber
            service.linkActive = linkActive?.boolValue != false && linkDetaching?.boolValue != true
            service.ipv4Addresses = Self.stringsValue(
                Self.dictionaryValue(data, interfacePrefix + "IPv4"), key: kSCPropNetIPv4Addresses
            )
            service.ipv6Addresses = Self.ipv6Addresses(
                Self.dictionaryValue(data, interfacePrefix + "IPv6")
            )
            service.ipv4Router = Self.stringValue(ipv4, key: kSCPropNetIPv4Router)
            service.ipv6Router = Self.stringValue(ipv6, key: kSCPropNetIPv6Router)
            services.append(service)
        }

        let serviceOrder = Self.stringsValue(
            Self.dictionaryValue(data, "Setup:/Network/Global/IPv4"), key: kSCPropNetServiceOrder
        )
        lastSnapshot = PhysicalNetworkSnapshot.fromServices(
            services,
            serviceOrder: serviceOrder,
            primaryIPv4Interface: Self.stringValue(
                Self.dictionaryValue(data, "State:/Network/Global/IPv4"), key: "PrimaryInterface" as CFString
            ),
            primaryIPv6Interface: Self.stringValue(
                Self.dictionaryValue(data, "State:/Network/Global/IPv6"), key: "PrimaryInterface" as CFString
            ),
            previous: lastSnapshot
        )
        return lastSnapshot
    }

    private static func queryKeys() -> CFArray {
        [
            "State:/Network/Global/IPv4",
            "State:/Network/Global/IPv6",
            "Setup:/Network/Global/IPv4",
        ] as CFArray
    }

    private static func queryPatterns() -> CFArray {
        [
            "^State:/Network/Interface/[^/]+/(IPv4|IPv6|Link)$",
            "^State:/Network/Service/[^/]+/IPv[46]$",
        ] as CFArray
    }

    private static func dictionaryValue(_ dictionary: NSDictionary, _ key: String) -> NSDictionary? {
        dictionary[key] as? NSDictionary
    }

    private static func stringValue(_ dictionary: NSDictionary?, key: CFString) -> String {
        dictionary?[key as String] as? String ?? ""
    }

    private static func stringsValue(_ dictionary: NSDictionary?, key: CFString) -> [String] {
        guard let array = dictionary?[key as String] as? [Any] else { return [] }
        return array.compactMap { $0 as? String }
    }

    private static func ipv6Addresses(_ dictionary: NSDictionary?) -> [String] {
        var addresses = stringsValue(dictionary, key: kSCPropNetIPv6Addresses)
        guard let flags = dictionary?[kSCPropNetIPv6Flags as String] as? [Any] else {
            return addresses
        }
        let unusable = Int32(IN6_IFF_TENTATIVE | IN6_IFF_DUPLICATED | IN6_IFF_DETACHED)
        for index in addresses.indices.reversed() {
            var bits: Int32 = 0
            if index < flags.count, let number = flags[index] as? NSNumber {
                let value = number.int32Value
                bits = value
            }
            if bits & unusable != 0 {
                addresses.remove(at: index)
            }
        }
        return addresses
    }

    private static func physicalInterfaces() -> Set<String> {
        var result = Set<String>()
        guard let interfaces = SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] else {
            return result
        }
        let physicalTypes = [
            kSCNetworkInterfaceTypeEthernet,
            kSCNetworkInterfaceTypeIEEE80211,
            kSCNetworkInterfaceTypeWWAN,
            kSCNetworkInterfaceTypeFireWire,
        ] as [CFString]
        for interface in interfaces {
            guard let type = SCNetworkInterfaceGetInterfaceType(interface),
                  let name = SCNetworkInterfaceGetBSDName(interface) else { continue }
            if physicalTypes.contains(where: { CFEqual(type, $0) }) {
                result.insert(name as String)
            }
        }
        return result
    }
}
