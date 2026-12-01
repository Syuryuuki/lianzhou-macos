import Foundation
import Sparkle

/// 负责用户主动触发的应用内更新：下载、签名校验、替换并重启都由 Sparkle 的标准流程完成。
/// 整个应用生命周期只保留一份 updater，避免重复创建更新会话或自行调度检查。
@MainActor
final class AppUpdateInstaller: NSObject, SPUUpdaterDelegate {
    enum InstallError: LocalizedError, Equatable {
        case missingAppcast
        case untrustedAppcast
        case invalidPublicKey
        case updaterUnavailable
        case updateMismatch

        var errorDescription: String? {
            switch self {
            case .missingAppcast:
                "这个发行版没有提供 appcast，无法自动安装，请手动下载 DMG。"
            case .untrustedAppcast:
                "更新地址不是连舟 GitHub 发行版中的 appcast。"
            case .invalidPublicKey:
                "应用没有配置有效的 Sparkle 公钥，无法校验更新签名。"
            case .updaterUnavailable:
                "Sparkle 更新组件未能启动。"
            case .updateMismatch:
                "appcast 提供的下载文件与应用内选定的更新不一致，已取消安装。"
            }
        }
    }

    private let bundle: Bundle
    private var updater: SPUUpdater?
    private var selectedUpdate: UpdateChecker.AvailableUpdate?

    init(bundle: Bundle = .main) {
        self.bundle = bundle
        super.init()
    }

    var hasPublicKey: Bool { Self.isEd25519PublicKey(bundle.object(forInfoDictionaryKey: "SUPublicEDKey")) }

    func install(_ update: UpdateChecker.AvailableUpdate) throws {
        if let updater, updater.sessionInProgress {
            // 已有会话时只唤回更新窗口，保留它正在使用的发行版。
            updater.checkForUpdates()
            return
        }
        guard let appcastURL = update.appcastURL else { throw InstallError.missingAppcast }
        guard UpdateChecker.isAllowedAppcastURL(appcastURL),
              appcastURL == update.downloadURL.deletingLastPathComponent().appendingPathComponent("appcast.xml") else {
            throw InstallError.untrustedAppcast
        }
        guard hasPublicKey else { throw InstallError.invalidPublicKey }

        selectedUpdate = update
        if updater == nil { try makeUpdater() }
        updater?.checkForUpdates()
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
        guard let expected = selectedUpdate?.downloadURL, updateItem.fileURL == expected else {
            throw InstallError.updateMismatch
        }
    }
}
