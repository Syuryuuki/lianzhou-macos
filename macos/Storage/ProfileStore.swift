import Combine
import Darwin
import Foundation

/// 列表页只需要这几个字段；敏感配置在 load 时按需从钥匙串恢复。
struct SavedProfile: Identifiable, Equatable {
    let id: UUID
    var name: String
    let vpnProtocol: VPNProtocol
    var rememberCredentials: Bool
    /// 旧版来源标识，仅用于重复导入时跳过同一份配置。
    let legacyID: String?
    let legacySource: String?

    init(
        id: UUID,
        name: String,
        vpnProtocol: VPNProtocol,
        rememberCredentials: Bool,
        legacyID: String? = nil,
        legacySource: String? = nil
    ) {
        self.id = id
        self.name = name
        self.vpnProtocol = vpnProtocol
        self.rememberCredentials = rememberCredentials
        self.legacyID = legacyID
        self.legacySource = legacySource
    }
}

/// 新版本的唯一配置存储。索引原子写入，JSON 不含凭据；
/// 索引损坏时只报告错误并禁止写入，不静默重建。
@MainActor
final class ProfileStore: ObservableObject {
    let directory: URL

    @Published private(set) var profiles: [SavedProfile] = []
    @Published private(set) var activeID: UUID?
    @Published private(set) var silentStart = false
    @Published private(set) var lastError: String?
    @Published private(set) var lastImportWarnings: [String] = []
    @Published private(set) var automaticUpdateChecksEnabled = false

    enum StoreError: LocalizedError, Equatable {
        case storageUnavailable(String)
        case indexUnavailable(String)
        case unsupportedSchema(Int)
        case invalidName
        case duplicateName(String)
        case profileNotFound(UUID)
        case importConflict(String)
        case unsafeDeviceData(String)
        case rollbackFailed(String)

        var errorDescription: String? {
            switch self {
            case .storageUnavailable(let reason):
                "配置目录不可用：\(reason)"
            case .indexUnavailable(let reason):
                "配置索引不可用，已拒绝写入：\(reason)"
            case .unsupportedSchema(let version):
                "配置索引版本 \(version) 不受支持，已保留原文件未改动。"
            case .invalidName:
                "配置名称不能为空。"
            case .duplicateName(let name):
                "已存在同名配置“\(name)”，请另存为其他名称或跳过。"
            case .profileNotFound(let id):
                "找不到配置 \(id.uuidString)。"
            case .importConflict(let name):
                "导入项与现有配置重名“\(name)”，请先重命名或跳过该项。"
            case .unsafeDeviceData(let detail):
                "设备授信数据不可用：\(detail)"
            case .rollbackFailed(let detail):
                "写入失败且回滚不完整：\(detail)"
            }
        }
    }

    private struct StoredProfile: Codable {
        var id: UUID
        var name: String
        var rememberCredentials: Bool
        var legacyID: String?
        var legacySource: String?
        var profile: ConnectionProfile
    }

    private struct NativeIndex: Codable {
        var schemaVersion = 1
        var installID: UUID
        var activeID: UUID?
        var silentStart = false
        var profiles: [StoredProfile] = []
        /// 旧索引没有这个字段；nil 表示尚未迁移，false/true 表示已有明确选择。
        /// 保持 schemaVersion 不变，旧版本应用仍能读取并忽略此字段。
        var automaticUpdateChecksEnabled: Bool? = nil
    }

    private let keychain: any KeychainStoring
    private let indexURL: URL
    private let profilesDirectory: URL
    private let diagnosticsDirectory: URL
    private var index: NativeIndex
    private var indexExistedAtLoad = false
    private var isWriteBlocked = false

    init(
        directory: URL? = nil,
        keychain: any KeychainStoring = KeychainStore()
    ) {
        let resolvedDirectory = Self.resolveDirectory(directory)
        self.directory = resolvedDirectory
        self.keychain = keychain
        indexURL = resolvedDirectory.appendingPathComponent("profiles.json", isDirectory: false)
        profilesDirectory = resolvedDirectory.appendingPathComponent("Profiles", isDirectory: true)
        diagnosticsDirectory = resolvedDirectory.appendingPathComponent("Diagnostics", isDirectory: true)
        index = NativeIndex(installID: UUID())

        do {
            try Self.preparePrivateDirectory(resolvedDirectory)
            try Self.preparePrivateDirectory(profilesDirectory)
            if FileManager.default.fileExists(atPath: indexURL.path) {
                indexExistedAtLoad = true
                do {
                    let data = try Data(contentsOf: indexURL)
                    let decoded = try JSONDecoder().decode(NativeIndex.self, from: data)
                    guard decoded.schemaVersion == 1 else {
                        throw StoreError.unsupportedSchema(decoded.schemaVersion)
                    }
                    index = decoded
                } catch {
                    throw StoreError.indexUnavailable(Self.describe(error))
                }
            }
            applyPublishedState()
        } catch {
            isWriteBlocked = true
            lastError = Self.describe(error)
        }
    }

    // MARK: - 读取与保存

    /// 读取配置并按“记住凭据”从钥匙串补回被 Codable 排除的字段。
    func load(_ id: UUID) throws -> ConnectionProfile {
        lastError = nil
        do {
            guard let stored = index.profiles.first(where: { $0.id == id }) else {
                throw StoreError.profileNotFound(id)
            }
            var profile = stored.profile
            // 内存里的索引副本不保留凭据，行为与重启后一致；再按选择从钥匙串补回。
            for kind in KeychainStore.Kind.allCases {
                kind.write("", to: &profile)
            }
            if stored.rememberCredentials {
                for kind in KeychainStore.Kind.allCases {
                    if let value = try keychain.value(profileID: id, kind: kind) {
                        kind.write(value, to: &profile)
                    }
                }
            }
            // aTrust 首登会写 client-data.json，先把私有目录和稳定路径准备好。
            return try attachRuntimePaths(profile, id: id)
        } catch {
            lastError = Self.describe(error)
            throw error
        }
    }

    /// 保存后可直接用当前草稿拼上运行路径，避免为了本次未记住的凭据再读一次钥匙串。
    /// id 必须是已经存在的配置；目录会按 0700 准备，符号链接会被拒绝。
    func withRuntimePaths(
        _ profile: ConnectionProfile,
        for id: UUID
    ) throws -> ConnectionProfile {
        lastError = nil
        do {
            guard index.profiles.contains(where: { $0.id == id }) else {
                throw StoreError.profileNotFound(id)
            }
            return try attachRuntimePaths(profile, id: id)
        } catch {
            lastError = Self.describe(error)
            throw error
        }
    }

    /// 新建或更新配置。先写钥匙串，成功后才原子替换索引；任一步失败都恢复旧值。
    func save(
        _ profile: ConnectionProfile,
        name: String,
        id: UUID? = nil,
        rememberCredentials: Bool = false,
        makeActive: Bool = false,
        deviceDataSource: URL? = nil
    ) throws -> UUID {
        lastError = nil
        do {
            try ensureWritable()
            let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedName.isEmpty else { throw StoreError.invalidName }

            guard let id else {
                return try insertNewProfile(
                    profile,
                    name: trimmedName,
                    id: UUID(),
                    rememberCredentials: rememberCredentials,
                    makeActive: makeActive,
                    deviceDataSource: deviceDataSource
                )
            }
            // 设备数据只在新建时随草稿带入；更新现有配置不替换其已复制数据。
            guard let existingPosition = index.profiles.firstIndex(where: { $0.id == id }) else {
                throw StoreError.profileNotFound(id)
            }
            guard !index.profiles.contains(where: {
                $0.id != id && Self.normalizeName($0.name) == Self.normalizeName(trimmedName)
            }) else {
                throw StoreError.duplicateName(trimmedName)
            }

            var stored = index.profiles[existingPosition]
            stored.name = trimmedName
            stored.rememberCredentials = rememberCredentials
            stored.profile = Self.sanitizedForIndex(profile)

            var updatedIndex = index
            updatedIndex.profiles[existingPosition] = stored
            if makeActive {
                updatedIndex.activeID = id
            }
            let previousSecrets = try snapshotSecrets(profileID: id)
            do {
                try applySecrets(from: profile, remember: rememberCredentials, profileID: id)
                try writeIndex(updatedIndex)
            } catch {
                try rollBackSecrets(previousSecrets, profileID: id, originalError: error)
            }
            index = updatedIndex
            applyPublishedState()
            return id
        } catch {
            lastError = Self.describe(error)
            throw error
        }
    }

    func select(_ id: UUID) throws {
        lastError = nil
        do {
            try ensureWritable()
            guard index.profiles.contains(where: { $0.id == id }) else {
                throw StoreError.profileNotFound(id)
            }
            guard index.activeID != id else { return }
            var updatedIndex = index
            updatedIndex.activeID = id
            try writeIndex(updatedIndex)
            index = updatedIndex
            applyPublishedState()
        } catch {
            lastError = Self.describe(error)
            throw error
        }
    }

    func remove(_ id: UUID) throws {
        lastError = nil
        do {
            try ensureWritable()
            guard let position = index.profiles.firstIndex(where: { $0.id == id }) else {
                throw StoreError.profileNotFound(id)
            }
            var updatedIndex = index
            updatedIndex.profiles.remove(at: position)
            if updatedIndex.activeID == id
                || !updatedIndex.profiles.contains(where: { $0.id == updatedIndex.activeID }) {
                updatedIndex.activeID = updatedIndex.profiles.first?.id
            }

            let previousSecrets = try snapshotSecrets(profileID: id)
            do {
                try keychain.removeAll(profileID: id)
                try writeIndex(updatedIndex)
            } catch {
                try rollBackSecrets(previousSecrets, profileID: id, originalError: error)
            }
            index = updatedIndex
            applyPublishedState()
            try? FileManager.default.removeItem(at: profileDirectory(id))
        } catch {
            lastError = Self.describe(error)
            throw error
        }
    }

    func setSilentStart(_ value: Bool) throws {
        lastError = nil
        do {
            try ensureWritable()
            guard index.silentStart != value else { return }
            var updatedIndex = index
            updatedIndex.silentStart = value
            try writeIndex(updatedIndex)
            index = updatedIndex
            applyPublishedState()
        } catch {
            lastError = Self.describe(error)
            throw error
        }
    }

    /// 旧索引只继承一次原活动配置的开关；没有活动配置或存储不可用时保持关闭。
    func initializeAutomaticUpdateChecks(defaultForNewInstall: Bool) throws {
        guard !isWriteBlocked, index.automaticUpdateChecksEnabled == nil else { return }
        let active = index.activeID.flatMap { id in index.profiles.first { $0.id == id } }
        let enabled = indexExistedAtLoad ? (active?.profile.checkUpdatesOnLaunch ?? false) : defaultForNewInstall
        try setAutomaticUpdateChecksEnabled(enabled)
    }

    func setAutomaticUpdateChecksEnabled(_ value: Bool) throws {
        lastError = nil
        do {
            try ensureWritable()
            guard index.automaticUpdateChecksEnabled != value else { return }
            var updatedIndex = index
            updatedIndex.automaticUpdateChecksEnabled = value
            try writeIndex(updatedIndex)
            index = updatedIndex
            applyPublishedState()
        } catch {
            lastError = Self.describe(error)
            throw error
        }
    }

    /// 主窗口快速开关：只改索引里该配置的单个布尔值，其他字段、活动配置、钥匙串和设备数据都不动。
    func setConnectionOption(
        _ keyPath: WritableKeyPath<ConnectionProfile, Bool>,
        value: Bool,
        id: UUID
    ) throws {
        lastError = nil
        do {
            try ensureWritable()
            guard let position = index.profiles.firstIndex(where: { $0.id == id }) else {
                throw StoreError.profileNotFound(id)
            }
            guard index.profiles[position].profile[keyPath: keyPath] != value else { return }
            var updatedIndex = index
            updatedIndex.profiles[position].profile[keyPath: keyPath] = value
            try writeIndex(updatedIndex)
            index = updatedIndex
            applyPublishedState()
        } catch {
            lastError = Self.describe(error)
            throw error
        }
    }

    // MARK: - 旧配置导入

    func previewImport(
        _ url: URL,
        deviceDataRoot: URL? = nil
    ) throws -> LegacyINIImporter.Preview {
        lastError = nil
        do {
            return try LegacyINIImporter.preview(url: url, deviceDataRoot: deviceDataRoot)
        } catch {
            lastError = Self.describe(error)
            throw error
        }
    }

    func previewOverride(
        arguments: [String] = CommandLine.arguments
    ) throws -> LegacyINIImporter.Preview? {
        lastError = nil
        do {
            return try LegacyINIImporter.previewOverride(arguments: arguments)
        } catch {
            lastError = Self.describe(error)
            throw error
        }
    }

    /// 整批导入：新配置和钥匙串条目先准备，索引最后原子替换。
    /// 失败时删除本批钥匙串和已复制的设备数据，旧 INI 与现有配置不动。
    func importLegacy(
        _ preview: LegacyINIImporter.Preview,
        rememberCredentials: Bool,
        copyDeviceData: Bool
    ) throws {
        lastError = nil
        lastImportWarnings = []
        do {
            try ensureWritable()
            let source = preview.sourceURL.standardizedFileURL.path
            let newEntries = preview.entries.filter { entry in
                !index.profiles.contains {
                    $0.legacyID == entry.legacyID && $0.legacySource == source
                }
            }
            if newEntries.isEmpty {
                lastImportWarnings = preview.warnings + preview.entries.flatMap(\.warnings)
                if !preview.entries.isEmpty {
                    lastImportWarnings.append("这些配置已导入过，本次未重复创建。")
                }
                return
            }

            var usedNames = Set(index.profiles.map { Self.normalizeName($0.name) })
            for entry in newEntries {
                let normalized = Self.normalizeName(entry.name)
                guard !usedNames.contains(normalized) else {
                    throw StoreError.importConflict(entry.name)
                }
                usedNames.insert(normalized)
            }

            let prepared = newEntries.map { entry -> (
                entry: LegacyINIImporter.Preview.Entry,
                id: UUID,
                stored: StoredProfile,
                secretsProfile: ConnectionProfile
            ) in
                let id = UUID()
                var profile = entry.profile
                // 安全默认值：导入不自动连接、不自动改系统代理、不把凭据放进 argv。
                profile.connectOnLaunch = false
                profile.autoSystemProxy = false
                profile.credentialsAsArguments = false
                let stored = StoredProfile(
                    id: id,
                    name: entry.name,
                    rememberCredentials: rememberCredentials,
                    legacyID: entry.legacyID,
                    legacySource: source,
                    profile: Self.sanitizedForIndex(profile)
                )
                return (entry, id, stored, profile)
            }

            var snapshots: [UUID: [KeychainStore.Kind: String]] = [:]
            for item in prepared {
                snapshots[item.id] = try snapshotSecrets(profileID: item.id)
            }

            var copiedDirectories: [URL] = []
            var copyWarnings: [String] = []
            if copyDeviceData {
                for item in prepared {
                    guard let sourceURL = item.entry.clientDataURL else { continue }
                    let destination = profileDirectory(item.id)
                    do {
                        try Self.preparePrivateDirectory(destination)
                        let dataURL = destination.appendingPathComponent("client-data.json", isDirectory: false)
                        // 不跟随符号链接、不继承原文件权限；失败只影响这一份设备数据。
                        try Self.copyOrdinaryFile(from: sourceURL, to: dataURL)
                        copiedDirectories.append(destination)
                    } catch {
                        try? FileManager.default.removeItem(at: destination)
                        copyWarnings.append(
                            "配置“\(item.entry.name)”的设备授信数据复制失败，请重新认证：\(Self.describe(error))"
                        )
                    }
                }
            }

            var updatedIndex = index
            updatedIndex.profiles.append(contentsOf: prepared.map(\.stored))
            if updatedIndex.activeID == nil
                || !updatedIndex.profiles.contains(where: { $0.id == updatedIndex.activeID }) {
                if let activeLegacyID = preview.activeLegacyID,
                   let match = updatedIndex.profiles.first(where: {
                       $0.legacyID == activeLegacyID && $0.legacySource == source
                   }) {
                    updatedIndex.activeID = match.id
                } else {
                    updatedIndex.activeID = updatedIndex.profiles.first?.id
                }
            }
            if let silentStart = preview.silentStart {
                updatedIndex.silentStart = silentStart
            }

            do {
                for item in prepared {
                    try applySecrets(
                        from: item.secretsProfile,
                        remember: rememberCredentials,
                        profileID: item.id
                    )
                }
                try writeIndex(updatedIndex)
            } catch {
                var rollbackErrors: [String] = []
                for item in prepared {
                    do {
                        try restoreSecrets(snapshots[item.id] ?? [:], profileID: item.id)
                    } catch {
                        rollbackErrors.append(Self.describe(error))
                    }
                }
                for directory in copiedDirectories {
                    try? FileManager.default.removeItem(at: directory)
                }
                if !rollbackErrors.isEmpty {
                    throw StoreError.rollbackFailed(
                        "\(Self.describe(error))；\(rollbackErrors.joined(separator: "；"))"
                    )
                }
                throw error
            }

            index = updatedIndex
            applyPublishedState()
            lastImportWarnings = preview.warnings
                + newEntries.flatMap(\.warnings)
                + copyWarnings
        } catch {
            lastError = Self.describe(error)
            throw error
        }
    }

    // MARK: - 写入与回滚

    private func insertNewProfile(
        _ profile: ConnectionProfile,
        name: String,
        id: UUID,
        rememberCredentials: Bool,
        makeActive: Bool,
        deviceDataSource: URL?
    ) throws -> UUID {
        guard !index.profiles.contains(where: {
            Self.normalizeName($0.name) == Self.normalizeName(name)
        }) else {
            throw StoreError.duplicateName(name)
        }
        let stored = StoredProfile(
            id: id,
            name: name,
            rememberCredentials: rememberCredentials,
            legacyID: nil,
            legacySource: nil,
            profile: Self.sanitizedForIndex(profile)
        )
        var updatedIndex = index
        updatedIndex.profiles.append(stored)
        if makeActive
            || updatedIndex.activeID == nil
            || !updatedIndex.profiles.contains(where: { $0.id == updatedIndex.activeID }) {
            updatedIndex.activeID = id
        }

        let profileDirectory = profileDirectory(id)
        var preparedDeviceDirectory = false
        do {
            if let deviceDataSource {
                // 新配置先准备私有目录并复制草稿设备数据；失败时明确抛出，源文件保持不变。
                try Self.preparePrivateDirectory(profileDirectory)
                preparedDeviceDirectory = true
                try Self.copyOrdinaryFile(
                    from: deviceDataSource,
                    to: profileDirectory.appendingPathComponent("client-data.json", isDirectory: false)
                )
            }

            let previousSecrets = try snapshotSecrets(profileID: id)
            do {
                try applySecrets(from: profile, remember: rememberCredentials, profileID: id)
                try writeIndex(updatedIndex)
            } catch {
                try rollBackSecrets(previousSecrets, profileID: id, originalError: error)
            }
        } catch {
            if preparedDeviceDirectory {
                try? FileManager.default.removeItem(at: profileDirectory)
            }
            throw error
        }

        index = updatedIndex
        applyPublishedState()
        return id
    }

    private func writeIndex(_ newIndex: NativeIndex) throws {
        try ensureWritable()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        let data = try encoder.encode(newIndex)
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try data.write(to: indexURL, options: [.atomic])
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: indexURL.path
        )
    }

    private func ensureWritable() throws {
        guard !isWriteBlocked else {
            throw StoreError.indexUnavailable(lastError ?? "配置索引读取失败。")
        }
    }

    private func applySecrets(
        from profile: ConnectionProfile,
        remember: Bool,
        profileID: UUID
    ) throws {
        for kind in KeychainStore.Kind.allCases {
            let value = remember ? kind.read(from: profile) : ""
            if value.isEmpty {
                try keychain.remove(profileID: profileID, kind: kind)
            } else {
                try keychain.set(value, profileID: profileID, kind: kind)
            }
        }
    }

    private func snapshotSecrets(profileID: UUID) throws -> [KeychainStore.Kind: String] {
        var snapshot: [KeychainStore.Kind: String] = [:]
        for kind in KeychainStore.Kind.allCases {
            if let value = try keychain.value(profileID: profileID, kind: kind) {
                snapshot[kind] = value
            }
        }
        return snapshot
    }

    private func restoreSecrets(_ snapshot: [KeychainStore.Kind: String], profileID: UUID) throws {
        for kind in KeychainStore.Kind.allCases {
            if let value = snapshot[kind] {
                try keychain.set(value, profileID: profileID, kind: kind)
            } else {
                try keychain.remove(profileID: profileID, kind: kind)
            }
        }
    }

    /// 回滚本身失败时不能掩盖原始错误，合并成一条明确错误抛出。
    private func rollBackSecrets(
        _ snapshot: [KeychainStore.Kind: String],
        profileID: UUID,
        originalError: Error
    ) throws -> Never {
        do {
            try restoreSecrets(snapshot, profileID: profileID)
        } catch {
            throw StoreError.rollbackFailed(
                "\(Self.describe(originalError))；回滚失败：\(Self.describe(error))"
            )
        }
        throw originalError
    }

    private func applyPublishedState() {
        profiles = index.profiles.map {
            SavedProfile(
                id: $0.id,
                name: $0.name,
                vpnProtocol: $0.profile.vpnProtocol,
                rememberCredentials: $0.rememberCredentials,
                legacyID: $0.legacyID,
                legacySource: $0.legacySource
            )
        }
        activeID = index.activeID.flatMap { id in
            index.profiles.contains(where: { $0.id == id }) ? id : nil
        }
        silentStart = index.silentStart
        automaticUpdateChecksEnabled = index.automaticUpdateChecksEnabled ?? false
    }

    private func profileDirectory(_ id: UUID) -> URL {
        profilesDirectory.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    private func attachRuntimePaths(
        _ profile: ConnectionProfile,
        id: UUID
    ) throws -> ConnectionProfile {
        let profileDirectory = profileDirectory(id)
        try Self.preparePrivateDirectory(profileDirectory)
        let clientDataURL = profileDirectory.appendingPathComponent("client-data.json", isDirectory: false)
        // 核心会按这个路径写文件；已存在的符号链接（含破损链接）或非普通文件都不能注入。
        if let info = try Self.existingFileStatus(clientDataURL) {
            guard (info.st_mode & S_IFMT) == S_IFREG else {
                throw StoreError.storageUnavailable("client-data.json 不是普通文件，已拒绝让核心写入。")
            }
        }
        var copy = profile
        copy.clientDataFile = clientDataURL.path
        copy.diagnosticsDirectory = diagnosticsDirectory
            .appendingPathComponent(id.uuidString, isDirectory: true)
        return copy
    }

    private static func resolveDirectory(_ explicit: URL?) -> URL {
        if let explicit {
            return explicit.standardizedFileURL
        }
        let fileManager = FileManager.default
        let base = (try? fileManager.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: false
        )) ?? fileManager.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support", isDirectory: true)
        let bundleID = Bundle.main.bundleIdentifier ?? "com.github.chenx-dust.EZ4Connect"
        return base
            .appendingPathComponent(bundleID, isDirectory: true)
            .appendingPathComponent("native-v1", isDirectory: true)
            .standardizedFileURL
    }

    /// 设备数据上限，避免把异常大文件整个读进内存。
    private static let maximumDeviceDataBytes = 8 * 1024 * 1024

    private static func openFile(_ url: URL, flags: Int32, mode: mode_t = 0) -> Int32 {
        url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return -1 }
            return open(path, flags, mode)
        }
    }

    /// lstat 语义：符号链接本身会被返回，不会跟随目标。
    private static func existingFileStatus(_ url: URL) throws -> stat? {
        var info = stat()
        let result = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return lstat(path, &info)
        }
        if result == 0 { return info }
        let code = errno
        if code == ENOENT { return nil }
        throw StoreError.storageUnavailable("无法检查 \(url.lastPathComponent)：\(posixDescription(code))")
    }

    private static func preparePrivateDirectory(_ url: URL) throws {
        if let info = try existingFileStatus(url) {
            let kind = info.st_mode & S_IFMT
            guard kind != S_IFLNK else {
                throw StoreError.storageUnavailable("\(url.lastPathComponent) 是符号链接，已拒绝访问。")
            }
            guard kind == S_IFDIR else {
                throw StoreError.storageUnavailable("\(url.lastPathComponent) 不是目录。")
            }
        } else {
            try FileManager.default.createDirectory(
                at: url,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        }

        let descriptor = openFile(url, flags: O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else {
            throw StoreError.storageUnavailable(
                "无法打开私有目录 \(url.lastPathComponent)：\(posixDescription(errno))"
            )
        }
        defer { close(descriptor) }
        guard fchmod(descriptor, 0o700) == 0 else {
            throw StoreError.storageUnavailable(
                "无法设置私有目录权限 \(url.lastPathComponent)：\(posixDescription(errno))"
            )
        }
    }

    /// 只从普通文件本身复制设备数据：O_NOFOLLOW 打开源，O_EXCL 创建新文件，
    /// 上限 8 MiB，权限由 fd 设为 0600，绝不通过目标路径 chmod。
    private static func copyOrdinaryFile(from source: URL, to destination: URL) throws {
        let sourceDescriptor = openFile(
            source,
            flags: O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK
        )
        guard sourceDescriptor >= 0 else {
            throw StoreError.unsafeDeviceData(
                "拒绝读取符号链接或非普通文件（\(posixDescription(errno))）。"
            )
        }
        defer { close(sourceDescriptor) }

        var info = stat()
        guard fstat(sourceDescriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            throw StoreError.unsafeDeviceData("数据源不是普通文件。")
        }

        let destinationDescriptor = openFile(
            destination,
            flags: O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
            mode: 0o600
        )
        guard destinationDescriptor >= 0 else {
            throw StoreError.unsafeDeviceData(
                "无法创建私有副本（\(posixDescription(errno))）。"
            )
        }
        var created = true
        defer {
            close(destinationDescriptor)
            if created { unlinkFile(destination) }
        }
        guard fchmod(destinationDescriptor, 0o600) == 0 else {
            throw StoreError.unsafeDeviceData(
                "无法设置私有副本权限（\(posixDescription(errno))）。"
            )
        }

        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        var total = 0
        while true {
            let count = buffer.withUnsafeMutableBytes { bytes in
                read(sourceDescriptor, bytes.baseAddress, bytes.count)
            }
            if count == 0 { break }
            if count < 0 {
                if errno == EINTR { continue }
                throw StoreError.unsafeDeviceData(
                    "读取设备数据失败（\(posixDescription(errno))）。"
                )
            }
            total += count
            guard total <= maximumDeviceDataBytes else {
                throw StoreError.unsafeDeviceData("设备数据超过 8 MiB 上限。")
            }

            var offset = 0
            while offset < count {
                let written = buffer.withUnsafeBytes { bytes in
                    write(
                        destinationDescriptor,
                        bytes.baseAddress!.advanced(by: offset),
                        count - offset
                    )
                }
                if written < 0 {
                    if errno == EINTR { continue }
                    throw StoreError.unsafeDeviceData(
                        "写入设备数据副本失败（\(posixDescription(errno))）。"
                    )
                }
                guard written > 0 else {
                    throw StoreError.unsafeDeviceData("写入设备数据副本未完成。")
                }
                offset += written
            }
        }
        created = false
    }

    private static func unlinkFile(_ url: URL) {
        url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return }
            _ = unlink(path)
        }
    }

    private static func posixDescription(_ code: Int32) -> String {
        String(cString: strerror(code))
    }

    private static func normalizeName(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
    }

    /// 索引里的内存副本不保存凭据，加载时统一由钥匙串恢复。
    private static func sanitizedForIndex(_ profile: ConnectionProfile) -> ConnectionProfile {
        var copy = profile
        for kind in KeychainStore.Kind.allCases {
            kind.write("", to: &copy)
        }
        return copy
    }

    private static func describe(_ error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }
}
