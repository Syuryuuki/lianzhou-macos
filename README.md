# 连舟

连舟是面向 Apple Silicon Mac 的原生 Swift VPN 客户端，通过 zju-connect 连接 EasyConnect 和 aTrust VPN。应用部署目标为 macOS 13。

**[下载最新版 DMG](https://github.com/Syuryuuki/lianzhou-macos/releases/latest)** · [使用与构建说明](macos/README.md)

- 左侧管理连接配置，右侧查看状态、本地代理地址和连接日志。
- 在主窗口直接调整换网重连、连接失败时自动重试和定时保活。
- 导入旧版 EZ4Connect 的配置。双击菜单栏图标可以恢复主窗口。

## 构建与测试

在 Apple Silicon Mac 上安装 Xcode 后，可以从仓库根目录构建应用。构建说明包含测试命令、VPN 核心的下载与校验，以及制作本地试用包的步骤。[构建与制包](macos/README.md#在仓库根目录构建和测试)

提交改动前，先阅读 [开发流程与规范](CONTRIBUTING.md) 中的代码位置、提交方式和验证要求。

## 配置与运行数据

连接配置、日志和备份保存在本机，登录信息可按需存入 macOS 钥匙串。检查更新使用公开的 GitHub 发行数据。分享问题或日志前，请先移除 VPN 地址、账号和认证信息。[使用说明](macos/README.md)

## 许可证与致谢

连舟基于 Chenx Dust 的 EZ4Connect，应用源码采用 GNU GPL v3。感谢 EZ4Connect、zju-connect 和 ZJU-Connect-for-Windows 的作者与贡献者。[许可证全文](LICENSE) · [项目来源与许可证](UPSTREAM.md) · [ZJU-Connect-for-Windows](https://github.com/Mythologyli/ZJU-Connect-for-Windows)
