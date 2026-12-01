import Foundation

struct UpdateChecker: Sendable {
    struct AvailableUpdate: Equatable, Sendable {
        let version: String
        let downloadURL: URL
        /// 同一候选发行版随包上传的 appcast；缺失时只提供 DMG 手动下载。
        let appcastURL: URL?

        init(version: String, downloadURL: URL, appcastURL: URL? = nil) {
            self.version = version
            self.downloadURL = downloadURL
            self.appcastURL = appcastURL
        }
    }

    enum ApplicationUpdate: Equatable, Sendable {
        case available(AvailableUpdate)
        case upToDate
        case noCompatibleRelease
        case accessDenied
        case rateLimited
        case invalidInstalledVersion
        case unavailable
    }

    struct LatestVersions: Equatable, Sendable {
        let app: ApplicationUpdate
        let core: String?
    }

    static let applicationRepository = "Syuryuuki/lianzhou-macos"
    static let coreRepository = "Mythologyli/zju-connect"
    static let maximumResponseBytes = 1024 * 1024

    /// 只接受同一公开仓库发行版上传的资产：https、无凭据、无查询参数，路径精确匹配 tag 与文件名。
    static func isAllowedReleaseAssetURL(_ url: URL, tag: String, assetName: String) -> Bool {
        guard let parts = trustedComponents(of: url) else { return false }
        return parts.path == "/\(applicationRepository)/releases/download/\(tag)/\(assetName)"
    }

    /// 复核 appcast 地址形如同一仓库某个发行版的 appcast.xml；安装前再确认一次。
    static func isAllowedAppcastURL(_ url: URL) -> Bool {
        guard let parts = trustedComponents(of: url) else { return false }
        let prefix = "/\(applicationRepository)/releases/download/"
        let suffix = "/appcast.xml"
        guard parts.path.hasPrefix(prefix), parts.path.hasSuffix(suffix) else { return false }
        let tag = parts.path.dropFirst(prefix.count).dropLast(suffix.count)
        return ReleaseVersion(String(tag)) != nil
    }

    private static func trustedComponents(of url: URL) -> URLComponents? {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme == "https", parts.host == "github.com", parts.port == nil,
              parts.user == nil, parts.password == nil, parts.query == nil,
              parts.fragment == nil else { return nil }
        return parts
    }

    static func installedAppVersion(in bundle: Bundle = .main) -> String {
        for key in ["LianzhouReleaseVersion", "CFBundleShortVersionString"] {
            if let tag = bundle.object(forInfoDictionaryKey: key) as? String, let version = ReleaseVersion(tag) {
                return version.text
            }
        }
        return ""
    }

    private let session: URLSession

    init(session: URLSession? = nil) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForResource = 20
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        self.session = session ?? URLSession(configuration: configuration)
    }

    func check(installedAppVersion: String) async -> LatestVersions {
        async let app = applicationUpdate(installedVersion: installedAppVersion)
        async let core = latestCoreVersion()
        return await LatestVersions(app: app, core: core)
    }

    private func applicationUpdate(installedVersion: String) async -> ApplicationUpdate {
        guard let installed = ReleaseVersion(installedVersion) else { return .invalidInstalledVersion }

        var newest: (version: ReleaseVersion, downloadURL: URL, appcastURL: URL?)?
        var page = 1
        do {
            while !Task.isCancelled {
                let (data, response) = try await fetch("\(Self.applicationRepository)/releases?per_page=30&page=\(page)")
                switch response.statusCode {
                case 200:
                    break
                case 429:
                    return .rateLimited
                case 403 where response.value(forHTTPHeaderField: "X-RateLimit-Remaining") == "0"
                    || response.value(forHTTPHeaderField: "Retry-After") != nil:
                    return .rateLimited
                case 401, 403, 404:
                    return .accessDenied
                default:
                    return .unavailable
                }
                for release in try JSONDecoder().decode([GitHubRelease].self, from: data) {
                    guard !release.draft, let version = ReleaseVersion(release.tag_name),
                          installed.isPrerelease || (!release.prerelease && !version.isPrerelease),
                          newest.map({ $0.version < version }) ?? true,
                          let url = release.macOSDownloadURL else { continue }
                    // appcast 只取当前候选发行版自己的上传资产，缺失时仍可按 DMG 手动下载。
                    newest = (version, url, release.appcastURL)
                }
                // 按页码查询固定的 GitHub API 路径。
                guard response.value(forHTTPHeaderField: "Link")?.contains("rel=\"next\"") == true else { break }
                page += 1
            }
            guard !Task.isCancelled else { return .unavailable }
            guard let newest else { return .noCompatibleRelease }
            guard installed < newest.version else { return .upToDate }
            return .available(AvailableUpdate(version: newest.version.text, downloadURL: newest.downloadURL,
                                              appcastURL: newest.appcastURL))
        } catch {
            return .unavailable
        }
    }

    private func latestCoreVersion() async -> String? {
        guard let (data, response) = try? await fetch("\(Self.coreRepository)/releases/latest"),
              response.statusCode == 200 else { return nil }
        return Self.latestVersion(from: data)
    }

    static func latestVersion(from data: Data) -> String? {
        struct Tag: Decodable { let tag_name: String }
        guard let release = try? JSONDecoder().decode(Tag.self, from: data) else { return nil }
        let tag = Self.normalizedTag(release.tag_name)
        return tag.isEmpty ? nil : tag
    }

    private static func normalizedTag(_ tag: String) -> String {
        let trimmed = tag.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.hasPrefix("v") ? String(trimmed.dropFirst()) : trimmed
    }

    private func fetch(_ path: String) async throws -> (Data, HTTPURLResponse) {
        guard let url = URL(string: "https://api.github.com/repos/\(path)") else { throw URLError(.badURL) }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Lianzhou", forHTTPHeaderField: "User-Agent")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        let (data, response) = try await session.data(for: request)
        guard let response = response as? HTTPURLResponse,
              data.count <= Self.maximumResponseBytes else { throw URLError(.badServerResponse) }
        return (data, response)
    }

    private struct GitHubRelease: Decodable {
        struct Asset: Decodable {
            let name: String
            let state: String
            let browser_download_url: URL
        }

        let tag_name: String
        let draft: Bool
        let prerelease: Bool
        let assets: [Asset]

        var macOSDownloadURL: URL? {
            assetURL { $0.hasSuffix("-macos-arm64.dmg") }
        }

        var appcastURL: URL? {
            assetURL { $0 == "appcast.xml" }
        }

        private func assetURL(matching matches: (String) -> Bool) -> URL? {
            assets.first { asset in
                guard asset.state == "uploaded", !asset.name.contains("/"), matches(asset.name) else {
                    return false
                }
                return UpdateChecker.isAllowedReleaseAssetURL(
                    asset.browser_download_url, tag: tag_name, assetName: asset.name
                )
            }?.browser_download_url
        }
    }

    private struct ReleaseVersion: Comparable {
        let text: String
        let numbers: [UInt64]
        let identifiers: [Substring]
        var isPrerelease: Bool { !identifiers.isEmpty }

        init?(_ tag: String) {
            let text = UpdateChecker.normalizedTag(tag)
            let build = text.split(separator: "+", maxSplits: 1, omittingEmptySubsequences: false)
            guard let version = build.first, build.count == 1 || Self.identifiersAreValid(build[1]) else { return nil }
            let parts = version.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
            guard let core = parts.first else { return nil }
            let digits = core.split(separator: ".", omittingEmptySubsequences: false)
            guard digits.count == 3, digits.allSatisfy(Self.isNumber) else { return nil }
            let numbers = digits.compactMap { UInt64($0) }
            guard numbers.count == 3 else { return nil }
            if parts.count == 2 {
                guard Self.identifiersAreValid(parts[1]) else { return nil }
                identifiers = parts[1].split(separator: ".")
                guard identifiers.allSatisfy({ !Self.isDigits($0) || Self.isNumber($0) }) else { return nil }
            } else {
                identifiers = []
            }
            self.text = text
            self.numbers = numbers
        }

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.numbers == rhs.numbers && lhs.identifiers == rhs.identifiers
        }

        static func < (lhs: Self, rhs: Self) -> Bool {
            if lhs.numbers != rhs.numbers { return lhs.numbers.lexicographicallyPrecedes(rhs.numbers) }
            if !lhs.isPrerelease { return false }
            if !rhs.isPrerelease { return true }
            for (left, right) in zip(lhs.identifiers, rhs.identifiers) where left != right {
                let leftIsNumber = isDigits(left)
                let rightIsNumber = isDigits(right)
                if leftIsNumber != rightIsNumber { return leftIsNumber }
                if leftIsNumber, left.count != right.count { return left.count < right.count }
                return left < right
            }
            return lhs.identifiers.count < rhs.identifiers.count
        }

        private static func isDigits(_ value: Substring) -> Bool {
            !value.isEmpty && value.utf8.allSatisfy { (48...57).contains($0) }
        }

        private static func isNumber(_ value: Substring) -> Bool {
            isDigits(value) && (value.count == 1 || value.first != "0")
        }

        private static func identifiersAreValid(_ value: Substring) -> Bool {
            value.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { identifier in
                !identifier.isEmpty && identifier.utf8.allSatisfy {
                    (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45
                }
            }
        }
    }
}
