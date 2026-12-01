import SwiftUI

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

    @ObservedObject private var app: AppState
    @ObservedObject private var session: ConnectionSession
    @ObservedObject private var store: ProfileStore
    @ObservedObject private var proxy: SystemProxyController

    @State private var panel: Panel?
    @State private var copyDraft: AppState.Draft?
    @State private var newProfileName = ""

    init(app: AppState) {
        self.app = app
        session = app.session
        store = app.store
        proxy = app.proxy
    }

    var body: some View {
        HSplitView {
            sidebar
                .frame(minWidth: 192, idealWidth: 224, maxWidth: 244, maxHeight: .infinity)
            Group {
                if currentSelection == nil {
                    emptyDetail
                } else {
                    profileDetail
                }
            }
            .frame(minWidth: 450, maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .sheet(item: presentedPanel) { selection in
            panelContent(selection)
                .alert(item: $app.notice, content: alert)
        }
        .alert(item: mainNotice, content: alert)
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
            VStack(alignment: .leading, spacing: 12) {
                Text("配置")
                    .font(.title3.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Button(action: createProfile) {
                    Label("新建配置", systemImage: "plus")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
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
        .background(Color(nsColor: .underPageBackgroundColor))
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
                Image(systemName: "lock.shield")
                    .font(.system(size: 36, weight: .medium))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 70, height: 70)
                    .background(Color.accentColor.opacity(0.10), in: RoundedRectangle(cornerRadius: 18))
                    .accessibilityHidden(true)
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
        VStack(alignment: .leading, spacing: 16) {
            detailHeader
            connectionOverview
            if !server.isEmpty || proxy.status != .inactive {
                proxySummary
            }
            Divider()
            ConnectionLogView(lines: app.selectedLogs, directory: app.logDirectory, onClear: app.clearSelectedLogs)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var detailHeader: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 5) {
                Text(profileTitle)
                    .font(.system(size: 28, weight: .semibold))
                    .lineLimit(1)
                    .help(profileTitle)
                    .accessibilityAddTraits(.isHeader)
                HStack(spacing: 10) {
                    Text(protocolTitle(app.profile.vpnProtocol))
                        .font(.callout.weight(.medium))
                        .fixedSize()
                    if server.isEmpty {
                        Text("尚未填写服务器")
                    } else {
                        Text(serverEndpoint)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(serverEndpoint)
                    }
                }
                .font(.callout)
                .foregroundStyle(.secondary)
            }
            .layoutPriority(1)
            Spacer(minLength: 0)
            profileActions
        }
    }

    private var profileActions: some View {
        let outline = RoundedRectangle(cornerRadius: 8)
        return HStack(spacing: 0) {
            Button(action: editProfile) {
                Text("编辑配置")
                    .padding(.horizontal, 12)
                    .frame(height: 30)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Divider().frame(height: 16)
            profileMenu
        }
        .font(.callout.weight(.medium))
        .background(Color(nsColor: .controlBackgroundColor), in: outline)
        .overlay { outline.strokeBorder(Color(nsColor: .separatorColor), lineWidth: 1).allowsHitTesting(false) }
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

    private var connectionOverview: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 12) {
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
                Spacer(minLength: 6)
                connectionAction
                    .controlSize(.large)
                    .fixedSize()
            }
            if proxy.status == .recoveryNeeded {
                Divider()
                proxyRecovery
            } else if let error = app.selectedConnectionError, !session.isActive {
                Text(error)
                    .font(.callout)
                    .foregroundStyle(status.tone.color)
                    .textSelection(.enabled)
                    .lineLimit(3)
                    .help(error)
            }
            Divider()
            connectionOptions
        }
        .padding(13)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
        .overlay {
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 1)
                .allowsHitTesting(false)
        }
    }

    private var connectionOptions: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 20) {
                reconnectOptions
                keepAliveOption
            }
            VStack(alignment: .leading, spacing: 8) {
                reconnectOptions
                keepAliveOption
            }
        }
        .font(.callout)
        .controlSize(.small)
        .toggleStyle(.switch)
        .disabled(!app.canEditProfile)
        .help(session.isActive ? "断开连接后可修改" : "设置用于下次连接")
    }

    private var reconnectOptions: some View {
        HStack(spacing: 20) {
            Toggle("切换网络后重连", isOn: connectionOptionBinding(\.networkReconnect))
            Toggle("连接失败时自动重试", isOn: connectionOptionBinding(\.autoReconnect))
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private var keepAliveOption: some View {
        Toggle("定时保活", isOn: Binding(
            get: { !app.profile.behavior.disableKeepAlive },
            set: { app.setConnectionOption(\.behavior.disableKeepAlive, value: !$0) }
        ))
        .fixedSize(horizontal: true, vertical: false)
    }

    private func connectionOptionBinding(_ keyPath: WritableKeyPath<ConnectionProfile, Bool>) -> Binding<Bool> {
        Binding(get: { app.profile[keyPath: keyPath] }, set: { app.setConnectionOption(keyPath, value: $0) })
    }

    private var proxyRecovery: some View {
        HStack(spacing: 10) {
            Label("恢复上次的系统代理设置后才能连接。", systemImage: "exclamationmark.circle")
                .font(.callout)
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
            Button("恢复系统代理", action: app.restoreProxy)
                .disabled(app.isChangingProxy)
                .fixedSize()
        }
    }

    private var statusIcon: some View {
        let tint = status.tone == .secondary ? Color.accentColor : status.tone.color
        return Image(systemName: statusSymbol)
            .font(.system(size: 20, weight: .medium))
            .foregroundStyle(tint)
            .frame(width: 42, height: 42)
            .background(tint.opacity(0.11), in: RoundedRectangle(cornerRadius: 9))
            .accessibilityHidden(true)
    }

    private var statusSymbol: String {
        switch connectionState {
        case .disconnected: "lock.shield"
        case .running: "checkmark.shield.fill"
        case .failed, .interrupted: "exclamationmark.shield"
        case .starting, .stopping, .reconnecting: status.symbolName
        }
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
            return proxy.status == .active ? "系统代理已启用" : "本地代理可用"
        case .starting, .stopping, .reconnecting:
            return nil
        }
    }

    @ViewBuilder
    private var connectionAction: some View {
        switch connectionState {
        case .disconnected, .failed, .interrupted:
            if app.canEditProfile && !app.hasConnectionDetails && proxy.status != .recoveryNeeded {
                Button("补全配置", action: editProfile)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            } else {
                Button(connectionState == .disconnected ? "连接" : "重新连接", action: app.connect)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!app.canConnect)
            }
        case .starting, .reconnecting:
            Button("取消连接", action: app.disconnect)
                .buttonStyle(.bordered)
        case .running:
            Button("断开连接", action: app.disconnect)
                .buttonStyle(.bordered)
        case .stopping:
            ProgressView()
                .controlSize(.small)
                .accessibilityLabel("正在断开")
        }
    }

    private var proxySummary: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                Text("本地代理")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                if !app.proxyAddresses.isEmpty {
                    Button {
                        copyToClipboard(app.proxyAddresses)
                    } label: {
                        Label("复制地址", systemImage: "doc.on.doc")
                    }
                }
                if connectionState == .running || proxy.status != .inactive { proxyMenu }
            }
            if !server.isEmpty {
                HStack(spacing: 18) {
                    proxyEndpoint("HTTP", port: app.profile.httpPort)
                    proxyEndpoint("SOCKS5", port: app.profile.socksPort)
                }
            }
        }
        .controlSize(.small)
    }

    private func proxyEndpoint(_ scheme: String, port: Int) -> some View {
        let address = port == 0 ? "动态分配" : "127.0.0.1:\(port.formatted(.number.grouping(.never)))"
        return HStack(spacing: 8) {
            Text(scheme)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
            Text(address)
                .font(port == 0 ? .callout : .system(.callout, design: .monospaced))
                .textSelection(.enabled)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(scheme)
        .accessibilityValue(address)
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
            AppPreferencesView(app: app, store: store, loginItem: app.loginItem, onClose: closePanel)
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
        copyDraft = nil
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

@MainActor
private struct ConnectionLogView: View {
    let lines: [String]
    let directory: URL
    let onClear: () -> Void

    @State private var wraps = true

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                Text("连接日志")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button("复制") { copyToClipboard(lines.joined(separator: "\n")) }
                    .disabled(lines.isEmpty)
                    .accessibilityLabel("复制日志")
                Button("清空", action: onClear)
                    .disabled(lines.isEmpty)
                    .accessibilityLabel("清空显示的日志")
            }
            ScrollViewReader { reader in
                ScrollView(wraps ? .vertical : [.vertical, .horizontal]) {
                    if lines.isEmpty {
                        Text("暂无连接日志")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    } else {
                        LazyVStack(alignment: .leading, spacing: 4) {
                            ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                                Text(line)
                                    .font(.system(.callout, design: .monospaced))
                                    .textSelection(.enabled)
                                    .fixedSize(horizontal: !wraps, vertical: true)
                                    .id(index)
                            }
                        }
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, minHeight: 82, maxHeight: .infinity, alignment: .topLeading)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
                .overlay {
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 1)
                        .allowsHitTesting(false)
                }
                .onAppear {
                    if let index = lines.indices.last { reader.scrollTo(index, anchor: .bottom) }
                }
                .onChange(of: lines) { updated in
                    if let index = updated.indices.last { reader.scrollTo(index, anchor: .bottom) }
                }
                .accessibilityLabel("当前配置的连接日志")
            }
            HStack {
                Toggle("自动换行", isOn: $wraps).toggleStyle(.checkbox)
                Spacer()
                Button {
                    NSWorkspace.shared.open(directory)
                } label: {
                    Label("日志文件夹", systemImage: "folder")
                }
            }
        }
        .controlSize(.small)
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
