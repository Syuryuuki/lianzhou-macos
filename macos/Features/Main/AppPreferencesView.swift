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
                .font(.title3.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 24)
                .padding(.top, 20)

            ViewThatFits(in: .vertical) {
                settings.fixedSize(horizontal: false, vertical: true)
                ScrollView { settings }
            }
            .frame(maxHeight: 340)

            Divider()
            footer
        }
        .frame(width: 480)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear { loginItem.refresh() }
    }

    private var settings: some View {
        VStack(alignment: .leading, spacing: 20) {
            launchSettings
            versionSettings
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 16)
    }

    private var launchSettings: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("应用启动")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)

            VStack(spacing: 0) {
                launchToggle("启动时收起主窗口", isOn: Binding(
                    get: { store.silentStart }, set: { app.setSilentStart($0) }
                ))

                Divider()

                launchToggle("登录 macOS 时启动", isOn: Binding(
                    get: { loginItem.status == .enabled || loginItem.status == .requiresApproval },
                    set: { app.setLoginItem($0) }
                ))

                if loginItem.status == .requiresApproval {
                    HStack {
                        Text("登录项等待系统批准")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("打开登录项设置", action: loginItem.openSettings)
                    }
                    .padding(.bottom, 9)
                }
            }
            .toggleStyle(.switch)
            .padding(.horizontal, 12)
            .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 10))
        }
    }

    private func launchToggle(_ title: LocalizedStringKey, isOn: Binding<Bool>) -> some View {
        Toggle(isOn: isOn) {
            Text(title).frame(maxWidth: .infinity, alignment: .leading)
        }
        .controlSize(.small)
        .padding(.vertical, 8)
    }

    private var versionSettings: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("版本与更新")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                if app.isCheckingUpdates {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel("正在检查更新")
                }
                Button("检查更新") { app.checkUpdates() }
                    .disabled(app.isCheckingUpdates || app.isQuitting)
            }

            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Text("当前版本").foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                    Text(app.appVersion)
                        .monospacedDigit()
                        .fontWeight(.medium)
                }
                .accessibilityElement(children: .combine)

                if let summary = app.updateSummary {
                    Divider()
                    Text(summary)
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if let release = app.availableAppUpdate {
                    updateActions(for: release)
                }
            }
            .padding(12)
            .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 10))
        }
    }

    private func updateActions(for release: UpdateChecker.AvailableUpdate) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if app.canInstallAvailableAppUpdate {
                HStack(spacing: 12) {
                    Button("下载并安装更新…") {
                        // 先关闭偏好页，避免模态窗口阻塞更新时的退出请求。
                        onClose()
                        app.installAvailableAppUpdate()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(app.isQuitting)
                    Link("手动下载 DMG", destination: release.downloadURL)
                }
                Text("安装时会断开 VPN，连舟随后会重新打开。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Link("从 GitHub 下载 DMG", destination: release.downloadURL)
                    .buttonStyle(.borderedProminent)
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 14) {
            if let url = URL(string: "https://github.com/\(UpdateChecker.applicationRepository)") {
                Link("项目主页", destination: url)
                Link("应用发行版", destination: url.appendingPathComponent("releases"))
            }
            if let url = URL(string: "https://github.com/\(UpdateChecker.coreRepository)/releases") {
                Link("核心发行版", destination: url)
            }
            Spacer()
            Button("完成", action: onClose).keyboardShortcut(.defaultAction)
        }
        .font(.callout)
        .padding(.horizontal, 24)
        .padding(.vertical, 12)
    }
}
