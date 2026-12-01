import Foundation
import Security

/// 凭据存储的窄接口。测试用内存替身，生产实现走系统钥匙串。
protocol KeychainStoring: AnyObject {
    func value(profileID: UUID, kind: KeychainStore.Kind) throws -> String?
    func set(_ value: String, profileID: UUID, kind: KeychainStore.Kind) throws
    func remove(profileID: UUID, kind: KeychainStore.Kind) throws
    func removeAll(profileID: UUID) throws
}

/// 把不能写进 profiles.json 的敏感字段隔离到钥匙串。
/// 条目的 service 表示应用身份，account 由配置 UUID 和字段种类组成。
final class KeychainStore: KeychainStoring {
    enum Kind: String, CaseIterable {
        case username = "username"
        case password = "password"
        case certPassword = "cert-password"
        case totpSecret = "totp-secret"
        case phoneNumber = "phone-number"
        case shadowsocksURL = "shadowsocks-url"
        case dialDirectProxy = "dial-direct-proxy"
        case extraArguments = "extra-arguments"
        case ssoLoginURL = "sso-login-url"

        /// 从配置里读出对应字段，用于写入钥匙串。
        func read(from profile: ConnectionProfile) -> String {
            switch self {
            case .username: profile.username
            case .password: profile.password
            case .certPassword: profile.certPassword
            case .totpSecret: profile.totpSecret
            case .phoneNumber: profile.phoneNumber
            case .shadowsocksURL: profile.proxy.shadowsocksURL
            case .dialDirectProxy: profile.proxy.dialDirectProxy
            case .extraArguments: profile.extraArguments
            case .ssoLoginURL: profile.ssoLoginURL
            }
        }

        /// 加载配置时把钥匙串值填回内存模型。空值表示旧版没有存这一项。
        func write(_ value: String, to profile: inout ConnectionProfile) {
            switch self {
            case .username: profile.username = value
            case .password: profile.password = value
            case .certPassword: profile.certPassword = value
            case .totpSecret: profile.totpSecret = value
            case .phoneNumber: profile.phoneNumber = value
            case .shadowsocksURL: profile.proxy.shadowsocksURL = value
            case .dialDirectProxy: profile.proxy.dialDirectProxy = value
            case .extraArguments: profile.extraArguments = value
            case .ssoLoginURL: profile.ssoLoginURL = value
            }
        }
    }

    enum KeychainError: LocalizedError {
        case unexpectedStatus(OSStatus, String)
        case invalidData

        var errorDescription: String? {
            switch self {
            case .unexpectedStatus(let status, let operation):
                "钥匙串\(operation)失败（状态 \(status)）。"
            case .invalidData:
                "钥匙串中的凭据不是有效的 UTF-8 文本。"
            }
        }
    }

    static let defaultService = (Bundle.main.bundleIdentifier ?? "com.github.chenx-dust.EZ4Connect") + ".credentials"

    let service: String

    init(service: String = KeychainStore.defaultService) {
        self.service = service
    }

    func value(profileID: UUID, kind: Kind) throws -> String? {
        var query = baseQuery(profileID: profileID, kind: kind)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            throw KeychainError.unexpectedStatus(status, "读取")
        }
        guard let data = item as? Data else {
            throw KeychainError.invalidData
        }
        guard let text = String(data: data, encoding: .utf8) else {
            throw KeychainError.invalidData
        }
        return text
    }

    func set(_ value: String, profileID: UUID, kind: Kind) throws {
        let data = Data(value.utf8)
        let query = baseQuery(profileID: profileID, kind: kind)
        let attributes: [String: Any] = [kSecValueData as String: data]
        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess {
            return
        }
        guard updateStatus == errSecItemNotFound else {
            throw KeychainError.unexpectedStatus(updateStatus, "更新")
        }

        var addQuery = query
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw KeychainError.unexpectedStatus(addStatus, "写入")
        }
    }

    func remove(profileID: UUID, kind: Kind) throws {
        let status = SecItemDelete(baseQuery(profileID: profileID, kind: kind) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainError.unexpectedStatus(status, "删除")
        }
    }

    func removeAll(profileID: UUID) throws {
        for kind in Kind.allCases {
            try remove(profileID: profileID, kind: kind)
        }
    }

    private func baseQuery(profileID: UUID, kind: Kind) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "\(profileID.uuidString.lowercased()).\(kind.rawValue)",
        ]
    }
}
