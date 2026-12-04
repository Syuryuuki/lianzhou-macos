import AppKit
import SwiftUI
import XCTest
@testable import EZ4Connect

final class AppShellTests: XCTestCase {
    func testSecondInstanceWaitsForApplicationLockToRelease() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        var first = try AppInstance.acquire(in: directory)
        XCTAssertNotNil(first)
        XCTAssertNil(try AppInstance.acquire(in: directory))
        first = nil
        XCTAssertNotNil(try AppInstance.acquire(in: directory))
    }

    func testStatusPresentationDescribesEveryConnectionState() {
        let expectations: [(ConnectionState, String, ConnectionStatusTone, String?)] = [
            (.disconnected, "未连接", .secondary, nil),
            (.starting, "正在连接…", .active, "arrow.triangle.2.circlepath"),
            (.running, "已连接", .success, "checkmark"),
            (.stopping, "正在断开…", .active, "hourglass"),
            (.reconnecting, "等待重连…", .active, "arrow.triangle.2.circlepath"),
            (.interrupted, "连接已中断", .failure, "exclamationmark.triangle"),
            (.failed, "连接失败", .failure, "exclamationmark.triangle"),
        ]

        for (state, title, tone, badge) in expectations {
            let presentation = ConnectionStatusPresentation(state: state)
            XCTAssertEqual(presentation.title, title)
            XCTAssertEqual(presentation.tone, tone)
            XCTAssertEqual(presentation.badgeSymbolName, badge)
            XCTAssertEqual(presentation.showsConnectingIndicator, state == .starting)
            XCTAssertFalse(presentation.symbolName.isEmpty)
        }
    }

    func testConnectingIndicatorRepeatsAfterOnePointTwoSeconds() {
        let halfFrame = ConnectingIndicator.frameInterval / 2
        XCTAssertEqual(ConnectingIndicator.frame(at: 0), 0)
        XCTAssertEqual(ConnectingIndicator.frame(at: 0.3 + halfFrame), 9)
        XCTAssertEqual(ConnectingIndicator.frame(at: 0.6 + halfFrame), 18)
        XCTAssertEqual(ConnectingIndicator.frame(at: 1.2 - halfFrame), 35)
        XCTAssertEqual(ConnectingIndicator.frame(at: 1.2), 0)
        XCTAssertEqual(ConnectingIndicator.frame(at: 1.5 + halfFrame), 9)
    }

    @MainActor
    func testStatusIconOpensMenuOnRightClickAndPairsSeparateLeftClicks() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        var menuOpenCount = 0
        var windowOpenCount = 0
        let controller = StatusItemController(app: AppState(directory: directory)) { windowOpenCount += 1 }
        let openMenu = { menuOpenCount += 1 }
        let interval = NSEvent.doubleClickInterval

        func click(at timestamp: TimeInterval, type: NSEvent.EventType = .leftMouseDown,
                   flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: .zero, modifierFlags: flags, timestamp: timestamp,
                                            windowNumber: 0, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        }

        // 真实单击只记录时间戳，不弹菜单；超过系统双击间隔后也不会补弹。
        controller.handleClick(try click(at: 1), openMenu: openMenu)
        XCTAssertEqual(menuOpenCount, 0)
        XCTAssertEqual(windowOpenCount, 0)
        try await Task.sleep(for: .seconds(interval) + .milliseconds(50))
        XCTAssertEqual(menuOpenCount, 0)
        XCTAssertEqual(windowOpenCount, 0)

        // 触控板可能分别送达两个 clickCount=1 事件，按系统间隔配对后只打开一次主窗口。
        let pairStart = 2 + interval
        controller.handleClick(try click(at: pairStart), openMenu: openMenu)
        controller.handleClick(try click(at: pairStart + interval / 2), openMenu: openMenu)
        XCTAssertEqual(windowOpenCount, 1)
        XCTAssertEqual(menuOpenCount, 0)
        try await Task.sleep(for: .seconds(interval) + .milliseconds(50))
        XCTAssertEqual(windowOpenCount, 1)
        XCTAssertEqual(menuOpenCount, 0)

        // 右键立即弹菜单，并中断右击前左击的配对。
        let rightStart = pairStart + interval + 2
        controller.handleClick(try click(at: rightStart), openMenu: openMenu)
        XCTAssertEqual(menuOpenCount, 0)
        controller.handleClick(try click(at: rightStart + interval / 2, type: .rightMouseDown), openMenu: openMenu)
        XCTAssertEqual(menuOpenCount, 1)
        XCTAssertEqual(windowOpenCount, 1)

        // 右击后的左击不会回配到右击前的第一击，只作为新一次单击。
        let leftAfterRight = rightStart + interval / 2 + 0.01
        controller.handleClick(try click(at: leftAfterRight), openMenu: openMenu)
        XCTAssertEqual(menuOpenCount, 1)
        XCTAssertEqual(windowOpenCount, 1)

        // Ctrl+左击、nil 和其他事件都不弹菜单。
        let otherStart = leftAfterRight + interval + 1
        controller.handleClick(try click(at: otherStart, flags: .control), openMenu: openMenu)
        controller.handleClick(nil, openMenu: openMenu)
        controller.handleClick(try click(at: otherStart + 0.01, type: .rightMouseUp), openMenu: openMenu)
        XCTAssertEqual(menuOpenCount, 1)
        XCTAssertEqual(windowOpenCount, 1)
    }

    @MainActor
    func testStatusMenuSwitchesProfilesInPlaceWithoutRebuildingSubmenu() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let core = try FakeCore(#"""
        printf 'VPN client started\n'
        IFS= read -r line
        exit 1
        """#)
        defer { core.remove() }
        let session = ConnectionSession(coreURL: core.url)
        defer { session.disconnect() }
        let app = AppState(directory: directory, session: session)
        var windowOpenCount = 0
        let controller = StatusItemController(app: app) { windowOpenCount += 1 }
        let menu = controller.menu
        func visibleItems() -> [NSMenuItem] { menu.items.filter { !$0.isHidden && !$0.isSeparatorItem } }

        controller.menuNeedsUpdate(menu)
        let empty = visibleItems()
        XCTAssertEqual(empty.map(\.title), ["未连接 · 未选择配置", "连接", "显示主界面", "退出连舟"])
        XCTAssertFalse(empty[1].isEnabled)
        menu.performActionForItem(at: menu.index(of: empty[2]))
        XCTAssertEqual(windowOpenCount, 1)

        app.profile = fixtureProfile()
        app.profile.vpnProtocol = .aTrust
        app.profile.authType = "cas"
        XCTAssertTrue(app.saveProfile(name: "工作 VPN"))
        controller.menuNeedsUpdate(menu)
        XCTAssertFalse(visibleItems().contains { $0.title == "切换配置" })
        XCTAssertTrue(app.saveProfile(name: "备用 VPN", copy: AppState.Draft(profile: app.profile, rememberCredentials: false)))
        controller.menuNeedsUpdate(menu)
        let header = try XCTUnwrap(visibleItems().first?.view)
        let submenu = try XCTUnwrap(visibleItems().first { $0.title == "切换配置" }?.submenu)
        let rows = try submenu.items.map { try XCTUnwrap($0.view as? StatusProfileMenuRow) }
        XCTAssertEqual(submenu.items.map(\.title), ["工作 VPN", "备用 VPN"])
        XCTAssertEqual(rows.map(\.isCurrent), [false, true])
        for index in [0, 1, 0, 1, 0, 0] {
            XCTAssertTrue(rows[index].accessibilityPerformPress())
            XCTAssertTrue(visibleItems().first?.view === header)
            XCTAssertTrue(submenu.items[index].view === rows[index])
            XCTAssertEqual(header.accessibilityLabel(), "未连接 · \(submenu.items[index].title)")
            XCTAssertEqual(rows.map(\.isCurrent), [index == 0, index == 1])
            XCTAssertEqual(app.selectedConnectionState, .disconnected)
        }

        app.connect()
        controller.menuNeedsUpdate(menu)
        XCTAssertEqual(visibleItems()[1].title, "取消连接")
        try await eventually { app.selectedConnectionState == .running }
        controller.menuNeedsUpdate(menu)
        XCTAssertEqual(visibleItems().map(\.title), ["已连接 · 工作 VPN", "断开连接", "显示主界面", "退出连舟"])
        app.disconnect()
        try await eventually { !session.isActive }
        controller.menuNeedsUpdate(menu)
        XCTAssertTrue(visibleItems().contains { $0.title == "切换配置" })
    }

    @MainActor
    func testMainViewNavigationStaysIdleUntilMenuRequestsUpdatePreferences() {
        let navigation = MainViewNavigation()
        XCTAssertNil(navigation.updatePreferencesRequest, "普通打开主窗口不应弹出偏好")
        navigation.showUpdatePreferences()
        XCTAssertNotNil(navigation.updatePreferencesRequest, "菜单入口必须产生一次真实的偏好请求")
    }

    @MainActor
    func testStatusMenuShowsPlainTextUpdateEntryOnlyWhenKnownAndRoutesTheClick() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        // 没有缓存过新版本：菜单不出现更新条目。
        let plainApp = AppState(directory: directory.appendingPathComponent("plain", isDirectory: true))
        let plainController = StatusItemController(app: plainApp, showWindow: {}, showUpdatePreferences: {})
        plainController.menuNeedsUpdate(plainController.menu)
        let plainItems = plainController.menu.items.filter { !$0.isHidden && !$0.isSeparatorItem }
        let baselineTitles = ["未连接 · 未选择配置", "连接", "显示主界面", "退出连舟"]
        XCTAssertEqual(plainItems.map(\.title), baselineTitles)
        XCTAssertFalse(plainItems.contains { $0.title.hasPrefix("发现新版本") })

        // 注入重启缓存版本；状态从注入的 UserDefaults 读取，不碰全局偏好。
        let suiteName = "AppShellTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let installed = UpdateChecker.installedAppVersion()
        XCTAssertFalse(installed.isEmpty, "测试宿主应带可识别的应用版本")
        let knownVersion = "999.999.999"
        let record: [String: Any] = ["installedVersion": installed, "knownVersion": knownVersion]
        defaults.set(try JSONSerialization.data(withJSONObject: record),
                     forKey: "updateCheckRecord.\(UpdateChecker.Architecture.current.rawValue)")

        var windowOpenCount = 0
        var updateOpenCount = 0
        let app = AppState(directory: directory.appendingPathComponent("known", isDirectory: true),
                           updateDefaults: defaults)
        XCTAssertEqual(app.knownUpdateVersion, knownVersion)
        let controller = StatusItemController(
            app: app,
            showWindow: { windowOpenCount += 1 },
            showUpdatePreferences: { updateOpenCount += 1 }
        )
        let menu = controller.menu
        func visibleItems() -> [NSMenuItem] { menu.items.filter { !$0.isHidden && !$0.isSeparatorItem } }

        // 有已知新版：只多出一个原生纯文字条目，插在“显示主界面”之前。
        controller.menuNeedsUpdate(menu)
        let updated = visibleItems()
        let expectedTitles = ["未连接 · 未选择配置", "连接", "发现新版本 \(knownVersion)…", "显示主界面", "退出连舟"]
        XCTAssertEqual(updated.map(\.title), expectedTitles)
        XCTAssertEqual(updated.count, baselineTitles.count + 1, "更新提示只应新增一个菜单项")

        let updateItem = try XCTUnwrap(updated.first { $0.title == "发现新版本 \(knownVersion)…" })
        XCTAssertNil(updateItem.image, "更新条目必须是纯文字，不带图标")
        XCTAssertNil(updateItem.view, "更新条目必须使用原生菜单项")
        XCTAssertFalse(updateItem.isSeparatorItem)
        XCTAssertTrue(updateItem.isEnabled)
        XCTAssertTrue(updated.contains { $0.title == "显示主界面" }, "关键菜单项必须保留")
        XCTAssertTrue(updated.contains { $0.title == "退出连舟" }, "关键菜单项必须保留")
        XCTAssertTrue(updated.contains { $0.title == "连接" }, "关键菜单项必须保留")

        // 点击只请求打开“版本与更新”，不直接开窗、不触发安装或浏览器。
        menu.performActionForItem(at: menu.index(of: updateItem))
        XCTAssertEqual(updateOpenCount, 1)
        XCTAssertEqual(windowOpenCount, 0)
    }

    @MainActor
    func testMinimizingMainWindowKeepsDockIconUntilClose() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let originalPolicy = NSApp.activationPolicy()
        defer { NSApp.setActivationPolicy(originalPolicy) }
        let controller = MainWindowController(app: AppState(directory: directory))
        let window = try XCTUnwrap(controller.window)
        defer { window.orderOut(nil) }

        controller.present(activate: false)
        XCTAssertEqual(NSApp.activationPolicy(), .regular)

        window.miniaturize(nil)
        try await eventually { window.isMiniaturized }
        XCTAssertTrue(window.isMiniaturized)
        // CI 可能缺少 Dock 通知，等窗口最小化后投递同一事件以验证应用的响应。
        NotificationCenter.default.post(name: NSWindow.didMiniaturizeNotification, object: window)
        XCTAssertEqual(NSApp.activationPolicy(), .regular)

        controller.present(activate: false)
        try await eventually { !window.isMiniaturized && window.isVisible }
        XCTAssertFalse(window.isMiniaturized)
        XCTAssertTrue(window.isVisible)
        XCTAssertEqual(NSApp.activationPolicy(), .regular)

        window.performClose(nil)
        XCTAssertFalse(window.isVisible)
        XCTAssertEqual(NSApp.activationPolicy(), .accessory)
    }

    @MainActor
    func testMainWindowReservesExtraHeightForProxyRecovery() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let proposal = CGSize(width: 730, height: 0)
        let normal = MainWindowController(app: AppState(directory: directory))
        let normalHost = try XCTUnwrap(normal.window?.contentViewController as? NSHostingController<MainView>)
        XCTAssertEqual(normalHost.sizeThatFits(in: proposal).height, 500)

        let journal = ProxyJournalStore(directory: directory.appendingPathComponent("SystemProxy"))
        try journal.save(ProxyJournal(schemaVersion: ProxyJournal.currentSchemaVersion,
                                      installID: journal.installID, leaseID: UUID().uuidString,
                                      phase: .prepared, records: []))
        let recovery = MainWindowController(app: AppState(directory: directory))
        let recoveryHost = try XCTUnwrap(recovery.window?.contentViewController as? NSHostingController<MainView>)
        XCTAssertEqual(recoveryHost.sizeThatFits(in: proposal).height, 575)
    }

    @MainActor
    func testLogTextCopiesMultilineSelectionAcrossLiveUpdates() throws {
        let scrollView = LogTextScrollView()
        scrollView.frame.size = CGSize(width: 660, height: 100)
        let textView = try XCTUnwrap(scrollView.documentView as? LogTextView)
        let rightClick = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: .zero,
                                                        modifierFlags: [], timestamp: 0, windowNumber: 0,
                                                        context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        let lines = ["旧日志", "第一行 😀", "第二行", "第三行"]
        let selected = "第一行 😀\n第二行"
        scrollView.update(lines: lines, wraps: true)
        let selection = (textView.string as NSString).range(of: selected)
        textView.setSelectedRange(selection)
        XCTAssertEqual(textView.selectedRange(), selection)

        scrollView.update(lines: lines + ["新增日志"], wraps: true)
        XCTAssertEqual(textView.selectedRange(), selection)
        let longLine = String(repeating: "长日志", count: 60)
        scrollView.update(lines: Array(lines.dropFirst()) + ["新增日志", longLine], wraps: false)
        scrollView.layoutSubtreeIfNeeded()
        XCTAssertEqual(textView.selectedRange(), (textView.string as NSString).range(of: selected))

        XCTAssertFalse(textView.isEditable)
        XCTAssertTrue(textView.isSelectable)
        XCTAssertTrue(scrollView.hasHorizontalScroller)
        XCTAssertGreaterThan(textView.frame.width, scrollView.contentSize.width)
        let clip = scrollView.contentView
        clip.scroll(to: NSPoint(x: 40, y: clip.bounds.minY))
        XCTAssertEqual(clip.bounds.minX, 40)
        let menu = try XCTUnwrap(textView.menu(for: rightClick))
        XCTAssertFalse(menu.allowsContextMenuPlugIns)
        if #available(macOS 15.2, *) {
            XCTAssertFalse(menu.automaticallyInsertsWritingToolsItems)
        }
        menu.update()
        XCTAssertEqual(menu.items.map(\.title), ["复制"])
        let copy = try XCTUnwrap(menu.item(withTitle: "复制"))
        XCTAssertTrue(copy.isEnabled)
        XCTAssertTrue(copy.target === textView)
        XCTAssertEqual(copy.action, #selector(LogTextView.copy(_:)))
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        textView.copySelection(to: pasteboard)
        XCTAssertEqual(pasteboard.string(forType: .string), selected)

        scrollView.update(lines: [], wraps: true)
        XCTAssertEqual(textView.string, "")
        XCTAssertEqual(textView.selectedRange().length, 0)
        XCTAssertNil(textView.menu(for: rightClick))
        XCTAssertFalse(scrollView.hasHorizontalScroller)
    }

    @MainActor
    func testLogsAndStateStayWithTheProfileThatProducedThem() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let fake = try FakeCore(#"""
        printf 'first-profile-only-line\n' >&2
        exit 1
        """#)
        defer { fake.remove() }
        let session = ConnectionSession(coreURL: fake.url)
        defer { session.disconnect() }
        let store = ProfileStore(
            directory: root.appendingPathComponent("store", isDirectory: true),
            keychain: FakeKeychain()
        )
        let app = AppState(
            directory: root.appendingPathComponent("app", isDirectory: true),
            session: session,
            store: store
        )

        app.profile = fixtureProfile()
        app.profile.username = "offline-user"
        app.profile.password = "{{SECRET_vk6b2mdv}}"
        app.profileName = "甲"
        XCTAssertTrue(app.saveProfile())
        let firstID = try XCTUnwrap(app.profileID)

        app.connect()
        try await eventually { app.selectedConnectionState == .failed }
        let firstLogs = app.selectedLogs
        XCTAssertTrue(firstLogs.contains { $0.contains("first-profile-only-line") })
        let firstError = try XCTUnwrap(app.selectedConnectionError)

        app.newProfile()
        XCTAssertEqual(app.selectedConnectionState, .disconnected)
        XCTAssertTrue(app.selectedLogs.isEmpty)
        XCTAssertNil(app.selectedConnectionError)

        app.chooseProfile(firstID)
        XCTAssertEqual(app.selectedConnectionState, .failed)
        XCTAssertEqual(app.selectedLogs, firstLogs)
        XCTAssertEqual(app.selectedConnectionError, firstError)

        app.clearSelectedLogs()
        XCTAssertTrue(app.selectedLogs.isEmpty)
        XCTAssertEqual(app.selectedConnectionState, .failed)
    }

    @MainActor
    func testFirstSaveKeepsDraftLogsAndSaveAsStartsEmpty() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let fake = try FakeCore(#"""
        printf 'draft-only-line\n' >&2
        exit 1
        """#)
        defer { fake.remove() }
        let session = ConnectionSession(coreURL: fake.url)
        defer { session.disconnect() }
        let store = ProfileStore(
            directory: root.appendingPathComponent("store", isDirectory: true),
            keychain: FakeKeychain()
        )
        let app = AppState(
            directory: root.appendingPathComponent("app", isDirectory: true),
            session: session,
            store: store
        )

        app.profile = fixtureProfile()
        app.profile.username = "draft-user"
        app.profile.password = "{{SECRET_wwm4kr3g}}"
        app.profileName = "草稿"

        app.connect()
        try await eventually { app.selectedConnectionState == .failed }
        let logs = app.selectedLogs
        XCTAssertTrue(logs.contains { $0.contains("draft-only-line") })

        XCTAssertTrue(app.saveProfile())
        let savedID = try XCTUnwrap(app.profileID)
        XCTAssertEqual(app.selectedConnectionState, .failed)
        XCTAssertEqual(app.selectedLogs, logs)

        let draft = AppState.Draft(profile: app.profile, rememberCredentials: app.rememberCredentials)
        XCTAssertTrue(app.saveProfile(name: "副本", copy: draft))
        let copyID = try XCTUnwrap(app.profileID)
        XCTAssertNotEqual(copyID, savedID)
        XCTAssertEqual(app.selectedConnectionState, .disconnected)
        XCTAssertTrue(app.selectedLogs.isEmpty)
        XCTAssertNil(app.selectedConnectionError)

        app.chooseProfile(savedID)
        XCTAssertEqual(app.selectedConnectionState, .failed)
        XCTAssertEqual(app.selectedLogs, logs)

        app.deleteProfile(savedID)
        XCTAssertNotEqual(app.profileID, savedID)
        XCTAssertEqual(app.selectedConnectionState, .disconnected)
        XCTAssertTrue(app.selectedLogs.isEmpty)
    }

    @MainActor
    func testConnectionOptionsSavePerProfileWithoutPersistingDraftEdits() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProfileStore(
            directory: root.appendingPathComponent("store", isDirectory: true),
            keychain: FakeKeychain()
        )
        let app = AppState(directory: root.appendingPathComponent("app", isDirectory: true), store: store)

        app.profile = fixtureProfile()
        app.profile.behavior.keepAliveURL = "https://keepalive.example.invalid"
        app.profile.behavior.updateBestNodesInterval = 42
        app.profile.behavior.autoDetectInterface = true
        app.profileName = "甲"
        XCTAssertTrue(app.saveProfile())
        let firstID = try XCTUnwrap(app.profileID)
        let firstBaseline = try store.load(firstID)

        // 草稿上的开关只改内存值，不写索引。
        app.newProfile()
        app.profile = fixtureProfile()
        app.profileName = "乙"
        app.setConnectionOption(\.networkReconnect, value: true)
        XCTAssertTrue(app.profile.networkReconnect)
        XCTAssertEqual(store.profiles.count, 1)
        app.setConnectionOption(\.networkReconnect, value: false)
        XCTAssertTrue(app.saveProfile())
        let secondID = try XCTUnwrap(app.profileID)
        XCTAssertNotEqual(firstID, secondID)

        // 两个重连开关和两份配置互不影响。
        app.chooseProfile(firstID)
        app.setConnectionOption(\.networkReconnect, value: true)
        XCTAssertTrue(app.profile.networkReconnect)
        XCTAssertFalse(app.profile.autoReconnect)

        app.chooseProfile(secondID)
        XCTAssertFalse(app.profile.networkReconnect)
        app.setConnectionOption(\.autoReconnect, value: true)
        XCTAssertTrue(app.profile.autoReconnect)
        XCTAssertFalse(app.profile.networkReconnect)

        // 快速开关只写对应布尔值，不保存当前界面上未保存的名称和服务器草稿。
        app.chooseProfile(firstID)
        app.profile.server = "unsaved.example.invalid"
        app.profileName = "未保存"
        app.setConnectionOption(\.autoReconnect, value: true)
        app.setConnectionOption(\.behavior.disableKeepAlive, value: true)
        XCTAssertTrue(app.profile.networkReconnect)
        XCTAssertTrue(app.profile.autoReconnect)
        XCTAssertTrue(app.profile.behavior.disableKeepAlive)
        XCTAssertEqual(app.profile.behavior.keepAliveURL, "https://keepalive.example.invalid")
        XCTAssertEqual(app.profile.server, "unsaved.example.invalid")
        XCTAssertEqual(app.profileName, "未保存")

        // 保活开关落盘时只改这一个布尔值，保活地址和其他选项都原样保留。
        var expectedFirst = firstBaseline
        expectedFirst.networkReconnect = true
        expectedFirst.autoReconnect = true
        expectedFirst.behavior.disableKeepAlive = true
        let reloadedFirst = try store.load(firstID)
        XCTAssertEqual(reloadedFirst, expectedFirst)
        XCTAssertEqual(reloadedFirst.behavior.keepAliveURL, "https://keepalive.example.invalid")
        XCTAssertEqual(reloadedFirst.behavior.updateBestNodesInterval, 42)
        XCTAssertEqual(reloadedFirst.behavior.autoDetectInterface, true)
        XCTAssertEqual(reloadedFirst.server, "vpn.example.invalid")
        XCTAssertEqual(store.profiles.first { $0.id == firstID }?.name, "甲")
        XCTAssertEqual(store.activeID, firstID)

        let reloadedSecond = try store.load(secondID)
        XCTAssertFalse(reloadedSecond.networkReconnect)
        XCTAssertTrue(reloadedSecond.autoReconnect)
        XCTAssertFalse(reloadedSecond.behavior.disableKeepAlive)
        XCTAssertEqual(reloadedSecond.behavior.keepAliveURL, "")
        XCTAssertEqual(store.profiles.first { $0.id == secondID }?.name, "乙")
    }
}
