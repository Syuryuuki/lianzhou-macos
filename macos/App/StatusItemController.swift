import AppKit

@MainActor
final class StatusItemController: NSObject, NSMenuDelegate {
    private let app: AppState
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    let menu = NSMenu()
    private let header = StatusMenuHeader()
    private let statusEntry = NSMenuItem()
    private let connectionEntry = NSMenuItem()
    private let profileEntry = NSMenuItem(title: "切换配置", action: nil, keyEquivalent: "")
    private let profileMenu = NSMenu()
    /// 只有存在已知新版本时才显示的原生纯文字条目，不设图标、不设自定义视图。
    private let updateEntry = NSMenuItem()
    private let showWindowHandler: () -> Void
    private let showUpdatePreferencesHandler: (() -> Void)?
    private var lastLeftClick: TimeInterval?
    private var connectingTimer: Timer?

    init(app: AppState, showWindow: @escaping () -> Void, showUpdatePreferences: (() -> Void)? = nil) {
        self.app = app
        self.showWindowHandler = showWindow
        showUpdatePreferencesHandler = showUpdatePreferences
        super.init()

        menu.autoenablesItems = false
        menu.delegate = self
        statusEntry.isEnabled = false
        statusEntry.view = header
        menu.addItem(statusEntry)
        menu.addItem(.separator())
        connectionEntry.target = self
        menu.addItem(connectionEntry)
        profileMenu.autoenablesItems = false
        profileMenu.delegate = self
        profileEntry.submenu = profileMenu
        Self.setIcon("arrow.left.arrow.right", on: profileEntry)
        menu.addItem(profileEntry)
        menu.addItem(.separator())
        updateEntry.target = self
        updateEntry.action = #selector(openUpdatePreferences(_:))
        updateEntry.isHidden = true
        menu.addItem(updateEntry)
        menu.addItem(item("显示主界面", action: #selector(showWindow(_:)), symbol: "macwindow"))
        menu.addItem(item("退出连舟", action: #selector(quitApplication(_:)), symbol: "door.left.hand.open"))

        if let button = statusItem.button {
            button.target = self
            button.action = #selector(statusButtonPressed(_:))
            button.sendAction(on: [.leftMouseDown, .rightMouseDown])
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(accessibilityDisplayOptionsChanged(_:)),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil
        )
        refresh()
    }

    @objc nonisolated private func accessibilityDisplayOptionsChanged(_ notification: Notification) {
        Task { @MainActor [weak self] in self?.refresh() }
    }

    @objc private func statusButtonPressed(_ button: NSStatusBarButton) {
        handleClick(NSApp.currentEvent) {
            statusItem.menu = menu
            defer { statusItem.menu = nil }
            button.performClick(nil)
        }
    }

    func handleClick(_ event: NSEvent?, openMenu: () -> Void) {
        guard let event else { return }

        if event.type == .rightMouseDown {
            lastLeftClick = nil
            openMenu()
            return
        }

        guard event.type == .leftMouseDown || event.type == .leftMouseUp else { return }

        let interval = NSEvent.doubleClickInterval
        // 两次触控板点按可能分别送达为 clickCount=1，按系统双击间隔配对。
        if let firstClick = lastLeftClick, (0...interval).contains(event.timestamp - firstClick) {
            lastLeftClick = nil
            showWindowHandler()
        } else {
            lastLeftClick = event.timestamp
        }
    }

    func refresh() {
        refreshUpdateEntry()
        let state = app.selectedConnectionState
        let presentation = ConnectionStatusPresentation(state: state)
        let name = app.profileName.trimmingCharacters(in: .whitespacesAndNewlines)
        let profileName = app.hasEmptyDraft ? "未选择配置" : (name.isEmpty ? "未命名配置" : name)
        let statusLabel = "\(presentation.title) · \(profileName)"

        refreshStatusImage(for: state, presentation: presentation)
        if let button = statusItem.button {
            let label = "\(AppState.displayName) · \(statusLabel)"
            button.toolTip = label
            button.setAccessibilityLabel(label)
        }
        if statusEntry.title != statusLabel {
            statusEntry.title = statusLabel
            header.update(presentation: presentation, profileName: profileName)
        }

        let title: String
        let symbol: String
        let action: Selector?
        let enabled: Bool
        switch state {
        case .running:
            (title, symbol, action, enabled) = ("断开连接", "power", #selector(disconnect(_:)), true)
        case .starting, .reconnecting:
            (title, symbol, action, enabled) = ("取消连接", "xmark.circle", #selector(disconnect(_:)), true)
        case .stopping:
            (title, symbol, action, enabled) = ("正在断开…", "hourglass", nil, false)
        case .disconnected:
            (title, symbol, action, enabled) = ("连接", "bolt", #selector(connect(_:)), app.canConnect)
        case .failed, .interrupted:
            (title, symbol, action, enabled) = ("重新连接", "arrow.clockwise", #selector(connect(_:)), app.canConnect)
        }
        if connectionEntry.title != title || connectionEntry.isEnabled != enabled {
            connectionEntry.title = title
            Self.setIcon(symbol, on: connectionEntry)
            connectionEntry.action = action
            connectionEntry.isEnabled = enabled
            connectionEntry.attributedTitle = enabled ? NSAttributedString(string: title, attributes: [
                .font: NSFont.systemFont(ofSize: NSFont.menuFont(ofSize: 0).pointSize, weight: .semibold),
            ]) : nil
        }
    }

    /// 菜单每次打开前从 AppState 读取已校验的已知新版本；没有版本时隐藏条目。
    private func refreshUpdateEntry() {
        let version = app.knownUpdateVersion?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let isAvailable = !version.isEmpty
        updateEntry.title = isAvailable ? "发现新版本 \(version)…" : ""
        updateEntry.isHidden = !isAvailable
        updateEntry.isEnabled = isAvailable
        // 纯文字原生条目：既不加图标，也不挂自定义视图。
        updateEntry.image = nil
        updateEntry.view = nil
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === self.menu else { return }
        refresh()
        profileMenu.removeAllItems()
        let profiles = app.store.profiles
        let canSwitch = app.canEditProfile && profiles.contains { $0.id != app.profileID }
        profileEntry.isHidden = !canSwitch
        guard canSwitch else { return }
        for profile in profiles {
            let row = StatusProfileMenuRow(name: profile.name) { [weak self] in self?.selectProfile(profile.id) }
            row.isCurrent = profile.id == app.profileID
            let entry = NSMenuItem(title: profile.name, action: #selector(StatusProfileMenuRow.selectFromMenu(_:)), keyEquivalent: "")
            entry.target = row
            entry.representedObject = profile.id
            entry.view = row
            profileMenu.addItem(entry)
        }
    }

    func menu(_ menu: NSMenu, willHighlight item: NSMenuItem?) {
        guard menu === profileMenu else { return }
        let highlighted = item?.view as? StatusProfileMenuRow
        for entry in menu.items {
            (entry.view as? StatusProfileMenuRow)?.highlighted = entry.view === highlighted
        }
        if let highlighted { highlighted.window?.makeFirstResponder(highlighted) }
    }

    private func selectProfile(_ id: UUID) {
        guard app.canEditProfile else { return }
        if app.profileID != id { app.chooseProfile(id) }
        guard app.profileID == id else { return }
        refresh()
        // 更新已打开的两级菜单，不替换任何菜单项，也不触发系统菜单的关闭动作。
        for item in profileMenu.items {
            (item.view as? StatusProfileMenuRow)?.isCurrent = item.representedObject as? UUID == id
        }
    }

    private func item(_ title: String, action: Selector, symbol: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        Self.setIcon(symbol, on: item)
        return item
    }

    private static func setIcon(_ name: String, on item: NSMenuItem) {
        let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .regular))
        image?.isTemplate = true
        item.image = image
        // macOS 27 默认可能隐藏动作图标；旧版 Xcode 和系统沿用原有显示方式。
        #if compiler(>=6.4)
        if #available(macOS 27.0, *) { item.preferredImageVisibility = .visible }
        #endif
    }

    private func refreshStatusImage(for state: ConnectionState, presentation: ConnectionStatusPresentation) {
        let button = statusItem.button
        let frames = presentation.showsConnectingIndicator ? Self.connectingFrames : nil
        let animate = button != nil && frames != nil && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        button?.image = frames?[animate ? ConnectingIndicator.frame() : 0]
            ?? Self.statusImage(for: state, presentation: presentation)

        if animate {
            startConnectingAnimation()
        } else {
            connectingTimer?.invalidate()
            connectingTimer = nil
        }
    }

    private func startConnectingAnimation() {
        guard connectingTimer == nil else { return }
        let timer = Timer(timeInterval: ConnectingIndicator.frameInterval, repeats: true) { [weak self] timer in
            guard let self else {
                timer.invalidate()
                return
            }
            MainActor.assumeIsolated { self.advanceConnectingAnimation() }
        }
        connectingTimer = timer
        // 原生菜单追踪期间仍更新图标，避免打开右键菜单时转动卡住。
        RunLoop.main.add(timer, forMode: .common)
        RunLoop.main.add(timer, forMode: .eventTracking)
    }

    private func advanceConnectingAnimation() {
        guard app.selectedConnectionState == .starting,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              let button = statusItem.button else {
            refresh()
            return
        }
        button.image = Self.connectingFrames?[ConnectingIndicator.frame()]
    }

    private static let connectingFrames: [NSImage]? = {
        guard let boat = NSImage(named: "MenuBarIcon.pdf") else { return nil }
        // 保留 20 × 18 点画布，在圆弧和帆边之间留出间距。
        let diameter: CGFloat = 6
        let lineWidth: CGFloat = 1.1
        let radius = (diameter - lineWidth) / 2
        let center = CGPoint(x: boat.size.width - diameter / 2, y: diameter / 2)
        let track = CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
        let label = ConnectionStatusPresentation(state: .starting).title
        return (0..<ConnectingIndicator.frameCount).map { frame in
            let arc = ConnectingIndicator.arc(center: center, radius: radius, frame: frame)
            let image = NSImage(size: boat.size, flipped: true) { bounds in
                guard let context = NSGraphicsContext.current?.cgContext else { return false }
                boat.draw(in: bounds, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
                context.saveGState()
                context.setLineWidth(lineWidth)
                context.setLineCap(.round)
                context.setStrokeColor(red: 0, green: 0, blue: 0, alpha: CGFloat(ConnectingIndicator.trackOpacity))
                context.strokeEllipse(in: track)
                context.setStrokeColor(NSColor.black.cgColor)
                context.addPath(arc)
                context.strokePath()
                context.restoreGState()
                return true
            }
            image.isTemplate = true
            image.accessibilityDescription = label
            return image
        }
    }()

    /// 优先使用连舟状态图标（模板图，由菜单栏自动着色）；资源缺失时退回原有 SF Symbol。
    private static func statusImage(for state: ConnectionState, presentation: ConnectionStatusPresentation) -> NSImage? {
        let resourceName: String
        switch state {
        case .disconnected: resourceName = "MenuBarIcon.pdf"
        case .running: resourceName = "MenuBarIconConnected.pdf"
        case .starting, .stopping, .reconnecting: resourceName = "MenuBarIconConnecting.pdf"
        case .interrupted, .failed: resourceName = "MenuBarIconWarning.pdf"
        }
        let image = NSImage(named: resourceName)
            ?? NSImage(systemSymbolName: presentation.symbolName, accessibilityDescription: presentation.title)
            ?? NSImage(systemSymbolName: "network", accessibilityDescription: presentation.title)
        image?.isTemplate = true
        image?.accessibilityDescription = presentation.title
        return image
    }

    @objc private func showWindow(_ sender: Any?) { showWindowHandler() }
    @objc private func openUpdatePreferences(_ sender: Any?) {
        // 菜单入口只请求打开主窗口的「版本与更新」，不触发安装，也不打开浏览器。
        if let showUpdatePreferencesHandler {
            showUpdatePreferencesHandler()
        } else {
            showWindowHandler()
        }
    }
    @objc private func connect(_ sender: Any?) { app.connect() }
    @objc private func disconnect(_ sender: Any?) { app.disconnect() }
    @objc private func quitApplication(_ sender: Any?) { NSApp.terminate(nil) }
}

@MainActor
private final class StatusMenuHeader: NSView {
    private var tint = NSColor.secondaryLabelColor
    private let icon = NSImageView(frame: NSRect(x: 21, y: 16, width: 17, height: 17))
    private let title = NSTextField(labelWithString: "")
    private let subtitle = NSTextField(labelWithString: "")

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 212, height: 49))
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        addSubview(icon)
        title.font = .systemFont(ofSize: 13, weight: .semibold)
        title.frame = NSRect(x: 55, y: 26, width: 144, height: 17)
        addSubview(title)
        subtitle.font = .systemFont(ofSize: 12)
        subtitle.textColor = .secondaryLabelColor
        subtitle.lineBreakMode = .byTruncatingTail
        subtitle.frame = NSRect(x: 55, y: 9, width: 144, height: 16)
        addSubview(subtitle)
    }

    required init?(coder: NSCoder) { return nil }

    func update(presentation: ConnectionStatusPresentation, profileName: String) {
        let symbol: String
        switch presentation.tone {
        case .secondary: (tint, symbol) = (.secondaryLabelColor, "circle.dashed")
        case .active: (tint, symbol) = (.systemBlue, presentation.symbolName)
        case .success: (tint, symbol) = (.systemGreen, "checkmark.shield")
        case .failure: (tint, symbol) = (.systemRed, "exclamationmark.triangle")
        }
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 15, weight: .medium))
        icon.contentTintColor = tint
        title.stringValue = presentation.title
        subtitle.stringValue = profileName
        setAccessibilityLabel("\(presentation.title) · \(profileName)")
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        tint.withAlphaComponent(0.14).setFill()
        NSBezierPath(roundedRect: NSRect(x: 13, y: 8, width: 33, height: 33), xRadius: 9, yRadius: 9).fill()
    }
}

/// 配置行自行处理点击；普通 NSMenuItem 的动作会让 AppKit 收起整组菜单。
@MainActor
final class StatusProfileMenuRow: NSView {
    private let name: String
    private let onSelect: () -> Void
    private var pressed = false
    private var hovered = false
    private var hoverArea: NSTrackingArea?
    var highlighted = false { didSet { needsDisplay = true } }

    var isCurrent = false {
        didSet {
            setAccessibilityValue(isCurrent ? "当前配置" : "")
            needsDisplay = true
        }
    }

    init(name: String, onSelect: @escaping () -> Void) {
        self.name = name
        self.onSelect = onSelect
        let width = ceil((name as NSString).size(withAttributes: [.font: NSFont.menuFont(ofSize: 0)]).width) + 50
        super.init(frame: NSRect(x: 0, y: 0, width: min(max(width, 160), 280), height: 24))
        autoresizingMask = .width
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(name)
    }

    required init?(coder: NSCoder) { return nil }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseEntered(with event: NSEvent) { hovered = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hovered = false; needsDisplay = true }
    override func mouseDown(with event: NSEvent) { pressed = true }

    override func mouseUp(with event: NSEvent) {
        defer { pressed = false }
        guard pressed, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        onSelect()
    }

    override var acceptsFirstResponder: Bool { true }

    override func keyDown(with event: NSEvent) {
        if ["\r", "\u{3}", " "].contains(event.charactersIgnoringModifiers ?? "") {
            onSelect()
        } else {
            super.keyDown(with: event)
        }
    }

    @objc func selectFromMenu(_ sender: Any?) { onSelect() }

    override func accessibilityPerformPress() -> Bool { onSelect(); return true }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let isHighlighted = hovered || highlighted
        if isHighlighted {
            NSColor.selectedContentBackgroundColor.setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 5, dy: 0), xRadius: 5, yRadius: 5).fill()
        }
        let textColor: NSColor = isHighlighted ? .alternateSelectedControlTextColor : .labelColor
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.menuFont(ofSize: 0), .foregroundColor: textColor,
                                                        .paragraphStyle: style]
        (name as NSString).draw(in: NSRect(x: 34, y: 3, width: bounds.width - 44, height: 18), withAttributes: attributes)
        if isCurrent {
            ("✓" as NSString).draw(at: NSPoint(x: 14, y: 3), withAttributes: attributes)
        }
    }
}
