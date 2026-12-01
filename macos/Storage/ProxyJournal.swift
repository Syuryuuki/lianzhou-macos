import Darwin
import Foundation

/// 本 App 实际写过的代理组。未拥有的键（PAC、自动发现等）永远不进入记录。
enum ProxyGroup: String, Codable, CaseIterable, Hashable, Sendable {
    case http
    case https
    case socks
    case bypass
}

/// 组的持久化快照。`nil` 表示键不存在，空字符串或空数组表示存在但为空。
struct ProxyGroupValues: Codable, Equatable, Sendable {
    var enabled: Bool?
    var host: String?
    var port: Int?
    var bypassDomains: [String]?

    init(enabled: Bool? = nil, host: String? = nil, port: Int? = nil, bypassDomains: [String]? = nil) {
        self.enabled = enabled
        self.host = host
        self.port = port
        self.bypassDomains = bypassDomains
    }

    static let empty = ProxyGroupValues()

    static func endpoint(enabled: Bool, host: String, port: Int) -> ProxyGroupValues {
        ProxyGroupValues(enabled: enabled, host: host, port: port)
    }

    static func bypass(_ domains: [String]) -> ProxyGroupValues {
        ProxyGroupValues(bypassDomains: domains)
    }

    func matches(_ other: ProxyGroupValues, for group: ProxyGroup) -> Bool {
        switch group {
        case .http, .https, .socks:
            return enabled == other.enabled && host == other.host && port == other.port
        case .bypass:
            return bypassDomains == other.bypassDomains
        }
    }
}

enum ProxyJournalPhase: String, Codable, Sendable {
    case prepared
    case applied
}

struct ProxyJournalRecord: Codable, Equatable, Sendable {
    let serviceID: String
    let group: ProxyGroup
    let before: ProxyGroupValues
    let expectedAfter: ProxyGroupValues
}

struct ProxyJournal: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1

    var schemaVersion: Int
    var installID: String
    var leaseID: String
    var phase: ProxyJournalPhase
    var records: [ProxyJournalRecord]
}

enum ProxyJournalLoadResult: Equatable, Sendable {
    case missing
    case journal(ProxyJournal)
    case corrupted
    case unavailable(ProxyJournalError)
}

enum ProxyJournalError: LocalizedError, Equatable, Sendable {
    case directoryUnavailable(String)
    case installIDUnavailable(Int32)
    case encodeFailed
    case writeFailed(Int32)
    case renameFailed(Int32)
    case deleteFailed(Int32)

    var errorDescription: String? {
        switch self {
        case .directoryUnavailable(let detail):
            return "无法准备代理记录目录：\(detail)"
        case .installIDUnavailable:
            return "无法保存本机安装标识。"
        case .encodeFailed:
            return "代理记录格式无法编码。"
        case .writeFailed(let code):
            return "无法写入代理记录（错误码 \(code)）。"
        case .renameFailed(let code):
            return "无法原子替换代理记录（错误码 \(code)）。"
        case .deleteFailed(let code):
            return "无法删除代理记录（错误码 \(code)）。"
        }
    }
}

/// 私有、原子、可跨启动恢复的代理记录存储。
struct ProxyJournalStore: Sendable {
    static let journalFileName = "system-proxy-journal.json"
    static let installIDFileName = "system-proxy-install-id"

    let directory: URL
    let installID: String
    /// 目录或安装标识准备失败时保留原因；此时仍可读取已有 journal。
    let storageError: ProxyJournalError?

    init(directory: URL) {
        self.directory = directory
        do {
            try Self.prepareDirectory(directory)
            self.installID = try Self.loadOrCreateInstallID(in: directory)
            self.storageError = nil
        } catch let error as ProxyJournalError {
            self.installID = UUID().uuidString
            self.storageError = error
        } catch {
            self.installID = UUID().uuidString
            self.storageError = .directoryUnavailable(error.localizedDescription)
        }
    }

    var journalURL: URL {
        directory.appendingPathComponent(Self.journalFileName)
    }

    func load() -> ProxyJournalLoadResult {
        guard FileManager.default.fileExists(atPath: journalURL.path) else {
            return .missing
        }
        let data: Data
        do {
            data = try Data(contentsOf: journalURL)
        } catch {
            return .unavailable(.writeFailed(Int32((error as NSError).code)))
        }
        guard let journal = try? JSONDecoder().decode(ProxyJournal.self, from: data),
              journal.schemaVersion == ProxyJournal.currentSchemaVersion else {
            return .corrupted
        }
        return .journal(journal)
    }

    func save(_ journal: ProxyJournal) throws {
        guard journal.schemaVersion == ProxyJournal.currentSchemaVersion else {
            throw ProxyJournalError.encodeFailed
        }
        if let storageError {
            throw storageError
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data: Data
        do {
            data = try encoder.encode(journal)
        } catch {
            throw ProxyJournalError.encodeFailed
        }
        try Self.writeAtomically(data, to: journalURL)
    }

    func removeJournal() throws {
        let result = journalURL.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return unlink(path)
        }
        guard result == 0 || errno == ENOENT else {
            throw ProxyJournalError.deleteFailed(errno)
        }
    }

    // MARK: - 私有文件操作

    private static func prepareDirectory(_ directory: URL) throws {
        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory)
        if exists && !isDirectory.boolValue {
            throw ProxyJournalError.directoryUnavailable("路径不是目录")
        }
        if !exists {
            do {
                try FileManager.default.createDirectory(
                    at: directory,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
            } catch {
                throw ProxyJournalError.directoryUnavailable(error.localizedDescription)
            }
        }
        // 记录目录只允许当前用户访问；已有目录也收紧权限。
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
    }

    private static func loadOrCreateInstallID(in directory: URL) throws -> String {
        let url = directory.appendingPathComponent(installIDFileName)
        if let data = try? Data(contentsOf: url),
           let value = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !value.isEmpty {
            return value
        }
        let value = UUID().uuidString
        guard let data = value.data(using: .utf8) else {
            throw ProxyJournalError.installIDUnavailable(EINVAL)
        }
        do {
            try writeAtomically(data, to: url)
        } catch let error as ProxyJournalError {
            throw error
        } catch {
            throw ProxyJournalError.installIDUnavailable(EIO)
        }
        return value
    }

    private static func writeAtomically(_ data: Data, to url: URL) throws {
        let temporaryURL = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        var descriptor: Int32 = -1
        do {
            descriptor = temporaryURL.withUnsafeFileSystemRepresentation { path -> Int32 in
                guard let path else { return -1 }
                return open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
            }
            guard descriptor >= 0 else {
                throw ProxyJournalError.writeFailed(errno)
            }
            try data.withUnsafeBytes { buffer in
                guard let base = buffer.baseAddress else { return }
                var offset = 0
                while offset < buffer.count {
                    let written = Darwin.write(descriptor, base.advanced(by: offset), buffer.count - offset)
                    if written < 0 {
                        if errno == EINTR { continue }
                        throw ProxyJournalError.writeFailed(errno)
                    }
                    guard written > 0 else {
                        throw ProxyJournalError.writeFailed(EIO)
                    }
                    offset += written
                }
            }
            guard fsync(descriptor) == 0 else {
                throw ProxyJournalError.writeFailed(errno)
            }
            guard close(descriptor) == 0 else {
                descriptor = -1
                throw ProxyJournalError.writeFailed(errno)
            }
            descriptor = -1

            let renamed = temporaryURL.withUnsafeFileSystemRepresentation { from in
                url.withUnsafeFileSystemRepresentation { to -> Int32 in
                    guard let from, let to else { return -1 }
                    return rename(from, to)
                }
            }
            guard renamed == 0 else {
                throw ProxyJournalError.renameFailed(errno)
            }
        } catch {
            if descriptor >= 0 {
                _ = close(descriptor)
            }
            _ = temporaryURL.withUnsafeFileSystemRepresentation { path in
                path.map(unlink)
            }
            throw error
        }
        fsyncDirectory(url.deletingLastPathComponent())
    }

    private static func fsyncDirectory(_ directory: URL) {
        let descriptor = directory.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        }
        guard descriptor >= 0 else { return }
        _ = fsync(descriptor)
        _ = close(descriptor)
    }
}
