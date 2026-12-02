# 项目来源与许可证

连舟基于 Chenx Dust 的 EZ4Connect，采用 GNU GPL v3。通过 GitHub Releases 分发安装包时，发行页同时提供对应的应用源码、构建脚本和 VPN 核心源码。[GPL v3 全文](LICENSE) · [连舟发行页](https://github.com/Syuryuuki/lianzhou-macos/releases)

## 来源与改动日期

- **2026-11-04** 基于 `chenx-dust/EZ4Connect` 建立独立维护版，保留 `Copyright © 2025 Chenx Dust`、许可证和致谢，并为原版加入 macOS 换网重连。[原项目](https://github.com/chenx-dust/EZ4Connect) · [导入基线 `c56e1673efa1c3c41f18c51092a05d9e7d8298a0`](https://github.com/chenx-dust/EZ4Connect/tree/c56e1673efa1c3c41f18c51092a05d9e7d8298a0)
- **2026-11-30** 加入原生 Swift 版，重写界面、配置管理和连接控制，使用独立运行的 zju-connect 核心处理 VPN。连舟的双帆船应用图标和菜单栏图标由仓库里的脚本绘制。[图标绘制脚本](https://github.com/Syuryuuki/lianzhou-macos/blob/main/macos/Scripts/render-icons.swift)
- **2026-12-01** 将原生 Swift 版整理为独立公开版本，版本检查使用本项目的公开 GitHub 发行数据。

## VPN 核心

zju-connect 由 Mythologyli 等上游贡献者维护，采用 GNU AGPL v3。两个架构随包提供的核心都是 `v1.3.1`。制包脚本按目标架构的锁定文件校验后入包并签名。[Apple 芯片核心锁](macos/CoreBinary.lock.json) · [Intel 核心锁](macos/CoreBinary.x86_64.lock.json) · [固定版本源码](https://github.com/Mythologyli/zju-connect/tree/v1.3.1) · [AGPL v3 全文](https://github.com/Mythologyli/zju-connect/blob/v1.3.1/LICENSE)

## 应用内更新

连舟通过 Swift Package Manager 集成 Sparkle 2.10.1。App 的 `Contents/Resources/Sparkle-LICENSE.txt` 收录 Sparkle 及其内嵌组件的许可与版权声明。[Sparkle 源码](https://github.com/sparkle-project/Sparkle/tree/2.10.1) · [许可证全文](macos/Licenses/Sparkle-LICENSE.txt)

## 图形资源

GitHub 标志取自 GitHub 官方 Octicons 标签 `v19.19.0` 的 `mark-github-16.svg`，采用 MIT 许可，版权归 GitHub Inc.；App 的 `Contents/Resources/Octicons-LICENSE.txt` 收录许可证全文。[固定来源](https://github.com/primer/octicons/blob/v19.19.0/icons/mark-github-16.svg) · [许可证全文](macos/Licenses/Octicons-LICENSE.txt)

## 获取与安装包对应的源码

1. 打开下载 DMG 的同一 GitHub 发行页，下载 `Source code (zip)` 或 `Source code (tar.gz)`。归档对应发行标签，包含 `macos/README.md` 的构建步骤与 `macos/Scripts/` 中的制包脚本。[连舟发行页](https://github.com/Syuryuuki/lianzhou-macos/releases)
2. 在 Finder 中右键点击「连舟.app」并选择「显示包内容」。`Contents/Resources/` 中的 `CoreBinary.lock.json` 记录了随包核心的版本、校验值及 `upstream.sourceUrl` 源码链接。同目录内可查看 `LICENSE`、`zju-connect-AGPL-3.0.txt` 和 `UPSTREAM.md`。
