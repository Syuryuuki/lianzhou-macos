import SwiftUI

/// 主窗口的小型导航入口：外部只请求“打开版本与更新”，由 MainView 合并进唯一的弹层状态，
/// 避免额外通知带来的竞态。
@MainActor
final class MainViewNavigation: ObservableObject {
    /// 初始为空：普通打开主窗口不会弹出任何偏好；只有菜单请求才会生成标识。
    @Published private(set) var updatePreferencesRequest: UUID?

    func showUpdatePreferences() {
        updatePreferencesRequest = UUID()
    }
}

@MainActor
struct MainView: View {
    private enum Selection: Hashable {
        case saved(UUID)
        case draft
    }

    private enum Panel: Hashable, Identifiable {
        case editor(UUID?), preferences, importLegacy, saveAs, authentication(UUID)

        var id: Self { self }

        var editsProfile: Bool {
            switch self {
            case .editor, .importLegacy, .saveAs: true
            case .preferences, .authentication: false
            }
        }
    }

    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var app: AppState
    @ObservedObject private var session: ConnectionSession
    @ObservedObject private var store: ProfileStore
    @ObservedObject private var proxy: SystemProxyController
    @ObservedObject private var navigation: MainViewNavigation

    @State private var panel: Panel?
    @State private var handledNavigationRequest: UUID?
    @State private var updatePreferencesRequest: UUID?
    @State private var copyDraft: AppState.Draft?
    @State private var newProfileName = ""
    @State private var showsLogs = false

    init(app: AppState, navigation: MainViewNavigation) {
        self.app = app
        self.navigation = navigation
        session = app.session
        store = app.store
        proxy = app.proxy
    }

    var body: some View {
        HSplitView {
            sidebar
                .frame(minWidth: 176, idealWidth: 200, maxWidth: 208, maxHeight: .infinity)
            Group {
                if currentSelection == nil {
                    emptyDetail
                } else {
                    profileDetail
                }
            }
            .frame(minWidth: 450, maxWidth: .infinity, maxHeight: .infinity)
        }
        // 代理待恢复时，主窗口需要容纳恢复提示、连接错误和日志工具栏。
        .frame(minWidth: 730, minHeight: proxy.status == .recoveryNeeded ? 575 : 500)
        .background(colorScheme == .light
                    ? Color(red: 246.0 / 255, green: 247.0 / 255, blue: 249.0 / 255)
                    : Color(nsColor: .windowBackgroundColor))
        .sheet(item: presentedPanel) { selection in
            panelContent(selection)
                .alert(item: $app.notice, content: alert)
        }
        .alert(item: mainNotice, content: alert)
        .onChange(of: navigation.updatePreferencesRequest) { request in
            if let request { openRequestedPreferences(request) }
        }
        .onAppear {
            if let request = navigation.updatePreferencesRequest { openRequestedPreferences(request) }
        }
        .onChange(of: session.prompt?.id) { id in
            if id != nil { closePanel() }
        }
        .onChange(of: app.profileID) { id in
            switch panel {
            case .editor(let editingID) where editingID != id:
                closePanel()
            case .saveAs:
                closePanel()
            default:
                break
            }
        }
        .onChange(of: session.isActive) { active in
            if active, panel?.editsProfile == true { closePanel() }
        }
        .onChange(of: app.profile.server) { _ in app.clearAuthenticationMethods() }
        .onChange(of: app.profile.serverPort) { _ in app.clearAuthenticationMethods() }
        .onChange(of: app.profile.vpnProtocol) { _ in app.clearAuthenticationMethods() }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("配置")
                    .font(.title3.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                Button(action: createProfile) {
                    Label("新建配置", systemImage: "plus")
                        .labelStyle(.iconOnly)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("新建配置")
                .help("新建配置（⌘N）")
                .keyboardShortcut("n", modifiers: .command)
                .disabled(!app.canEditProfile)
            }
            .padding(.horizontal, 14)
            .padding(.top, 17)
            .padding(.bottom, 11)

            if !store.profiles.isEmpty || currentSelection == .draft {
                List(selection: sidebarSelection) {
                    if currentSelection == .draft {
                        profileRow(title: profileTitle, subtitle: app.usesLegacyOverride ? "旧版配置" : "未保存",
                                   selected: true)
                            .tag(Selection.draft)
                    }
                    ForEach(store.profiles) { profile in
                        let selected = app.profileID == profile.id
                        profileRow(title: selected ? profileTitle : profile.name,
                                   subtitle: protocolTitle(selected ? app.profile.vpnProtocol : profile.vpnProtocol),
                                   selected: selected)
                            .tag(Selection.saved(profile.id))
                    }
                }
                .listStyle(.sidebar)
                .scrollContentBackground(.hidden)
                .accessibilityLabel("配置列表")
                .disabled(!app.canEditProfile)
            } else {
                Spacer(minLength: 0)
            }

            Divider()
            VStack(alignment: .leading, spacing: 12) {
                Button {
                    panel = .importLegacy
                } label: {
                    Label("导入旧配置", systemImage: "square.and.arrow.down")
                }
                .disabled(!app.canEditProfile)
                Button {
                    panel = .preferences
                } label: {
                    Label("应用偏好", systemImage: "gearshape")
                }
                .keyboardShortcut(",", modifiers: .command)
                .disabled(session.prompt != nil || app.isQuitting)
            }
            .buttonStyle(.plain)
            .font(.callout)
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
        }
        .background(colorScheme == .light
                    ? Color(red: 237.0 / 255, green: 240.0 / 255, blue: 244.0 / 255)
                    : Color(nsColor: .underPageBackgroundColor))
    }

    private func profileRow(title: String, subtitle: String, selected: Bool) -> some View {
        HStack(spacing: 9) {
            Image(systemName: "network")
                .font(.system(size: 15, weight: .medium))
                .frame(width: 21)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            if selected && session.isActive {
                Image(systemName: connectionState == .running ? "checkmark.circle.fill" : "circle.dotted")
                    .font(.caption)
                    .foregroundStyle(status.tone.color)
                    .accessibilityLabel(status.title)
            }
        }
        .padding(.vertical, 5)
        .help(title)
        .accessibilityElement(children: .combine)
    }

    private var currentSelection: Selection? {
        if let id = app.profileID { return .saved(id) }
        if !app.hasEmptyDraft || panel == .editor(nil) { return .draft }
        return nil
    }

    private var sidebarSelection: Binding<Selection?> {
        Binding(get: { currentSelection }, set: { selection in
            if case .saved(let id) = selection { app.chooseProfile(id) }
        })
    }

    private func createProfile() {
        guard app.canEditProfile, panel == nil else { return }
        app.newProfile()
        panel = .editor(nil)
    }

    private func editProfile() {
        guard app.canEditProfile else { return }
        panel = .editor(app.profileID)
    }

    private var emptyDetail: some View {
        VStack(spacing: 0) {
            if proxy.status != .inactive {
                HStack {
                    if proxy.status == .recoveryNeeded { proxyRecovery }
                    Spacer()
                    proxyMenu
                }
                .padding(24)
            }
            VStack(alignment: .leading, spacing: 13) {
                AppIconView(size: 70)
                Text("添加 VPN 配置")
                    .font(.system(size: 29, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Text("填写服务器和登录方式，保存后就能在左侧切换。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 10) {
                    Button("新建配置", action: createProfile)
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                    Button("导入旧配置") { panel = .importLegacy }
                        .buttonStyle(.bordered)
                }
                .controlSize(.large)
                .disabled(!app.canEditProfile)
                .padding(.top, 5)
            }
            .frame(maxWidth: 390, alignment: .leading)
            .padding(26)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var profileDetail: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 12) {
                detailHeader
                connectionOverview { showsLogs = true }
                connectionOptions
                if !server.isEmpty || proxy.status != .inactive {
                    proxySummary
                }
                Divider()
            }
            .fixedSize(horizontal: false, vertical: true)

            ConnectionLogView(
                lines: app.selectedLogs,
                directory: app.logDirectory,
                onClear: app.clearSelectedLogs,
                isExpanded: $showsLogs
            )
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var detailHeader: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 5) {
                Text(profileTitle)
                    .font(.system(size: 24, weight: .semibold))
                    .lineLimit(1)
                    .help(profileTitle)
                    .accessibilityAddTraits(.isHeader)
                Text(protocolTitle(app.profile.vpnProtocol))
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.secondary)
                if server.isEmpty {
                    Text("尚未填写服务器")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } else {
                    Text(serverEndpoint)
                        .font(.system(.callout, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(serverEndpoint)
                }
            }
            .layoutPriority(1)
            Spacer(minLength: 0)
            profileActions
        }
    }

    private var profileActions: some View {
        HStack(spacing: 8) {
            Button("编辑配置", action: editProfile)
                .buttonStyle(.bordered)
            profileMenu
        }
        .fixedSize()
        .disabled(!app.canEditProfile)
    }

    private var profileMenu: some View {
        Menu {
            Button("另存为…") {
                copyDraft = AppState.Draft(profile: app.profile, rememberCredentials: app.rememberCredentials)
                newProfileName = "\(profileTitle)副本"
                panel = .saveAs
            }
            if app.profile.vpnProtocol == .aTrust {
                Menu("设备管理") {
                    Button("授信此设备") { app.setDeviceTrusted(true) }
                    Button("取消设备授信") { app.setDeviceTrusted(false) }
                    Button("清除设备数据…", role: .destructive, action: confirmDeviceDataRemoval)
                }
            }
            Button("删除配置…", role: .destructive, action: confirmProfileRemoval)
                .disabled(app.profileID == nil)
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 13, weight: .semibold))
                .frame(width: 32, height: 30)
                .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .accessibilityLabel("配置操作")
        .help("配置操作")
    }

    private func connectionOverview(showLogs: @escaping () -> Void) -> some View {
        let error = session.isActive ? nil : app.selectedConnectionError
        let canShowLogs = (error != nil || connectionState == .failed || connectionState == .interrupted)
            && !app.selectedLogs.isEmpty

        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 12) {
                statusIcon
                VStack(alignment: .leading, spacing: 4) {
                    Text(status.title)
                        .font(.headline)
                    if let description = statusDetail {
                        Text(description)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(minHeight: 42, alignment: .leading)
                Spacer(minLength: 0)
                connectionAction
                    .controlSize(.large)
                    .fixedSize()
                    .frame(width: 104, height: 42)
            }
            if proxy.status == .recoveryNeeded || error != nil || canShowLogs {
                Divider()
            }
            if proxy.status == .recoveryNeeded {
                proxyRecovery
            }
            if error != nil || canShowLogs {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    if let error {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(Color(nsColor: .systemRed))
                            .accessibilityHidden(true)
                        Text(verbatim: error)
                            .font(.callout)
                            .textSelection(.enabled)
                            .lineLimit(3)
                            .fixedSize(horizontal: false, vertical: true)
                            .help(error)
                    }
                    Spacer(minLength: 0)
                    if canShowLogs {
                        Button("查看日志", action: showLogs)
                            .fixedSize()
                    }
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(statusBackground, in: RoundedRectangle(cornerRadius: 10))
        .overlay {
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 1)
                .allowsHitTesting(false)
        }
    }

    private var connectionOptions: some View {
        let network = Toggle("切换网络后重连", isOn: connectionOptionBinding(\.networkReconnect))
            .fixedSize()
        let retry = Toggle("连接失败时自动重试", isOn: connectionOptionBinding(\.autoReconnect))
            .fixedSize()
        let keepAlive = Toggle("定时保活", isOn: Binding(
            get: { !app.profile.behavior.disableKeepAlive },
            set: { app.setConnectionOption(\.behavior.disableKeepAlive, value: !$0) }
        ))
        .fixedSize()

        return VStack(alignment: .leading, spacing: 8) {
            Text("连接设置")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 18) {
                    network
                    retry
                    keepAlive
                }
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 18) {
                        network
                        retry
                    }
                    keepAlive
                }
                VStack(alignment: .leading, spacing: 8) {
                    network
                    HStack(spacing: 18) {
                        retry
                        keepAlive
                    }
                }
                VStack(alignment: .leading, spacing: 8) {
                    network
                    retry
                    keepAlive
                }
            }
            .font(.callout)
            .controlSize(.small)
            .toggleStyle(.switch)
            .disabled(!app.canEditProfile)
            .help(session.isActive ? "断开连接后可修改" : "设置用于下次连接")
        }
    }

    private func connectionOptionBinding(_ keyPath: WritableKeyPath<ConnectionProfile, Bool>) -> Binding<Bool> {
        Binding(get: { app.profile[keyPath: keyPath] }, set: { app.setConnectionOption(keyPath, value: $0) })
    }

    private var proxyRecovery: some View {
        HStack(spacing: 10) {
            Label {
                Text("恢复上次的系统代理设置后才能连接。")
                    .font(.callout.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(Color(nsColor: .systemOrange))
                    .accessibilityHidden(true)
            }
            Spacer(minLength: 0)
            Button("恢复系统代理", action: app.restoreProxy)
                .disabled(app.isChangingProxy)
                .fixedSize()
        }
    }

    private var statusBackground: Color {
        colorScheme == .light ? .white : Color(nsColor: .controlBackgroundColor)
    }

    private var statusIcon: some View {
        AppIconView(size: 42)
            .overlay(alignment: .bottomTrailing) {
                if let badgeSymbolName = status.badgeSymbolName {
                    statusBadge(badgeSymbolName)
                }
            }
            .accessibilityHidden(true)
    }

    private func statusBadge(_ symbolName: String) -> some View {
        Group {
            if status.showsConnectingIndicator {
                ConnectingStatusRing()
            } else {
                Image(systemName: symbolName)
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.white)
            }
        }
        .frame(width: 16, height: 16)
        .background(status.tone.color, in: Circle())
        .overlay {
            Circle().strokeBorder(statusBackground, lineWidth: 1.5)
        }
        .offset(x: 2, y: 2)
        .accessibilityHidden(true)
    }

    private var statusDetail: String? {
        if app.isChangingProxy { return "正在处理系统代理…" }
        if app.isUsingCoreUtility { return "正在执行设备或认证操作…" }
        switch connectionState {
        case .disconnected, .failed, .interrupted:
            if app.profile.tunnel.enabled { return "请先在高级设置中关闭 TUN。" }
            if server.isEmpty { return "请在配置中填写服务器和登录方式。" }
            if !app.hasConnectionDetails { return "请检查登录信息和端口。" }
            return nil
        case .running:
            if proxy.status == .active { return "系统代理已启用" }
            return app.proxyAddresses.isEmpty ? "代理端口由系统分配" : "本地代理可用"
        case .starting, .stopping, .reconnecting:
            return nil
        }
    }

    @ViewBuilder
    private var connectionAction: some View {
        switch connectionState {
        case .disconnected, .failed, .interrupted:
            if app.canEditProfile && !app.hasConnectionDetails && proxy.status != .recoveryNeeded {
                Button(action: editProfile) {
                    Text("补全配置").frame(minWidth: 64)
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            } else {
                Button(action: app.connect) {
                    Text(connectionState == .disconnected ? "连接" : "重新连接").frame(minWidth: 64)
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!app.canConnect)
            }
        case .starting, .reconnecting, .running:
            Button(action: app.disconnect) {
                Text(connectionState == .running ? "断开连接" : "取消连接").frame(minWidth: 64)
            }
            .buttonStyle(.bordered)
        case .stopping:
            ProgressView()
                .controlSize(.small)
                .accessibilityLabel("正在断开")
        }
    }

    private var proxySummary: some View {
        let addresses = app.proxyAddresses
        let liveAddresses = addresses.split(separator: "\n")

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("本地代理")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                if connectionState != .running, !server.isEmpty {
                    Text("已配置")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if !addresses.isEmpty {
                    Button {
                        copyToClipboard(addresses)
                    } label: {
                        Label("复制地址", systemImage: "doc.on.doc")
                    }
                }
                if connectionState == .running || proxy.status != .inactive { proxyMenu }
            }
            if !server.isEmpty {
                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
                    proxyEndpoint("HTTP", port: app.profile.httpPort, liveAddresses: liveAddresses)
                    proxyEndpoint("SOCKS5", port: app.profile.socksPort, liveAddresses: liveAddresses)
                }
            }
        }
        .controlSize(.small)
    }

    private func proxyEndpoint(_ scheme: String, port: Int, liveAddresses: [Substring]) -> some View {
        let prefix = "\(scheme.lowercased())://"
        let liveAddress = liveAddresses.first(where: { $0.hasPrefix(prefix) })
            .map { String($0.dropFirst(prefix.count)) }
        let configuredAddress = switch port {
        case 0: "动态分配"
        case 1...65535 where connectionState == .running: "无可用地址"
        case 1...65535: "127.0.0.1:\(port.formatted(.number.grouping(.never)))"
        default: "端口无效"
        }
        return GridRow(alignment: .firstTextBaseline) {
            Text(scheme)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
            Group {
                if let liveAddress {
                    Text(liveAddress).textSelection(.enabled)
                } else {
                    Text(configuredAddress).foregroundStyle(.secondary)
                }
            }
            .font(.system(.callout, design: .monospaced))
        }
    }

    private var proxyMenu: some View {
        Menu("系统代理") {
            Button("设为系统代理") { app.enableProxy() }
                .disabled(connectionState != .running || proxy.status != .inactive || app.isChangingProxy)
            Button(proxy.status == .recoveryNeeded ? "恢复上次代理设置" : "恢复系统代理", action: app.restoreProxy)
                .disabled((proxy.status != .active && proxy.status != .recoveryNeeded) || app.isChangingProxy)
            if let url = URL(string: "x-apple.systempreferences:com.apple.NetworkSettings") {
                Link("打开网络设置", destination: url)
            }
        }
        .fixedSize()
    }

    private var connectionState: ConnectionState { app.selectedConnectionState }

    private var status: ConnectionStatusPresentation { ConnectionStatusPresentation(state: connectionState) }

    private var server: String { app.profile.server.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var profileTitle: String {
        let name = app.profileName.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? "未命名配置" : name
    }

    private var serverEndpoint: String {
        let host = server.contains(":") && !server.hasPrefix("[") ? "[\(server)]" : server
        let port = app.profile.serverPort == 0 ? 443 : app.profile.serverPort
        return "\(host):\(port)"
    }

    private func protocolTitle(_ vpnProtocol: VPNProtocol) -> String {
        vpnProtocol == .easyConnect ? "EasyConnect" : "aTrust"
    }

    private var presentedPanel: Binding<Panel?> {
        Binding(get: { session.prompt.map { .authentication($0.id) } ?? panel }, set: { _ in closePanel() })
    }

    private var mainNotice: Binding<AppState.Notice?> {
        Binding(get: { presentedPanel.wrappedValue == nil ? app.notice : nil }, set: { app.notice = $0 })
    }

    @ViewBuilder
    private func panelContent(_ selection: Panel) -> some View {
        switch selection {
        case .editor:
            ConnectionEditorView(app: app, onClose: closePanel)
        case .preferences:
            AppPreferencesView(app: app, store: store, loginItem: app.loginItem,
                               showsUpdatesFirst: updatePreferencesRequest != nil, onClose: closePanel)
                .id(updatePreferencesRequest)
        case .importLegacy:
            LegacyImportSheet(store: store, onImported: app.didImportProfiles, onClose: closePanel)
        case .saveAs:
            saveAsSheet
        case .authentication(let id):
            SessionAuthenticationPanel(session: session, promptID: id)
                .id(id)
                .interactiveDismissDisabled()
        }
    }

    private func closePanel() {
        panel = nil
        updatePreferencesRequest = nil
        copyDraft = nil
    }

    /// 认证、代理恢复和其他弹层优先；普通偏好已打开时也可切到更新区。
    private func openRequestedPreferences(_ request: UUID) {
        guard handledNavigationRequest != request else { return }
        handledNavigationRequest = request
        guard session.prompt == nil, proxy.status != .recoveryNeeded, app.notice == nil,
              panel == nil || panel == .preferences else { return }
        updatePreferencesRequest = request
        panel = .preferences
    }

    private var saveAsSheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("另存连接配置").font(.headline)
            TextField("配置名称", text: $newProfileName)
            HStack {
                Spacer()
                Button("取消", role: .cancel, action: closePanel).keyboardShortcut(.cancelAction)
                Button("另存") {
                    if let copyDraft, app.saveProfile(name: newProfileName, copy: copyDraft) { closePanel() }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(newProfileName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !app.canEditProfile)
            }
        }
        .padding(20)
        .frame(width: 340)
    }

    private func confirmProfileRemoval() {
        guard let saved = store.profiles.first(where: { $0.id == app.profileID }) else { return }
        app.notice = AppState.Notice(title: "删除“\(saved.name)”？",
                                     message: "对应的已保存凭据和设备数据也会一并删除。",
                                     actionTitle: "删除配置", action: { app.deleteProfile(saved.id) })
    }

    private func confirmDeviceDataRemoval() {
        let profileID = app.profileID
        app.notice = AppState.Notice(title: "清除此配置的设备数据？",
                                     message: "下次连接时可能需要重新认证。",
                                     actionTitle: "清除设备数据", action: {
            if app.profileID == profileID { app.clearDeviceData() }
        })
    }

    private func alert(_ notice: AppState.Notice) -> Alert {
        if let title = notice.actionTitle, let action = notice.action {
            return Alert(title: Text(notice.title), message: Text(notice.message),
                         primaryButton: .default(Text(title), action: action), secondaryButton: .cancel(Text("取消")))
        }
        return Alert(title: Text(notice.title), message: Text(notice.message), dismissButton: .default(Text("好")))
    }
}

private struct ConnectingStatusRing: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let diameter: CGFloat = 9
        let lineWidth: CGFloat = 1.25
        let center = CGPoint(x: diameter / 2, y: diameter / 2)
        Circle()
            .strokeBorder(.white.opacity(ConnectingIndicator.trackOpacity), lineWidth: lineWidth)
            .overlay {
                TimelineView(.animation(minimumInterval: ConnectingIndicator.frameInterval, paused: reduceMotion)) { _ in
                    let frame = reduceMotion ? 0 : ConnectingIndicator.frame()
                    let arc = ConnectingIndicator.arc(center: center, radius: (diameter - lineWidth) / 2, frame: frame)
                    Path(arc).stroke(.white, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                }
            }
            .frame(width: diameter, height: diameter)
    }
}

@MainActor
private struct ConnectionLogView: View {
    let lines: [String]
    let directory: URL
    let onClear: () -> Void
    @Binding var isExpanded: Bool

    @State private var wraps = true

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                isExpanded.toggle()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Text("连接日志")
                        .font(.headline)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("连接日志")
            .accessibilityValue(isExpanded ? "已展开" : "已折叠")
            .accessibilityAddTraits(.isHeader)

            if isExpanded { logContent }
        }
    }

    private var logContent: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                Toggle("自动换行", isOn: $wraps).toggleStyle(.checkbox)
                Spacer(minLength: 0)
                Button("复制全部") { copyToClipboard(lines.joined(separator: "\n")) }
                    .disabled(lines.isEmpty)
                    .accessibilityLabel("复制全部日志")
                Button("清空", action: onClear)
                    .disabled(lines.isEmpty)
                    .accessibilityLabel("清空显示的日志")
                Button {
                    NSWorkspace.shared.open(directory)
                } label: {
                    Label("日志文件夹", systemImage: "folder")
                }
            }
            SelectableLogText(lines: lines, wraps: wraps)
                .overlay(alignment: .topLeading) {
                    if lines.isEmpty {
                        Text("暂无连接日志")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .padding(12)
                            .allowsHitTesting(false)
                    }
                }
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
                .clipShape(RoundedRectangle(cornerRadius: 8))
        }
        .controlSize(.small)
    }
}

@MainActor
private struct SelectableLogText: NSViewRepresentable {
    let lines: [String]
    let wraps: Bool

    func makeNSView(context: Context) -> LogTextScrollView { LogTextScrollView() }

    func updateNSView(_ scrollView: LogTextScrollView, context: Context) {
        scrollView.update(lines: lines, wraps: wraps)
    }
}

@MainActor
final class LogTextScrollView: NSScrollView {
    private let textView = LogTextView(usingTextLayoutManager: false)
    private var lines: [String] = []
    private var scrollsToEnd = false
    private let textAttributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular),
        .foregroundColor: NSColor.textColor,
    ]

    init() {
        super.init(frame: .zero)
        drawsBackground = false
        hasVerticalScroller = true
        autohidesScrollers = true
        textView.drawsBackground = false
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.isAutomaticLinkDetectionEnabled = false
        textView.isVerticallyResizable = true
        textView.textContainerInset = NSSize(width: 12, height: 12)
        textView.textContainer?.lineFragmentPadding = 0
        textView.setAccessibilityLabel("当前配置的连接日志")
        documentView = textView
        setWrapping(true)
    }

    required init?(coder: NSCoder) { return nil }

    func update(lines newLines: [String], wraps: Bool) {
        if hasHorizontalScroller == wraps { setWrapping(wraps) }
        guard newLines != lines, let storage = textView.textStorage else { return }

        let selection = textView.selectedRange()
        // 日志达到上限时会丢弃最早的行。保留仍在缓冲区里的选字。
        let firstKeptLine = lines.indices.first { index in
            let suffix = lines[index...]
            return newLines.count >= suffix.count && newLines.prefix(suffix.count).elementsEqual(suffix)
        } ?? lines.endIndex
        let keptCount = lines.count - firstKeptLine
        let removedLength = keptCount == 0 ? storage.length : lines.prefix(firstKeptLine).reduce(0) {
            $0 + $1.utf16.count + 1
        }
        let addedLines = newLines.dropFirst(keptCount)
        let separator = keptCount > 0 && !addedLines.isEmpty ? "\n" : ""
        let addedText = NSAttributedString(string: separator + addedLines.joined(separator: "\n"),
                                           attributes: textAttributes)
        storage.beginEditing()
        storage.deleteCharacters(in: NSRange(location: 0, length: removedLength))
        storage.append(addedText)
        storage.endEditing()
        lines = newLines
        needsLayout = true

        if selection.length > 0, NSMaxRange(selection) > removedLength {
            let start = max(0, selection.location - removedLength)
            let end = NSMaxRange(selection) - removedLength
            let retained = NSRange(location: start, length: end - start)
            textView.setSelectedRange(retained)
            if removedLength > 0 { textView.scrollRangeToVisible(retained) }
        } else {
            textView.setSelectedRange(NSRange(location: 0, length: 0))
            scrollsToEnd = true
        }
    }

    override func layout() {
        super.layout()
        guard contentSize.height > 0, let container = textView.textContainer,
              let manager = textView.layoutManager else { return }
        if hasHorizontalScroller || scrollsToEnd {
            manager.ensureLayout(for: container)
        }
        if hasHorizontalScroller {
            let width = ceil(manager.usedRect(for: container).maxX) + 2 * textView.textContainerInset.width
            let size = NSSize(width: max(contentSize.width, width), height: textView.frame.height)
            if textView.frame.size != size { textView.setFrameSize(size) }
        }
        guard scrollsToEnd else { return }
        scrollsToEnd = false
        guard textView.selectedRange().length == 0 else { return }
        let bottom = max(0, textView.frame.height - contentSize.height)
        contentView.scroll(to: NSPoint(x: contentView.bounds.minX, y: bottom))
        reflectScrolledClipView(contentView)
    }

    private func setWrapping(_ wraps: Bool) {
        hasHorizontalScroller = !wraps
        textView.isHorizontallyResizable = !wraps
        textView.autoresizingMask = wraps ? [.width] : []
        textView.textContainer?.widthTracksTextView = wraps
        textView.textContainer?.heightTracksTextView = false
        textView.textContainer?.containerSize = NSSize(width: wraps ? contentSize.width : .greatestFiniteMagnitude,
                                                        height: .greatestFiniteMagnitude)
        textView.setFrameSize(NSSize(width: contentSize.width, height: textView.frame.height))
        needsLayout = true
    }
}

@MainActor
final class LogTextView: NSTextView {
    override func menu(for event: NSEvent) -> NSMenu? {
        guard selectedRange().length > 0 else { return nil }
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.allowsContextMenuPlugIns = false
        if #available(macOS 15.2, *) {
            menu.automaticallyInsertsWritingToolsItems = false
        }
        let copy = menu.addItem(withTitle: "复制", action: #selector(LogTextView.copy(_:)), keyEquivalent: "")
        copy.target = self
        return menu
    }

    override func copy(_ sender: Any?) {
        copySelection(to: .general)
    }

    func copySelection(to pasteboard: NSPasteboard) {
        let selection = selectedRange()
        guard selection.length > 0 else { return }
        let text = (string as NSString).substring(with: selection)
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }
}

@MainActor
private func copyToClipboard(_ text: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
}

@MainActor
private struct SessionAuthenticationPanel: View {
    @ObservedObject var session: ConnectionSession
    let promptID: UUID

    var body: some View {
        if let prompt = session.prompt, prompt.id == promptID {
            let cancel = { session.cancelAuthentication(promptID) }
            if let request = prompt.sso {
                SSOLoginSheet(request: request, onSubmit: { session.submitSSOCallback($0, for: promptID) },
                              onCancel: cancel)
            } else if let captcha = prompt.captcha {
                GraphCaptchaSheet(prompt: prompt, captcha: captcha,
                                  onSubmitText: { session.submit($0, for: promptID) },
                                  onSubmitPoints: { session.submitCaptcha($0, width: $1, height: $2, for: promptID) },
                                  onCancel: cancel)
            } else {
                AuthenticationSheet(prompt: prompt, onSubmit: { session.submit($0, for: promptID, skip: $1) },
                                    onCancel: cancel)
            }
        }
    }
}
