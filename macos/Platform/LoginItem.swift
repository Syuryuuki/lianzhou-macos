import Combine
import ServiceManagement

enum LoginItemError: LocalizedError, Equatable {
    case enableFailed
    case disableFailed

    var errorDescription: String? {
        switch self {
        case .enableFailed:
            "无法设置开机启动。请在系统设置的「登录项」中允许 EZ4Connect。"
        case .disableFailed:
            "无法取消开机启动。请在系统设置的「登录项」中移除 EZ4Connect。"
        }
    }
}

/// 登录项状态的可观察包装。注册和取消注册都交给系统授权，不直接写系统文件。
@MainActor
final class LoginItem: ObservableObject {
    @Published private(set) var status: SMAppService.Status

    private let service: any LoginItemService

    init() {
        let service = SystemLoginItemService()
        self.service = service
        status = service.status
    }

    /// 测试注入替身，避免触碰真实登录项。
    init(service: any LoginItemService) {
        self.service = service
        status = service.status
    }

    func refresh() {
        status = service.status
    }

    func setEnabled(_ enabled: Bool) throws {
        refresh()
        do {
            if enabled {
                switch status {
                case .notRegistered, .notFound:
                    try service.register()
                case .enabled, .requiresApproval:
                    break
                @unknown default:
                    break
                }
            } else {
                switch status {
                case .enabled, .requiresApproval:
                    try service.unregister()
                case .notRegistered, .notFound:
                    break
                @unknown default:
                    break
                }
            }
        } catch {
            refresh()
            throw enabled ? LoginItemError.enableFailed : LoginItemError.disableFailed
        }
        refresh()
    }

    func openSettings() {
        service.openSettings()
    }
}

@MainActor
protocol LoginItemService: AnyObject {
    var status: SMAppService.Status { get }
    func register() throws
    func unregister() throws
    func openSettings()
}

@MainActor
private final class SystemLoginItemService: LoginItemService {
    var status: SMAppService.Status { SMAppService.mainApp.status }

    func register() throws {
        try SMAppService.mainApp.register()
    }

    func unregister() throws {
        try SMAppService.mainApp.unregister()
    }

    func openSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }
}
