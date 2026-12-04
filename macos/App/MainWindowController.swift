import AppKit
import SwiftUI

@MainActor
final class MainWindowController: NSWindowController, NSWindowDelegate {
    /// 主窗口内唯一的导航入口，和 MainView 的 panel 状态一一对应。
    private let navigation = MainViewNavigation()

    init(app: AppState) {
        let initialSize = NSSize(width: 920, height: 575)
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: initialSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = AppState.displayName
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.tabbingMode = .disallowed
        let hostingController = NSHostingController(rootView: MainView(app: app, navigation: navigation))
        hostingController.sizingOptions = .minSize
        window.contentViewController = hostingController
        window.setContentSize(initialSize)
        window.center()

        super.init(window: window)
        window.delegate = self
    }

    required init?(coder: NSCoder) { return nil }

    func windowWillClose(_ notification: Notification) { NSApp.setActivationPolicy(.accessory) }

    func windowDidDeminiaturize(_ notification: Notification) { NSApp.setActivationPolicy(.regular) }

    func present(activate: Bool = true) {
        guard let window else { return }
        NSApp.setActivationPolicy(.regular)
        if window.isMiniaturized {
            window.deminiaturize(nil)
        }
        guard activate else {
            window.orderFront(nil)
            return
        }
        window.makeKeyAndOrderFront(nil)
        if #available(macOS 14.0, *) {
            NSApp.activate()
        } else {
            NSApp.activate(ignoringOtherApps: true)
        }
        guard !NSApp.isActive else { return }
        // 切换应用模式时系统会重排窗口，等本次事件处理结束再前置后台窗口。
        DispatchQueue.main.async { [weak window] in
            guard let window, window.isVisible, !NSApp.isActive else { return }
            window.orderFrontRegardless()
        }
    }

    /// 菜单栏“发现新版本”入口：打开主窗口并直接进入「版本与更新」，不触发安装。
    func presentUpdatePreferences() {
        navigation.showUpdatePreferences()
        present()
    }
}
