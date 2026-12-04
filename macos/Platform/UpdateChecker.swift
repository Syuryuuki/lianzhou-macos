import Foundation

struct UpdateChecker: Sendable {
    enum Architecture: String, CaseIterable, Equatable, Sendable {
        case arm64
        case x86_64

        /// 更新架构跟随编译出的切片；Intel 包在 Rosetta 下运行也继续更新 Intel 包。
        static var current: Architecture {
            #if arch(x86_64)
            return .x86_64
            #elseif arch(arm64)
            return .arm64
            #else
            fatalError("unsupported architecture")
            #endif
        }
    }

    struct AvailableUpdate: Equatable, Sendable {
        let version: String
        let downloadURL: URL
        /// 同一候选发行版随包上传的、与当前架构对应的 appcast；缺失时只提供同架构 DMG 手动下载。
        let appcastURL: URL?
        let architecture: Architecture

        init(version: String, downloadURL: URL, architecture: Architecture, appcastURL: URL? = nil) {
            self.version = version
            self.downloadURL = downloadURL
            self.architecture = architecture
            self.appcastURL = appcastURL
        }
    }

    enum ApplicationUpdate: Equatable, Sendable {
        case available(AvailableUpdate)
        case upToDate
        case noCompatibleRelease
        case accessDenied
        case rateLimited(retryAfter: Date?)
        case invalidInstalledVersion
        case unavailable
    }

    static let applicationRepository = "Syuryuuki/lianzhou-macos"
    static let coreRepository = "Mythologyli/zju-connect"
    static let maximumResponseBytes = 1024 * 1024

    /// 只接受同一公开仓库发行版上传的资产：https、无凭据、无查询参数，路径精确匹配 tag 与文件名。
    static func isAllowedReleaseAssetURL(_ url: URL, tag: String, assetName: String) -> Bool {
        guard let parts = trustedComponents(of: url) else { return false }
        return parts.path == "/\(applicationRepository)/releases/download/\(tag)/\(assetName)"
    }

    /// 复核 appcast 地址形如同一仓库某个发行版的 appcast.xml 或 appcast-x86_64.xml；安装前再确认一次。
    static func isAllowedAppcastURL(_ url: URL) -> Bool {
        guard let asset = releaseAsset(of: url) else { return false }
        return asset.name == appcastName(for: .arm64) || asset.name == appcastName(for: .x86_64)
    }

    /// 拆分同一公开仓库发行版资产 URL 的 tag 与文件名；供安装前复核同一发行版和预期文件名。
    static func releaseAsset(of url: URL) -> (tag: String, name: String)? {
        guard let parts = trustedComponents(of: url) else { return nil }
        let prefix = "/\(applicationRepository)/releases/download/"
        guard parts.path.hasPrefix(prefix) else { return nil }
        let remainder = parts.path.dropFirst(prefix.count)
        guard let separator = remainder.firstIndex(of: "/") else { return nil }
        let tag = remainder[..<separator]
        let name = remainder[remainder.index(after: separator)...]
        guard !name.isEmpty, !name.contains("/"), ReleaseVersion(String(tag)) != nil else { return nil }
        return (String(tag), String(name))
    }

    /// 当前架构对应的 DMG 与 appcast 文件名；另一种架构的资产不能互相顶替。
    static func dmgName(version: String, architecture: Architecture) -> String {
        "Lianzhou-\(version)-macos-\(architecture.rawValue).dmg"
    }

    static func appcastName(for architecture: Architecture) -> String {
        architecture == .arm64 ? "appcast.xml" : "appcast-x86_64.xml"
    }

    static func normalizedVersion(_ value: String) -> String? {
        ReleaseVersion(value)?.text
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
    let architecture: Architecture

    init(session: URLSession? = nil, architecture: Architecture = .current) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForResource = 20
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        self.session = session ?? URLSession(configuration: configuration)
        self.architecture = architecture
    }

    func check(installedAppVersion: String) async -> ApplicationUpdate {
        guard let installed = ReleaseVersion(installedAppVersion) else { return .invalidInstalledVersion }

        var newest: (version: ReleaseVersion, downloadURL: URL, appcastURL: URL?)?
        var page = 1
        do {
            while !Task.isCancelled {
                let (data, response) = try await fetch("\(Self.applicationRepository)/releases?per_page=30&page=\(page)")
                switch response.statusCode {
                case 200:
                    break
                case 429:
                    return .rateLimited(retryAfter: Self.retryAfter(response, now: Date()))
                case 403 where response.value(forHTTPHeaderField: "X-RateLimit-Remaining") == "0"
                    || response.value(forHTTPHeaderField: "Retry-After") != nil:
                    return .rateLimited(retryAfter: Self.retryAfter(response, now: Date()))
                case 401, 403, 404:
                    return .accessDenied
                default:
                    return .unavailable
                }
                for release in try JSONDecoder().decode([GitHubRelease].self, from: data) {
                    guard let version = ReleaseVersion(release.tag_name) else { continue }
                    let dmgName = Self.dmgName(version: version.text, architecture: architecture)
                    guard !release.draft,
                          installed.isPrerelease || (!release.prerelease && !version.isPrerelease),
                          newest.map({ $0.version < version }) ?? true,
                          let url = release.assetURL(named: dmgName) else { continue }
                    // appcast 只取当前候选发行版同架构的上传资产，缺失时仍可按同架构 DMG 手动下载。
                    newest = (version, url,
                              release.assetURL(named: Self.appcastName(for: architecture)))
                }
                // 按页码查询固定的 GitHub API 路径。
                guard response.value(forHTTPHeaderField: "Link")?.contains("rel=\"next\"") == true else { break }
                page += 1
            }
            guard !Task.isCancelled else { return .unavailable }
            guard let newest else { return .noCompatibleRelease }
            guard installed < newest.version else { return .upToDate }
            return .available(AvailableUpdate(version: newest.version.text, downloadURL: newest.downloadURL,
                                              architecture: architecture, appcastURL: newest.appcastURL))
        } catch {
            return .unavailable
        }
    }

    static func isNewer(_ version: String, than installedVersion: String) -> Bool {
        guard let version = ReleaseVersion(version), let installed = ReleaseVersion(installedVersion) else { return false }
        return installed < version
    }

    private static func retryAfter(_ response: HTTPURLResponse, now: Date) -> Date? {
        let retry = response.value(forHTTPHeaderField: "Retry-After").flatMap { value -> Date? in
            if let seconds = Int(value), seconds >= 0 {
                return now.addingTimeInterval(TimeInterval(seconds))
            }
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
            return formatter.date(from: value)
        }
        let reset = response.value(forHTTPHeaderField: "X-RateLimit-Remaining") == "0"
            ? response.value(forHTTPHeaderField: "X-RateLimit-Reset").flatMap(Int.init)
                      .map { Date(timeIntervalSince1970: TimeInterval($0)) }
            : nil
        return [retry, reset].compactMap { $0 }.filter { $0 > now }.max()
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

        func assetURL(named name: String) -> URL? {
            assets.first { asset in
                guard asset.state == "uploaded", asset.name == name else { return false }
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
