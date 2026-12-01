# 连舟

连舟是面向 Apple Silicon Mac 的原生 Swift VPN 客户端，主窗口用 SwiftUI，窗口生命周期和菜单栏用 AppKit。可通过界面导入旧版 EZ4Connect 的连接配置。应用部署目标为 macOS 13，最低系统版本仍需实机验证。

在主窗口左侧点击「新建配置」或切换已保存的配置。右侧显示 VPN 状态、本地代理地址和本次运行中的连接日志，可直接开关所选配置的「切换网络后重连」「连接失败时自动重试」和「定时保活」。点击「编辑配置」，可按「基本」「网络」「高级」设置服务器、认证、代理和 DNS。自动重试间隔和保活 URL 可在「高级」调整。登录信息可按需存入 macOS 钥匙串。左下角的「应用偏好」提供静默启动、登录项和版本检查。

点击左下角的「导入旧配置」可预览和导入旧配置。可以选择旧配置目录或单个 INI，选择是否记住登录信息及复制设备授信数据。导入后若需要自动连接、系统代理或登录项，请在新版里分别设置。账号密码默认传给核心进程的环境，能检查该进程环境的本机用户可能看到这些信息。

当前版本适用于普通代理模式。TUN 和系统代理的实际操作仍待实机验收。

## aTrust 网页登录

在 aTrust 的认证类型中选择 `cas` 或 `httpsOauth2`。账号密码可留空。登录页默认采用核心提供的地址，也可配置 HTTPS 地址或以 `/` 开头的同站路径。勾选在钥匙串中记住登录信息后，新版会保存自定义地址。网页完成后，点击「提交登录结果」，VPN 核心会验证结果并继续连接。浏览会话和登录结果仅用于当前认证。

CAS 和 OAuth2 已通过本机 HTTPS 模拟测试。不同单位的真实统一认证服务仍需分别联调。使用普通账号密码的 VPN 继续按原流程连接。

## 从 GitHub 检查更新

在「应用偏好 → 版本」点「检查更新」。连舟匿名读取公开的 GitHub 发行数据。常规版查找更新的常规发行，试用版也会查找新版试用包。

发现新版后，点「下载并安装更新…」，在更新窗口确认安装。连舟通过 Sparkle 校验签名、安装并重新打开。安装时会结束当前 VPN 会话，并按正常退出流程恢复应用设置过的系统代理。

没有应用内安装入口时，可点「从 GitHub 下载 DMG」。`v0.1.1` 及更早版本需要手动安装一次支持应用内更新的发行版。[连舟发行页](https://github.com/Syuryuuki/lianzhou-macos/releases)

## 在仓库根目录构建和测试

```bash
OUT="$PWD/build/native-preview"
xcodebuild -project macos/EZ4Connect.xcodeproj -scheme EZ4Connect \
  -destination 'platform=macOS,arch=arm64' -configuration Debug \
  -derivedDataPath "$OUT" test
xcodebuild -project macos/EZ4Connect.xcodeproj -scheme EZ4Connect \
  -destination 'platform=macOS,arch=arm64' -configuration Release \
  -derivedDataPath "$OUT" CODE_SIGNING_ALLOWED=NO build
```

首次构建由 Xcode 下载 `Package.resolved` 锁定的 Sparkle。依赖下载完成后，测试可离线运行，无需真实 VPN 核心、服务器或账号。测试目标使用的 XCTest 需要 macOS 14 或更新版本，App 的部署目标为 macOS 13。Release 产物为 `build/native-preview/Build/Products/Release/EZ4Connect.app`。

## 用固定核心制作安装包

常规发行使用 `主版本.次版本.修订版本`。例如，应用版本 `0.1.0` 对应标签 `v0.1.0`，兼容性修复可发 `v0.1.1`，新增兼容功能可发 `v0.2.0`。试用版在目标版本后加 `-preview.N`，例如 `v0.1.1-preview.1`。

在 `macos/Config/Base.xcconfig` 设置 `MARKETING_VERSION`，每次发包递增 `CURRENT_PROJECT_VERSION`，Sparkle 用这个构建号判断能否升级。试用包构建时额外指定完整版本，例如 `LIANZHOU_RELEASE_VERSION=0.1.1-preview.1`。用 App 的 `LianzhouReleaseVersion` 生成 DMG 文件名，Git 标签在同一版本前加 `v`。在 GitHub 将常规发行设为 Latest，将试用包标为预发行。

从 `CoreBinary.lock.json` 对应的上游发布下载并校验压缩包，再解压到独立临时目录。把 `CORE` 指向已解压的 `zju-connect` 可执行文件。只在构建目录里的新 `.app` 上操作，不写入 `/Applications`：

```bash
APP="$PWD/build/native-preview/Build/Products/Release/EZ4Connect.app"
bash macos/Scripts/stage-core.sh --lock macos/CoreBinary.lock.json --core "$CORE" --app "$APP"
bash macos/Scripts/audit-bundle.sh --app "$APP" --lock macos/CoreBinary.lock.json \
  --project macos/EZ4Connect.xcodeproj --workflow .github/workflows/swift-macos.yml --max-minos 13.0
codesign --force --sign - "$APP/Contents/MacOS/zju-connect"
SPARKLE="$APP/Contents/Frameworks/Sparkle.framework"
for component in Autoupdate Updater.app XPCServices/Downloader.xpc XPCServices/Installer.xpc; do
  codesign --force --sign - "$SPARKLE/$component"
done
codesign --force --sign - "$SPARKLE"
codesign --force --sign - "$APP"
codesign --verify --deep --strict "$APP"
VERSION=$(plutil -extract LianzhouReleaseVersion raw -o - "$APP/Contents/Info.plist")
DMG="$OUT/Lianzhou-$VERSION-macos-arm64.dmg"
bash macos/Scripts/make-dmg.sh --app "$APP" --out "$DMG" --volume-name '连舟' --verify
```

安装盘里的 `.app` 采用 `Info.plist` 中的显示名，所以连舟打包为 `连舟.app`。Xcode 构建产物的路径仍沿用 `EZ4Connect.app`。

先放入核心。制包时从内到外签名，让 Sparkle 的安装辅助进程与应用使用同一种签名。Xcode 复制 Sparkle 框架时会移除开发头文件，因此也要重新签名框架。以上步骤使用本地签名。通过 Developer ID 分发时，按 Apple 和 Sparkle 的要求签名并公证，在最低支持的系统上验证安装。试连前请断开占用同一组代理端口的旧客户端。账号只在本地窗口输入。[Sparkle 签名说明](https://sparkle-project.org/documentation/#3-segue-for-security-concerns)

## 发布支持应用内更新的安装包

使用项目锁定版本的 Sparkle 发行工具。将 `SPARKLE_BIN` 指向解包后的 `bin` 目录。在维护者的 Mac 上运行一次 `generate_keys --account lianzhou-macos`，让 Sparkle 将私钥保存在登录钥匙串中。后续常规版和试用版沿用同一把更新密钥。[Sparkle 发行页](https://github.com/sparkle-project/Sparkle/releases/tag/2.10.1) · [密钥管理说明](https://sparkle-project.org/documentation/#3-segue-for-security-concerns)

```bash
"$SPARKLE_BIN/generate_keys" --account lianzhou-macos
UPDATE_PUBLIC_KEY=$("$SPARKLE_BIN/generate_keys" --account lianzhou-macos -p)
xcodebuild -project macos/EZ4Connect.xcodeproj -scheme EZ4Connect \
  -destination 'platform=macOS,arch=arm64' -configuration Release \
  -derivedDataPath "$OUT" CODE_SIGNING_ALLOWED=NO \
  "LIANZHOU_UPDATE_PUBLIC_KEY=$UPDATE_PUBLIC_KEY" build
```

用上节的步骤加入核心、签名并生成 DMG。安装盘定稿后，在独立目录为它生成签名更新清单。

```bash
FEED_DIR=$(mktemp -d "$OUT/appcast.XXXXXX")
cp "$DMG" "$FEED_DIR/"
"$SPARKLE_BIN/generate_appcast" --account lianzhou-macos --maximum-deltas 0 \
  --download-url-prefix "https://github.com/Syuryuuki/lianzhou-macos/releases/download/v$VERSION/" \
  -o "$FEED_DIR/appcast.xml" "$FEED_DIR"
"$SPARKLE_BIN/sign_update" --account lianzhou-macos --verify "$FEED_DIR/appcast.xml"
```

确认 `appcast.xml` 中 `enclosure` 的下载地址指向本次 DMG，并且包含 `sparkle:edSignature`。将 `appcast.xml` 和 DMG 一同上传到 `v$VERSION` 的 GitHub Release。开启应用内更新的构建应嵌入公钥，私钥由维护者保管。发布前用上一版支持应用内更新的安装包试升一次。[Sparkle 发布说明](https://sparkle-project.org/documentation/publishing/)

## 看包体大小

```bash
python3 -I macos/Scripts/measure-bundle.py --app "$APP" --dmg "$DMG" \
  --signing-stage adhoc --compression UDZO --out "$OUT/measure-bundle.json"
```

报告会列出 App、核心、扣除核心后的客户端和 DMG 的大小。给命令加上 `--baseline` 及旧包报告的路径，就能比较同一核心、架构、签名阶段和压缩方式下的体积。
