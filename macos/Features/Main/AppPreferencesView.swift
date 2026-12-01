import ServiceManagement
import SwiftUI

@MainActor
struct AppPreferencesView: View {
    @ObservedObject var app: AppState
    @ObservedObject var store: ProfileStore
    @ObservedObject var loginItem: LoginItem
    let onClose: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            Text("应用偏好")
                .font(.headline)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 20)
                .padding(.top, 16)
            Form {
                Section("应用启动") {
                    Toggle("启动时收起主窗口", isOn: Binding(
                        get: { store.silentStart }, set: { app.setSilentStart($0) }
                    ))
                    Toggle("登录 macOS 时启动", isOn: Binding(
                        get: { loginItem.status == .enabled || loginItem.status == .requiresApproval },
                        set: { app.setLoginItem($0) }
                    ))
                    if loginItem.status == .requiresApproval {
                        LabeledContent("登录项", value: "等待系统批准")
                        Button("打开登录项设置", action: loginItem.openSettings)
                    }
                }
                Section {
                    LabeledContent(AppState.displayName, value: app.appVersion)
                    if let version = app.coreVersion {
                        LabeledContent("zju-connect", value: version)
                    }
                    HStack(spacing: 8) {
                        Button("检查更新") { app.checkUpdates() }
                            .disabled(app.isCheckingUpdates || app.isQuitting)
                        if app.isCheckingUpdates { ProgressView().controlSize(.small) }
                    }
                    if let summary = app.updateSummary {
                        Text(summary).foregroundStyle(.secondary)
                    }
                    if let release = app.availableAppUpdate {
                        HStack(spacing: 12) {
                            if app.canInstallAvailableAppUpdate {
                                Button("下载并安装更新…") {
                                    // 先关闭偏好页，避免模态窗口阻塞更新时的退出请求。
                                    onClose()
                                    app.installAvailableAppUpdate()
                                }
                                .buttonStyle(.borderedProminent)
                                .disabled(app.isQuitting)
                                Link("手动下载 DMG", destination: release.downloadURL)
                            } else {
                                Link("从 GitHub 下载 DMG", destination: release.downloadURL)
                                    .buttonStyle(.borderedProminent)
                            }
                        }
                    }
                    if let url = URL(string: "https://github.com/\(UpdateChecker.applicationRepository)") {
                        Link("项目主页", destination: url)
                        Link("应用发行版", destination: url.appendingPathComponent("releases"))
                    }
                    if let url = URL(string: "https://github.com/\(UpdateChecker.coreRepository)/releases") {
                        Link("核心发行版", destination: url)
                    }
                } header: {
                    Text("版本")
                } footer: {
                    if app.canInstallAvailableAppUpdate {
                        Text("安装时会断开 VPN，连舟随后会重新打开。")
                    }
                }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                Spacer()
                Button("完成", action: onClose).keyboardShortcut(.defaultAction)
            }
            .padding(14)
        }
        .frame(width: 480, height: 410)
        .onAppear { loginItem.refresh() }
    }
}
