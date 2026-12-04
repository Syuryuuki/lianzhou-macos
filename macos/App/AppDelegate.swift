import AppKit
import Combine

@main
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var app: AppState?
    private var instance: AppInstance?
    private var mainWindowController: MainWindowController?
    private var statusItemController: StatusItemController?
    private var sessionCancellables: Set<AnyCancellable> = []

    static func main() {
        let application = NSApplication.shared
        let delegate = AppDelegate()
        application.delegate = delegate
        application.run()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // 单元测试宿主只加载代码，不触发配置读取、自动连接或系统服务。
        if NSClassFromString("XCTestCase") != nil || ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            return
        }

        let bundleID = Bundle.main.bundleIdentifier ?? "com.github.chenx-dust.EZ4Connect.native-preview"
        let reopen = Notification.Name(bundleID + ".showMainWindow")
        let notifications = DistributedNotificationCenter.default()
        notifications.addObserver(self, selector: #selector(reopenFromAnotherInstance(_:)),
                                  name: reopen, object: nil, suspensionBehavior: .deliverImmediately)
        do {
            let directory = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                        appropriateFor: nil, create: true)
                .appendingPathComponent(bundleID, isDirectory: true)
                .appendingPathComponent("native-v1", isDirectory: true)
            guard let instance = try AppInstance.acquire(in: directory) else {
                notifications.postNotificationName(reopen, object: nil, userInfo: nil, deliverImmediately: true)
                NSApp.terminate(nil)
                return
            }
            self.instance = instance
            app = AppState(directory: directory, updateDefaults: .standard)
        } catch {
            let alert = NSAlert()
            alert.messageText = "\(AppState.displayName) 无法启动"
            alert.informativeText = "无法锁定当前用户的应用目录。\n\(error.localizedDescription)"
            alert.runModal()
            NSApp.terminate(nil)
            return
        }

        guard let app else { return }
        NSApp.setActivationPolicy(.accessory)
        NSApp.mainMenu = makeMainMenu()
        mainWindowController = MainWindowController(app: app)
        statusItemController = StatusItemController(
            app: app,
            showWindow: { [weak self] in self?.showMainWindow() },
            showUpdatePreferences: { [weak self] in self?.mainWindowController?.presentUpdatePreferences() }
        )
        app.showWindow = { [weak self] in self?.mainWindowController?.present(activate: NSApp.isActive) }

        app.session.$state.sink { [weak self] _ in
            Task { @MainActor in self?.statusItemController?.refresh() }
        }.store(in: &sessionCancellables)
        app.$profileID.sink { [weak self] _ in
            Task { @MainActor in self?.statusItemController?.refresh() }
        }.store(in: &sessionCancellables)
        app.session.$prompt.sink { [weak self] prompt in
            guard prompt != nil else { return }
            Task { @MainActor in
                guard self?.app?.session.prompt != nil else { return }
                self?.showMainWindow()
            }
        }.store(in: &sessionCancellables)
        // 唤醒后补一次到期的后台更新检查；通知可能来自非主线程，显式转回主线程。
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(workspaceDidWake(_:)),
            name: NSWorkspace.didWakeNotification, object: nil
        )
        app.start()
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        app?.loginItem.refresh()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showMainWindow()
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        app?.requestTermination { shouldTerminate in
            sender.reply(toApplicationShouldTerminate: shouldTerminate)
        } ?? .terminateNow
    }

    @objc private func reopenFromAnotherInstance(_ notification: Notification) {
        showMainWindow()
    }

    @objc nonisolated private func workspaceDidWake(_ notification: Notification) {
        Task { @MainActor [weak self] in self?.app?.checkForAutomaticUpdateIfDue() }
    }

    private func showMainWindow() { mainWindowController?.present() }

    private func makeMainMenu() -> NSMenu {
        let mainMenu = NSMenu()
        let appName = AppState.displayName

        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)
        appMenu.addItem(
            withTitle: "关于 \(appName)",
            action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)),
            keyEquivalent: ""
        )
        appMenu.addItem(.separator())
        appMenu.addItem(
            withTitle: "隐藏 \(appName)",
            action: #selector(NSApplication.hide(_:)),
            keyEquivalent: "h"
        )
        let hideOthersItem = appMenu.addItem(
            withTitle: "隐藏其他",
            action: #selector(NSApplication.hideOtherApplications(_:)),
            keyEquivalent: "h"
        )
        hideOthersItem.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(
            withTitle: "全部显示",
            action: #selector(NSApplication.unhideAllApplications(_:)),
            keyEquivalent: ""
        )
        appMenu.addItem(.separator())
        appMenu.addItem(
            withTitle: "退出 \(appName)",
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )

        let fileMenuItem = NSMenuItem()
        let fileMenu = NSMenu(title: "文件")
        fileMenuItem.submenu = fileMenu
        mainMenu.addItem(fileMenuItem)
        fileMenu.addItem(
            withTitle: "关闭窗口",
            action: #selector(NSWindow.performClose(_:)),
            keyEquivalent: "w"
        )

        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "编辑")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)
        editMenu.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        let redoItem = editMenu.addItem(
            withTitle: "重做",
            action: Selector(("redo:")),
            keyEquivalent: "z"
        )
        redoItem.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")

        let windowMenuItem = NSMenuItem()
        let windowMenu = NSMenu(title: "窗口")
        windowMenuItem.submenu = windowMenu
        mainMenu.addItem(windowMenuItem)
        windowMenu.addItem(
            withTitle: "最小化",
            action: #selector(NSWindow.performMiniaturize(_:)),
            keyEquivalent: "m"
        )
        windowMenu.addItem(
            withTitle: "缩放",
            action: #selector(NSWindow.performZoom(_:)),
            keyEquivalent: ""
        )
        windowMenu.addItem(.separator())
        windowMenu.addItem(
            withTitle: "全部前置",
            action: #selector(NSApplication.arrangeInFront(_:)),
            keyEquivalent: ""
        )
        NSApp.windowsMenu = windowMenu

        return mainMenu
    }
}
