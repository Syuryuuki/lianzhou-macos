import SwiftUI

/// 连接编辑器的「网络」「高级」页内容。直接编辑传入的 profile；
/// 保存、连接和系统代理开关由 ConnectionEditorView 与 AppState 负责。
@MainActor
struct ConnectionSettingsView: View {
    enum Tab {
        case network
        case advanced
    }

    @Binding var profile: ConnectionProfile
    let tab: Tab

    var body: some View {
        switch tab {
        case .network:
            networkSections
        case .advanced:
            advancedSections
        }
    }

    // MARK: - 网络

    @ViewBuilder
    private var networkSections: some View {
        Section {
            TextField("HTTP", value: $profile.httpPort, format: .number.grouping(.never))
            TextField("SOCKS5", value: $profile.socksPort, format: .number.grouping(.never))
        } header: {
            Text("本地代理端口")
        } footer: {
            footnote("填 0 由系统分配端口；设为系统代理时需要固定端口。")
        }

        dnsSection
        proxySection
        bypassSection
        forwardingSection
    }

    private var dnsSection: some View {
        Section {
            Toggle("自动获取远程 DNS", isOn: $profile.dns.automatic)
            TextField(
                "远程 DNS",
                text: $profile.dns.primary,
                prompt: Text(profile.dns.automatic ? "自动模式下保留但不生效" : "例如 10.0.0.1")
            )
            .disabled(profile.dns.automatic)
            TextField("备用 DNS", text: $profile.dns.secondary, prompt: Text("留空使用系统 DNS"))
            TextField("DNS TTL（秒）", value: $profile.dns.ttl, format: .number)
            Toggle("禁用远程 DNS（改用本地 DNS）", isOn: $profile.dns.disableRemote)
            TextField(
                "本地 DNS",
                text: $profile.dns.localServer,
                prompt: Text("解析 VPN 服务器域名；留空使用系统 DNS")
            )
            TextField("DNS 监听地址", text: $profile.dns.listen, prompt: Text("例如 127.0.0.1:53；留空禁用"))
            TextField(
                "自定义解析",
                text: $profile.dns.custom,
                prompt: Text("域名:IP，多个用英文逗号分隔")
            )
        } header: {
            Text("DNS 与解析")
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                footnote("自动模式向核心传 auto，主 DNS 保留但不生效；TTL 默认 3600 秒。")
                footnote("监听 0.0.0.0 或 [::] 会向局域网暴露解析服务；仅本机请用 127.0.0.1。")
            }
        }
    }

    private var proxySection: some View {
        Section {
            Toggle("允许局域网设备访问本地代理", isOn: $profile.proxy.outsideAccess)
            LabeledContent("监听范围") {
                Text(profile.proxy.outsideAccess ? "所有接口（[::]），局域网可访问" : "仅 127.0.0.1")
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.trailing)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if profile.proxy.outsideAccess {
                warning("开启后同一网络内的其他设备可能连接本地 HTTP/SOCKS 代理，只应在可信网络使用。")
            }
            SecureField(
                "Shadowsocks URL",
                text: $profile.proxy.shadowsocksURL,
                prompt: Text("ss://…；留空禁用")
            )
            SecureField(
                "直连代理",
                text: $profile.proxy.dialDirectProxy,
                prompt: Text("http://127.0.0.1:7890；留空禁用")
            )
            Toggle("代理全部流量", isOn: $profile.proxy.all)
            if profile.vpnProtocol == .easyConnect {
                TextField(
                    "强制 VPN 分流域名",
                    text: $profile.proxy.customDomains,
                    prompt: Text("域名，多个用英文逗号分隔")
                )
            }
        } header: {
            Text("代理与监听")
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                footnote("代理全部流量会扩大 VPN 代理范围；强制 VPN 分流域名仅 EasyConnect 使用。")
                footnote("Shadowsocks 与直连代理可能含凭据，输入不回显；勾选记住凭据时才写入钥匙串。")
            }
        }
    }

    private var bypassSection: some View {
        Section {
            TextField(
                "系统代理排除",
                text: $profile.proxyBypass,
                prompt: Text("地址之间用英文分号 ; 分隔")
            )
        } header: {
            Text("系统代理旁路")
        } footer: {
            footnote("仅当「连接后设为系统代理」生效时使用；不会修改系统代理，也不会关闭其他 VPN。")
        }
    }

    private var forwardingSection: some View {
        Section {
            Toggle("TCP 隧道模式（禁用 L3 隧道）", isOn: $profile.tunnel.tcpMode)
            if profile.vpnProtocol == .easyConnect {
                footnote("EasyConnect 不支持 TCP 隧道，此选项会保留但不会生效。")
            }
            TextField(
                "TCP 端口转发",
                text: $profile.tunnel.tcpForwarding,
                prompt: Text("本地地址-远程地址，多条用英文逗号分隔")
            )
            TextField(
                "UDP 端口转发",
                text: $profile.tunnel.udpForwarding,
                prompt: Text("本地地址-远程地址，多条用英文逗号分隔")
            )
        } header: {
            Text("隧道与端口转发")
        } footer: {
            footnote("格式：127.0.0.1:9898-10.10.98.98:80，多条用英文逗号分隔。转发由核心执行，应用不改防火墙。")
        }
    }

    // MARK: - 高级

    @ViewBuilder
    private var advancedSections: some View {
        currentProfileSection
        tunSection
        coreOptionsSection
        extraArgumentsSection
        diagnosticsSection
    }

    private var currentProfileSection: some View {
        Section {
            Toggle("启动时自动连接", isOn: $profile.connectOnLaunch)
            Toggle("启动时检查更新", isOn: $profile.checkUpdatesOnLaunch)
            Stepper(value: $profile.reconnectDelay, in: 0...3600) {
                Text("自动重试间隔 \(profile.reconnectDelay) 秒")
            }
            .help("在主窗口开启「连接失败时自动重试」后使用此间隔。")
            Toggle("连接后设为系统代理", isOn: $profile.autoSystemProxy)
                .disabled(!SystemProxyLiveGate.isOpen && !profile.autoSystemProxy)
        } header: {
            Text("当前配置")
        } footer: {
            footnote("保存配置后生效，下次启动沿用这些选项。")
        }
    }

    private var tunSection: some View {
        Section {
            if profile.tunnel.enabled {
                Toggle("TUN 模式", isOn: $profile.tunnel.enabled)
                warning("当前配置仍开启 TUN。请在此关闭 TUN 后使用普通代理模式。")
            } else {
                LabeledContent("TUN 模式") {
                    Text("未启用")
                        .foregroundStyle(.secondary)
                }
                footnote("预览版不提供开启入口；旧配置若已开启，可在此关闭。")
            }
            DisclosureGroup {
                VStack(alignment: .leading, spacing: 6) {
                    Toggle("设置路由（TUN）", isOn: $profile.tunnel.addRoute)
                    Toggle("DNS 劫持（TUN）", isOn: $profile.tunnel.dnsHijack)
                    Toggle("Fake IP（仅 aTrust TUN）", isOn: $profile.tunnel.fakeIP)
                }
                .disabled(true)
            } label: {
                Text("兼容子选项（当前版本不执行）")
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("TUN（预览版不启动）")
        } footer: {
            footnote("TUN 子选项只保留旧值，当前版本不会执行；不影响普通代理和端口转发。")
        }
    }

    private var coreOptionsSection: some View {
        Section {
            if profile.vpnProtocol == .aTrust {
                TextField(
                    "节点优选间隔（秒）",
                    value: $profile.behavior.updateBestNodesInterval,
                    format: .number
                )
                footnote("0 表示禁用自动优选线路。")
            }
            TextField(
                "绑定网卡",
                text: $profile.behavior.bindInterface,
                prompt: Text("例如 en0；留空自动选择")
            )
            Toggle("自动检测并绑定底层网卡", isOn: $profile.behavior.autoDetectInterface)
            TextField(
                "保活 URL",
                text: $profile.behavior.keepAliveURL,
                prompt: Text("留空使用服务端 DNS 保活")
            )
            .help("在主窗口开启「定时保活」后使用此设置。")
            Toggle("忽略服务器配置", isOn: $profile.behavior.disableServerConfig)
            if profile.vpnProtocol == .easyConnect {
                DisclosureGroup {
                    VStack(alignment: .leading, spacing: 6) {
                        Toggle("禁用多线（不自动选择线路）", isOn: $profile.behavior.disableMultiLine)
                        Toggle("禁用 ZJU 默认配置", isOn: $profile.behavior.disableZJUConfig)
                        Toggle("跳过域名资源", isOn: $profile.behavior.skipDomainResource)
                    }
                } label: {
                    Text("EasyConnect 兼容选项")
                        .foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("核心行为与兼容性")
        } footer: {
            footnote("仅显示当前协议使用的选项；自动检测网卡与绑定网卡建议只设一项。")
        }
    }

    private var extraArgumentsSection: some View {
        Section {
            SecureField(
                "额外核心参数",
                text: $profile.extraArguments,
                prompt: Text("留空不传；应用管理的选项不能覆盖")
            )
        } header: {
            Text("额外参数")
        } footer: {
            footnote("按空白拆分后传给核心；不能包含 -- 或覆盖服务器、端口、认证等选项。可能含敏感信息，输入不回显。")
        }
    }

    private var diagnosticsSection: some View {
        Section {
            Toggle("启用详细调试输出", isOn: $profile.debug.detailedOutput)
            Toggle("导出底层流量（PCAP）", isOn: $profile.debug.capturePCAP)
            Toggle("导出 TLS 会话密钥（NSS key log）", isOn: $profile.debug.exportTLSKeys)
            if profile.debug.capturePCAP || profile.debug.exportTLSKeys {
                LabeledContent("诊断目录", value: "连接时自动创建")
            }
        } header: {
            Text("诊断")
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                warning("调试输出、PCAP 和 TLS 会话密钥可能包含账号、访问地址和会话密钥，仅在排障时短期开启。")
                footnote("诊断文件保存在应用数据目录中。")
            }
        }
    }

    // MARK: - 辅助

    private func footnote(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func warning(_ text: String) -> some View {
        Label {
            Text(text)
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: "exclamationmark.triangle.fill")
        }
        .font(.footnote)
        .foregroundStyle(Color(nsColor: .systemOrange))
    }
}
