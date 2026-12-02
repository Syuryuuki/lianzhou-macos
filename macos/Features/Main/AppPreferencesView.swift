import AppKit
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
            header

            ViewThatFits(in: .vertical) {
                settings.fixedSize(horizontal: false, vertical: true)
                ScrollView { settings }
            }
            // 更新结果较长时只滚动内容，标题和底栏仍留在原位。
            .frame(maxHeight: 352)

            Divider()
            footer
        }
        .frame(width: 424)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear { loginItem.refresh() }
    }

    private var header: some View {
        HStack(spacing: 11) {
            AppIconView(size: 44)
            Text("应用偏好")
                .font(.system(size: 21, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 24)
        .padding(.top, 20)
        .padding(.bottom, 18)
    }

    private var settings: some View {
        VStack(alignment: .leading, spacing: 17) {
            launchSettings
            Divider()
            versionSettings
        }
        .padding(.horizontal, 24)
        .padding(.bottom, 23)
    }

    // MARK: - 启动方式

    private var launchSettings: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("启动方式")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)

            VStack(spacing: 0) {
                launchToggle(
                    "启动时不打开主窗口",
                    detail: "正常启动时只显示菜单栏图标。",
                    isOn: Binding(
                        get: { store.silentStart }, set: { app.setSilentStart($0) }
                    )
                )

                Divider()

                launchToggle(
                    "登录 macOS 时启动",
                    detail: "登录后自动启动，主窗口是否显示取决于上方选项。",
                    isOn: Binding(
                        get: { loginItem.status == .enabled || loginItem.status == .requiresApproval },
                        set: { app.setLoginItem($0) }
                    )
                )

                if loginItem.status == .requiresApproval {
                    Divider()
                    HStack(spacing: 8) {
                        Text("登录项等待系统批准")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 8)
                        Button("打开登录项设置", action: loginItem.openSettings)
                    }
                    .padding(.vertical, 7)
                }
            }
            .toggleStyle(.switch)
        }
    }

    private func launchToggle(
        _ title: LocalizedStringKey,
        detail: LocalizedStringKey,
        isOn: Binding<Bool>
    ) -> some View {
        Toggle(isOn: isOn) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .controlSize(.small)
        .padding(.vertical, 11)
    }

    // MARK: - 版本与更新

    private var versionSettings: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("版本与更新")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)

            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(app.appVersion)
                        .font(.system(size: 18, weight: .semibold))
                        .monospacedDigit()
                    Text("当前版本")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)

                Spacer(minLength: 8)

                if app.isCheckingUpdates {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel("正在检查更新")
                }

                Button("检查更新") { app.checkUpdates() }
                    .buttonStyle(.bordered)
                    .disabled(app.isCheckingUpdates || app.isQuitting)
                    .fixedSize()
            }

            if let summary = app.updateSummary {
                Text(summary)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let release = app.availableAppUpdate {
                updateActions(for: release)
            }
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
        HStack(spacing: 12) {
            if let homepage = URL(string: "https://github.com/\(UpdateChecker.applicationRepository)") {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    footerLink("项目主页", destination: homepage) { githubMark }
                        .help("在 GitHub 打开项目主页")

                    footerLink("Star", destination: homepage) {
                        RoundedStar()
                            .fill(Color(red: 1, green: 0.80, blue: 0.26))
                            .overlay {
                                RoundedStar()
                                    .stroke(Color(red: 0.57, green: 0.38, blue: 0.04), lineWidth: 0.65)
                            }
                    }
                    .help("在 GitHub 上标星")
                }
            }
            Spacer()
            Button("完成", action: onClose)
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 14)
    }

    private func footerLink<Icon: View>(
        _ title: LocalizedStringKey, destination: URL, @ViewBuilder icon: () -> Icon
    ) -> some View {
        let halfCapHeight = NSFont.preferredFont(forTextStyle: .callout, options: [:]).capHeight / 2
        return Link(destination: destination) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                icon()
                    .frame(width: 15, height: 15)
                    .accessibilityHidden(true)
                    .alignmentGuide(.firstTextBaseline) { size in
                        // 图标中心对齐可见字形的中心，而不是整行文字框的中心。
                        size[VerticalAlignment.center] + halfCapHeight
                    }
                Text(title)
            }
            .font(.callout)
        }
    }

    @ViewBuilder
    private var githubMark: some View {
        if let url = Bundle.main.url(forResource: "GitHubMark", withExtension: "png"),
           let image = NSImage(contentsOf: url) {
            Image(nsImage: image)
                .resizable()
                .renderingMode(.template)
                .interpolation(.high)
                .frame(width: 14, height: 14)
                .foregroundStyle(Color(nsColor: .labelColor))
                .accessibilityHidden(true)
        }
    }
}

private struct RoundedStar: Shape {
    func path(in rect: CGRect) -> Path {
        let radius = min(rect.width, rect.height) * 0.46
        // 上方的星尖比底部更远，略向下挪，让外轮廓居中。
        let center = CGPoint(x: rect.midX, y: rect.midY + radius * 0.09)
        let points = (0..<10).map { index in
            let angle = CGFloat(index) * .pi / 5 - .pi / 2
            let distance = index.isMultiple(of: 2) ? radius : radius * 0.58
            return CGPoint(x: center.x + cos(angle) * distance, y: center.y + sin(angle) * distance)
        }

        func nearCorner(_ corner: CGPoint, toward neighbor: CGPoint) -> CGPoint {
            CGPoint(x: corner.x + (neighbor.x - corner.x) * 0.22,
                    y: corner.y + (neighbor.y - corner.y) * 0.22)
        }

        var outline = Path()
        for (index, corner) in points.enumerated() {
            let previous = points[(index + points.count - 1) % points.count]
            let next = points[(index + 1) % points.count]
            let entry = nearCorner(corner, toward: previous)
            if index == 0 { outline.move(to: entry) } else { outline.addLine(to: entry) }
            outline.addQuadCurve(to: nearCorner(corner, toward: next), control: corner)
        }
        outline.closeSubpath()
        return outline
    }
}
