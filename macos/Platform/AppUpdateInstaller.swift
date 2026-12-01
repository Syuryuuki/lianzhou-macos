import Foundation
import Sparkle

/// 负责用户主动触发的应用内更新：下载、签名校验、替换并重启都由 Sparkle 的标准流程完成。
/// 整个应用生命周期只保留一份 updater，避免重复创建更新会话或自行调度检查。
@MainActor
final class AppUpdateInstaller: NSObject, SPUUpdaterDelegate {
    enum InstallError: LocalizedError, Equatable {
        case missingAppcast
        case untrustedAppcast
        case invalidVersion
        case architectureMismatch
        case anotherUpdateInProgress
        case invalidPublicKey
        case updaterUnavailable
        case updateMismatch

        var errorDescription: String? {
            switch self {
            case .missingAppcast:
                "这个发行版没有提供当前架构的 appcast，无法自动安装，请手动下载 DMG。"
            case .untrustedAppcast:
                "更新地址不是连舟 GitHub 同发行版的、当前架构对应的 appcast。"
            case .invalidVersion:
                "无法识别更新包的版本号，已取消安装。"
            case .architectureMismatch:
                "更新包的架构与当前应用不匹配，已取消安装。"
            case .anotherUpdateInProgress:
                "请先结束当前的更新，再安装新选的版本。"
            case .invalidPublicKey:
                "应用没有配置有效的 Sparkle 公钥，无法校验更新签名。"
            case .updaterUnavailable:
                "Sparkle 更新组件未能启动。"
            case .updateMismatch:
                "更新包与应用内选定的发行版、下载地址或文件名不一致，已取消安装。"
            }
        }
    }

    private let bundle: Bundle
    private let architecture: UpdateChecker.Architecture
    private var updater: SPUUpdater?
    private var selectedUpdate: UpdateChecker.AvailableUpdate?

    init(bundle: Bundle = .main, architecture: UpdateChecker.Architecture = .current) {
        self.bundle = bundle
        self.architecture = architecture
        super.init()
    }

    var hasPublicKey: Bool { Self.isEd25519PublicKey(bundle.object(forInfoDictionaryKey: "SUPublicEDKey")) }

    func install(_ update: UpdateChecker.AvailableUpdate) throws {
        guard let appcastURL = update.appcastURL else { throw InstallError.missingAppcast }
        try validate(update, appcastURL: appcastURL)
        if let updater, updater.sessionInProgress {
            guard selectedUpdate == update else { throw InstallError.anotherUpdateInProgress }
            updater.checkForUpdates()
            return
        }
        guard hasPublicKey else { throw InstallError.invalidPublicKey }

        selectedUpdate = update
        if updater == nil { try makeUpdater() }
        updater?.checkForUpdates()
    }

    /// 安装前复核版本、公开仓库同一发行版、当前架构与预期文件名，阻断跨发行版或跨架构安装。
    private func validate(_ update: UpdateChecker.AvailableUpdate, appcastURL: URL) throws {
        guard update.architecture == architecture else { throw InstallError.architectureMismatch }
        guard let version = UpdateChecker.normalizedVersion(update.version) else {
            throw InstallError.invalidVersion
        }
        guard let download = UpdateChecker.releaseAsset(of: update.downloadURL),
              UpdateChecker.normalizedVersion(download.tag) == version,
              UpdateChecker.isAllowedReleaseAssetURL(
                  update.downloadURL, tag: download.tag, assetName: download.name
              ),
              download.name == UpdateChecker.dmgName(version: version, architecture: architecture)
        else {
            throw InstallError.updateMismatch
        }
        guard UpdateChecker.isAllowedAppcastURL(appcastURL),
              let appcast = UpdateChecker.releaseAsset(of: appcastURL),
              appcast.tag == download.tag,
              appcast.name == UpdateChecker.appcastName(for: architecture)
        else {
            throw InstallError.untrustedAppcast
        }
    }

    private func makeUpdater() throws {
        let driver = SPUStandardUserDriver(hostBundle: bundle, delegate: nil)
        let newUpdater = SPUUpdater(hostBundle: bundle, applicationBundle: bundle,
                                    userDriver: driver, delegate: self)
        // 更新只跟随用户的安装动作，不自动检查也不自动下载。
        newUpdater.automaticallyChecksForUpdates = false
        do {
            try newUpdater.start()
        } catch {
            throw InstallError.updaterUnavailable
        }
        updater = newUpdater
    }

    /// 只接受 base64 解码后恰好 32 字节的 Ed25519 公钥，与 Sparkle 的要求一致。
    nonisolated static func isEd25519PublicKey(_ value: Any?) -> Bool {
        guard let encoded = value as? String, let key = Data(base64Encoded: encoded) else { return false }
        return key.count == 32
    }

    // MARK: - SPUUpdaterDelegate

    func feedURLString(for updater: SPUUpdater) -> String? {
        selectedUpdate?.appcastURL?.absoluteString
    }

    func updaterShouldPromptForPermissionToCheck(forUpdates updater: SPUUpdater) -> Bool {
        false
    }

    /// 只允许安装所选发行版 appcast 指向的同一个 DMG；版本比较交给 Sparkle 和 generate_appcast。
    func updater(_ updater: SPUUpdater, shouldProceedWithUpdate updateItem: SUAppcastItem,
                 updateCheck: SPUUpdateCheck) throws {
        guard let selectedUpdate,
              Self.isExpectedEnclosure(updateItem.fileURL, for: selectedUpdate) else {
            throw InstallError.updateMismatch
        }
    }

    /// enclosure 必须与已复核的下载地址完全一致，避免 appcast 指向其他架构或发行版的包。
    nonisolated static func isExpectedEnclosure(
        _ fileURL: URL?, for update: UpdateChecker.AvailableUpdate
    ) -> Bool {
        fileURL == update.downloadURL
    }
}
