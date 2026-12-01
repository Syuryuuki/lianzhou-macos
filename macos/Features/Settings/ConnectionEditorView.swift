import AppKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor
struct ConnectionEditorView: View {
    private enum Tab: String, CaseIterable, Identifiable {
        case basic = "基本"
        case network = "网络"
        case advanced = "高级"

        var id: Self { self }
    }

    @ObservedObject var app: AppState
    let onClose: () -> Void

    @State private var tab: Tab = .basic
    @FocusState private var serverFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            Text(app.profileID == nil && !app.usesLegacyOverride ? "新建配置" : "编辑配置")
                .font(.title2.weight(.semibold))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 20)
                .padding(.top, 14)
                .padding(.bottom, 10)
            Picker("设置分类", selection: $tab) {
                ForEach(Tab.allCases) { item in
                    Text(item.rawValue).tag(item)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 20)
            .padding(.bottom, 6)
            .accessibilityLabel("连接设置分类")
            Form {
                switch tab {
                case .basic:
                    serverSection
                    authenticationSection
                case .network:
                    ConnectionSettingsView(profile: $app.profile, tab: .network)
                case .advanced:
                    ConnectionSettingsView(profile: $app.profile, tab: .advanced)
                }
            }
            .formStyle(.grouped)
            .disabled(!app.canEditProfile)
            Divider()
            footer
        }
        .frame(width: 540, height: 510)
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear { serverFocused = true }
    }

    private var serverSection: some View {
        Section {
            TextField("配置名称", text: $app.profileName)
            Picker("协议", selection: $app.profile.vpnProtocol) {
                Text("EasyConnect").tag(VPNProtocol.easyConnect)
                Text("aTrust").tag(VPNProtocol.aTrust)
            }
            .pickerStyle(.segmented)
            TextField("服务器", text: $app.profile.server, prompt: Text("例如 vpn.example.edu.cn"))
                .focused($serverFocused)
            TextField("服务器端口", value: $app.profile.serverPort, format: .number.grouping(.never))
                .help("填 0 使用核心默认端口 443")
        } header: {
            Text("服务器")
        } footer: {
            if app.usesLegacyOverride {
                Text("正在使用命令行指定的旧配置。保存时会新建原生配置。")
            }
        }
    }

    private var authenticationSection: some View {
        Section("登录") {
            if app.profile.vpnProtocol == .easyConnect {
                Picker("登录方式", selection: $app.profile.easyConnectAuth) {
                    Text("账号密码").tag(EasyConnectAuth.password)
                    Text("证书").tag(EasyConnectAuth.certificate)
                }
            } else {
                aTrustFields
            }
            credentials
            Toggle("在钥匙串中记住登录信息和敏感选项", isOn: $app.rememberCredentials)
                .help("关闭此选项时，密码、自定义登录地址等敏感值只在本次运行中保留。")
        }
    }

    @ViewBuilder
    private var aTrustFields: some View {
        TextField("登录域（可选）", text: $app.profile.loginDomain)
        HStack(spacing: 8) {
            TextField("认证类型（可选）", text: $app.profile.authType, prompt: Text("例如 psw"))
            Menu("登录方式") {
                Button("账号密码") { app.profile.authType = "psw" }
                Button("短信验证码") { app.profile.authType = "smsCheckCode" }
                Button("CAS 网页登录") { app.profile.authType = SSOLoginMethod.cas.rawValue }
                Button("HTTPS OAuth2 网页登录") { app.profile.authType = SSOLoginMethod.httpsOauth2.rawValue }
                Divider()
                Button("从服务器查询…", action: app.queryAuthenticationMethods)
                    .disabled(app.profile.server.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                ForEach(app.authenticationMethods) { method in
                    Button(method.authName.isEmpty ? method.authType : method.authName) {
                        app.applyAuthenticationMethod(method)
                    }
                }
            }
            .fixedSize()
        }
        if app.profile.usesSSO {
            TextField("登录地址（可选）", text: $app.profile.ssoLoginURL,
                      prompt: Text("留空时由核心提供 HTTPS 登录页"))
                .help("勾选在钥匙串中记住登录信息后，才保存自定义登录地址。")
        }
    }

    @ViewBuilder
    private var credentials: some View {
        if app.profile.usesCertificate {
            HStack(spacing: 8) {
                TextField("证书文件", text: $app.profile.certFile)
                Button("选择…", action: chooseCertificate)
                    .help("选择 .p12 或 .pfx 证书文件")
            }
            SecureField("证书密码", text: $app.profile.certPassword)
        } else if app.profile.usesPhone {
            TextField("国家代码", text: $app.profile.phoneCountryCode)
            TextField("手机号", text: $app.profile.phoneNumber)
        } else if !app.profile.usesSSO {
            TextField("用户名", text: $app.profile.username)
            SecureField("密码", text: $app.profile.password)
            SecureField("TOTP 密钥（可选）", text: $app.profile.totpSecret)
        }
    }

    private var footer: some View {
        HStack(spacing: 12) {
            if app.isUsingCoreUtility {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel("正在查询认证方式")
            }
            if trimmedName.isEmpty {
                Text("请填写配置名称以保存。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("仅本次使用", action: onClose)
                .keyboardShortcut(.cancelAction)
            Button("保存配置") {
                if app.saveProfile() { onClose() }
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .disabled(trimmedName.isEmpty || !app.canEditProfile)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    private var trimmedName: String { app.profileName.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func chooseCertificate() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "p12"), UTType(filenameExtension: "pfx")].compactMap { $0 }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        app.profile.certFile = url.path
    }
}
