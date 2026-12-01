import AppKit
import SwiftUI

@MainActor
final class MainWindowController: NSWindowController, NSWindowDelegate {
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
        let hostingController = NSHostingController(
            rootView: MainView(app: app).frame(minWidth: 730, minHeight: 500)
        )
        hostingController.sizingOptions = .minSize
        window.contentViewController = hostingController
        window.setContentSize(initialSize)
        window.center()

        super.init(window: window)
        window.delegate = self
    }

    required init?(coder: NSCoder) { return nil }

    func windowWillClose(_ notification: Notification) { NSApp.setActivationPolicy(.accessory) }

    func windowDidMiniaturize(_ notification: Notification) { NSApp.setActivationPolicy(.accessory) }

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
}
