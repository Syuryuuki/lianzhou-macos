import AppKit

@MainActor
final class StatusItemController: NSObject, NSMenuDelegate {
    private let app: AppState
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let menu = NSMenu()
    private let statusEntry = NSMenuItem()
    private let connectionEntry = NSMenuItem()
    private let profileEntry = NSMenuItem(title: "切换配置", action: nil, keyEquivalent: "")
    private let profileMenu = NSMenu()
    private let showWindowHandler: () -> Void
    private var pendingMenu: (timestamp: TimeInterval, task: Task<Void, Never>)?

    init(app: AppState, showWindow: @escaping () -> Void) {
        self.app = app
        self.showWindowHandler = showWindow
        super.init()

        menu.autoenablesItems = false
        menu.delegate = self
        statusEntry.isEnabled = false
        menu.addItem(statusEntry)
        menu.addItem(.separator())
        connectionEntry.target = self
        menu.addItem(connectionEntry)
        profileEntry.submenu = profileMenu
        menu.addItem(profileEntry)
        menu.addItem(.separator())
        menu.addItem(item("显示主窗口", action: #selector(showWindow(_:))))
        menu.addItem(item("退出 \(AppState.displayName)", action: #selector(quitApplication(_:))))

        if let button = statusItem.button {
            button.target = self
            button.action = #selector(statusButtonPressed(_:))
            button.sendAction(on: [.leftMouseDown, .rightMouseDown])
        }
        refresh()
    }

    @objc private func statusButtonPressed(_ button: NSStatusBarButton) {
        handleClick(NSApp.currentEvent) { [weak self, weak button] in
            guard let self, let button else { return }
            statusItem.menu = menu
            defer { statusItem.menu = nil }
            button.performClick(nil)
        }
    }

    func handleClick(_ event: NSEvent?, openMenu: @escaping () -> Void) {
        let firstClick = pendingMenu
        firstClick?.task.cancel()
        pendingMenu = nil

        guard let event, event.type == .leftMouseDown || event.type == .leftMouseUp,
              !event.modifierFlags.contains(.control) else {
            openMenu()
            return
        }

        let interval = NSEvent.doubleClickInterval
        // 两次触控板点按可能分别送达，按系统双击间隔配对。
        if let firstClick, (0...interval).contains(event.timestamp - firstClick.timestamp) {
            showWindowHandler()
            return
        }

        let task = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(interval)) } catch { return }
            guard !Task.isCancelled, let self else { return }
            pendingMenu = nil
            openMenu()
        }
        pendingMenu = (event.timestamp, task)
    }

    func refresh() {
        let presentation = ConnectionStatusPresentation(state: app.selectedConnectionState)
        let image = Self.statusImage(for: app.selectedConnectionState, presentation: presentation)

        if let button = statusItem.button {
            let label = "\(AppState.displayName) · \(presentation.title)"
            button.image = image
            button.toolTip = label
            button.setAccessibilityLabel(label)
        }
        statusEntry.title = presentation.title
        switch app.session.state {
        case .running:
            connectionEntry.title = "断开连接"
            connectionEntry.action = #selector(disconnect(_:))
            connectionEntry.isEnabled = true
        case .starting, .reconnecting:
            connectionEntry.title = "取消连接"
            connectionEntry.action = #selector(disconnect(_:))
            connectionEntry.isEnabled = true
        case .stopping:
            connectionEntry.title = "正在断开…"
            connectionEntry.action = nil
            connectionEntry.isEnabled = false
        case .disconnected, .failed, .interrupted:
            connectionEntry.title = "连接"
            connectionEntry.action = #selector(connect(_:))
            connectionEntry.isEnabled = app.canConnect
        }
    }

    func menuWillOpen(_ menu: NSMenu) {
        refresh()
        profileMenu.removeAllItems()
        for profile in app.store.profiles {
            let entry = item(profile.name, action: #selector(switchProfile(_:)))
            entry.representedObject = profile.id.uuidString
            entry.state = profile.id == app.profileID ? .on : .off
            profileMenu.addItem(entry)
        }
        profileEntry.isEnabled = app.canEditProfile && !app.store.profiles.isEmpty
    }

    private func item(_ title: String, action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        return item
    }

    /// 优先使用连舟状态图标（模板图，由菜单栏自动着色）；资源缺失时退回原有 SF Symbol。
    private static func statusImage(for state: ConnectionState, presentation: ConnectionStatusPresentation) -> NSImage? {
        let resourceName: String
        switch state {
        case .disconnected:
            resourceName = "MenuBarIcon.pdf"
        case .running:
            resourceName = "MenuBarIconConnected.pdf"
        case .starting, .stopping, .reconnecting:
            resourceName = "MenuBarIconConnecting.pdf"
        case .interrupted, .failed:
            resourceName = "MenuBarIconWarning.pdf"
        }

        let image = NSImage(named: resourceName)
            ?? NSImage(systemSymbolName: presentation.symbolName, accessibilityDescription: presentation.title)
            ?? NSImage(systemSymbolName: "network", accessibilityDescription: presentation.title)
        image?.isTemplate = true
        image?.accessibilityDescription = presentation.title
        return image
    }

    @objc private func showWindow(_ sender: Any?) { showWindowHandler() }

    @objc private func connect(_ sender: Any?) { app.connect() }

    @objc private func disconnect(_ sender: Any?) { app.disconnect() }

    @objc private func switchProfile(_ sender: NSMenuItem) {
        guard let value = sender.representedObject as? String, let id = UUID(uuidString: value) else { return }
        app.chooseProfile(id)
    }

    @objc private func quitApplication(_ sender: Any?) { NSApp.terminate(nil) }
}
