# 连舟

连舟是支持 Apple 芯片和 Intel Mac 的原生 Swift VPN 客户端，主窗口用 SwiftUI，窗口生命周期和菜单栏用 AppKit。可通过界面导入旧版 EZ4Connect 的连接配置。应用部署目标为 macOS 13，最低系统版本仍需实机验证。

在主窗口左侧点击「新建配置」或切换已保存的配置。右侧显示 VPN 状态、本地代理地址和本次运行中的连接日志，可直接开关所选配置的「切换网络后重连」「连接失败时自动重试」和「定时保活」。点击「编辑配置」，可按「基本」「网络」「高级」设置服务器、认证、代理和 DNS。自动重试间隔和保活 URL 可在「高级」调整。登录信息可按需存入 macOS 钥匙串。左下角的「应用偏好」提供静默启动、登录项和版本检查。

点击左下角的「导入旧配置」可预览和导入旧配置。可以选择旧配置目录或单个 INI，选择是否记住登录信息及复制设备授信数据。导入后若需要自动连接、系统代理或登录项，请在新版里分别设置。账号密码默认传给核心进程的环境，能检查该进程环境的本机用户可能看到这些信息。

当前版本适用于普通代理模式。TUN 和系统代理的实际操作仍待实机验收。

## aTrust 网页登录

在 aTrust 的认证类型中选择 `cas` 或 `httpsOauth2`。账号密码可留空。登录页默认采用核心提供的地址，也可配置 HTTPS 地址或以 `/` 开头的同站路径。勾选在钥匙串中记住登录信息后，新版会保存自定义地址。网页完成后，点击「提交登录结果」，VPN 核心会验证结果并继续连接。浏览会话和登录结果仅用于当前认证。

CAS 和 OAuth2 已通过本机 HTTPS 模拟测试。不同单位的真实统一认证服务仍需分别联调。使用普通账号密码的 VPN 继续按原流程连接。

## 从 GitHub 检查更新

在「应用偏好 → 版本」点「检查更新」。连舟从公开的 GitHub 发行版中选择与当前应用对应的安装包。Apple 芯片版使用 `arm64`，Intel 版使用 `x86_64`。通过 Rosetta 运行 Intel 版时也继续更新 Intel 版。常规版查找更新的常规发行，试用版也会查找新版试用包。

发现新版后，点「下载并安装更新…」，在更新窗口确认安装。连舟通过 Sparkle 验证当前架构的更新清单和 DMG 签名，安装后重新打开。安装时会结束当前 VPN 会话，并按正常退出流程恢复应用设置过的系统代理。

如果发行版只有对应的 DMG，可点「从 GitHub 下载 DMG」手动安装。`v0.1.1` 及更早版本需要手动安装一次 `v0.2.0` 或更新版本。首次下载时，在「关于本机」查看芯片，Apple 芯片选 `-macos-arm64.dmg`，Intel 处理器选 `-macos-x86_64.dmg`。[连舟发行页](https://github.com/Syuryuuki/lianzhou-macos/releases)

## 在仓库根目录构建和测试

```bash
ARCH=$(uname -m)
OUT="$PWD/build/native-$ARCH"
xcodebuild -project macos/EZ4Connect.xcodeproj -scheme EZ4Connect \
  -destination "platform=macOS,arch=$ARCH" -configuration Debug \
  -derivedDataPath "$OUT" test
xcodebuild -project macos/EZ4Connect.xcodeproj -scheme EZ4Connect \
  -destination 'generic/platform=macOS' -configuration Release \
  -derivedDataPath "$OUT" "ARCHS=$ARCH" ONLY_ACTIVE_ARCH=NO CODE_SIGNING_ALLOWED=NO build
```

首次构建由 Xcode 下载 `Package.resolved` 锁定的 Sparkle。依赖下载完成后，测试可离线运行，无需真实 VPN 核心、服务器或账号。测试目标使用的 XCTest 需要 macOS 14 或更新版本，App 的部署目标为 macOS 13。Release 产物为 `$OUT/Build/Products/Release/EZ4Connect.app`。在 Apple 芯片 Mac 上也可以把 Release 命令里的 `ARCH` 设为 `x86_64` 交叉编译。

## 用固定核心制作安装包

常规发行使用 `主版本.次版本.修订版本`。例如，`0.2.0` 对应标签 `v0.2.0`。试用版在目标版本后加 `-preview.N`，例如 `v0.2.0-preview.1`。

在 `macos/Config/Base.xcconfig` 设置 `MARKETING_VERSION`，每次发包递增 `CURRENT_PROJECT_VERSION`。Sparkle 用构建号比较新旧版本。两个架构使用同一发行版本和构建号。

准备项目锁定版本的 Sparkle 工具，将 `SPARKLE_BIN` 指向发行归档解包后的 `bin` 目录。制包使用登录钥匙串中 `lianzhou-macos` 账户的正式 Sparkle 签名密钥。脚本会核对它与 `macos/Config/Release.xcconfig` 中的公钥匹配。两个架构和后续发行共用此密钥。换打包机时，将同一把密钥从安全备份导入钥匙串。[Sparkle 2.10.1 工具](https://github.com/sparkle-project/Sparkle/releases/tag/2.10.1) · [密钥管理说明](https://sparkle-project.org/documentation/#3-segue-for-security-concerns)

```bash
VERSION=0.2.0
OUT="$PWD/build/release-$VERSION"
mkdir -p "$PWD/build"
bash macos/Scripts/package-release.sh --out "$OUT" --sparkle-bin "$SPARKLE_BIN" --version "$VERSION"
```

`--out` 指向新目录。制作试用包时，将 `VERSION` 设为带 `-preview.N` 的完整版本号。脚本交叉编译两个架构，按各自的锁定文件下载、校验并加入核心，检查架构和最低 macOS 版本，再签名、制盘并验签。完整的发行文件在 `$OUT/assets` 中，审计报告在 `$OUT/work` 中。DMG 内的应用名为 `连舟.app`。

脚本采用本地签名。使用 Developer ID 分发时，在生成更新清单之前完成签名和公证，并基于定稿后的 DMG 生成更新签名。[Sparkle 签名说明](https://sparkle-project.org/documentation/#3-segue-for-security-concerns)

## 发布支持应用内更新的安装包

| 应用架构 | 安装包 | 签名更新清单 |
| --- | --- | --- |
| Apple 芯片 | `Lianzhou-<版本>-macos-arm64.dmg` | `appcast.xml` |
| Intel | `Lianzhou-<版本>-macos-x86_64.dmg` | `appcast-x86_64.xml` |

脚本分开生成清单，每个清单只包含该架构的 DMG，并核对下载地址、构建号、文件大小和签名。修改 DMG 后需重新生成对应清单。发布前分别试装两个安装包，用已有更新公钥的上一构建验证应用内升级。

在通过 CI 的 `main` 提交上创建 `v$VERSION` 标签并推送。用同次构建的四个文件创建 GitHub Release 草稿，确认资产文件名和 SHA-256 与制包输出一致，再公开发行。发行说明列出芯片选择、系统要求、签名状态和 DMG 摘要。试用包创建草稿时加 `--prerelease`，公开时省略 `--latest`。[Sparkle 发布说明](https://sparkle-project.org/documentation/publishing/)

```bash
ASSETS="$OUT/assets"
gh release create "v$VERSION" --verify-tag --draft --title "连舟 v$VERSION" \
  --notes-file "$RELEASE_NOTES" \
  "$ASSETS/Lianzhou-$VERSION-macos-arm64.dmg" "$ASSETS/appcast.xml" \
  "$ASSETS/Lianzhou-$VERSION-macos-x86_64.dmg" "$ASSETS/appcast-x86_64.xml"
```

```bash
(cd "$ASSETS" && shasum -a 256 ./*.dmg ./*.xml)
gh release view "v$VERSION" --json assets --jq '.assets[] | [.name, .digest] | @tsv'
```

确认草稿的四个摘要后，将常规发行公开并设为 Latest。

```bash
gh release edit "v$VERSION" --draft=false --latest
```

## 看包体大小

```bash
ARCH=arm64 # Intel 包改用 x86_64
APP="$OUT/work/$ARCH/derived/Build/Products/Release/EZ4Connect.app"
DMG="$OUT/assets/Lianzhou-$VERSION-macos-$ARCH.dmg"
python3 -I macos/Scripts/measure-bundle.py --app "$APP" --dmg "$DMG" \
  --signing-stage adhoc --compression UDZO --out "$OUT/measure-bundle-$ARCH.json"
```

报告会列出 App、核心、扣除核心后的客户端和 DMG 的大小。给命令加上 `--baseline` 及旧包报告的路径，就能比较同一核心、架构、签名阶段和压缩方式下的体积。
