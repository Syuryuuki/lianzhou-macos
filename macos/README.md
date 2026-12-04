# 连舟

连舟是支持 Apple 芯片和 Intel Mac 的原生 Swift VPN 客户端，主窗口用 SwiftUI，窗口生命周期和菜单栏用 AppKit。可通过界面导入旧版 EZ4Connect 的连接配置。应用部署目标为 macOS 13，最低系统版本仍需实机验证。

在主窗口左侧点击「新建配置」或切换已保存的配置。右侧显示 VPN 状态、本地代理地址和本次运行中的连接日志，可直接开关所选配置的「切换网络后重连」「连接失败时自动重试」和「定时保活」。点击「编辑配置」，可按「基本」「网络」「高级」设置服务器、认证、代理和 DNS。自动重试间隔和保活 URL 可在「高级」调整。登录信息可按需存入 macOS 钥匙串。左下角的「应用偏好」提供静默启动、登录项和版本检查。

点击左下角的「导入旧配置」可预览和导入旧配置。可以选择旧配置目录或单个 INI，选择是否记住登录信息及复制设备授信数据。导入后若需要自动连接、系统代理或登录项，请在新版里分别设置。账号密码默认传给核心进程的环境，能检查该进程环境的本机用户可能看到这些信息。

当前版本适用于普通代理模式。TUN 和系统代理的实际操作仍待实机验收。

## aTrust 网页登录

在 aTrust 的认证类型中选择 `cas` 或 `httpsOauth2`。账号密码可留空。登录页默认采用核心提供的地址，也可配置 HTTPS 地址或以 `/` 开头的同站路径。勾选在钥匙串中记住登录信息后，新版会保存自定义地址。网页完成后，点击「提交登录结果」，VPN 核心会验证结果并继续连接。浏览会话和登录结果仅用于当前认证。

CAS 和 OAuth2 已通过本机 HTTPS 模拟测试。不同单位的真实统一认证服务仍需分别联调。使用普通账号密码的 VPN 继续按原流程连接。

## 从 GitHub 检查更新

在「应用偏好 → 版本与更新」可以开关「自动检查更新」，或随时点「检查更新」。发行包的新安装默认开启；升级时，已有设置会按原活动连接配置迁移一次，之后切换连接配置不影响这个开关。

开启后，连舟启动约 30 秒后判断是否需要检查；正常情况下每 24 小时查一次，连舟一直留在菜单栏也会检查。发现新版时，右键连舟菜单会多一条「发现新版本…」的文字，点它可打开版本页。后台检查不弹窗，不会下载或安装，也不会断开 VPN。

连舟从公开的 GitHub 发行版中选择与当前应用对应的安装包。Apple 芯片版使用 `arm64`，Intel 版使用 `x86_64`。通过 Rosetta 运行 Intel 版时也继续更新 Intel 版。常规版查找更新的常规发行，试用版也会查找新版试用包。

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

### 建立固定本地代码签名身份

发行应用使用同一张自签代码签名证书。仓库中的 `macos/Config/LocalSigning.cer` 是公有 DER 证书，也是固定身份的校验依据；私钥只留在打包机钥匙串。应用的指定要求（DR）固定为原 bundle identifier 加叶证书指纹，不含随构建内容变化的 `cdhash`。两个架构及后续版本使用同一身份。Xcode 的普通开发构建和公开 CI 继续使用原配置，不依赖发行私钥。

只有首次建立发行身份、且仓库还没有公有证书时，才由发行维护者显式运行一次：

```bash
bash macos/Scripts/local-signing.sh init
bash macos/Scripts/local-signing.sh check
openssl x509 -inform DER -in macos/Config/LocalSigning.cer -noout -subject -fingerprint -sha256
```

默认使用当前用户的默认钥匙串，通常是 `login.keychain-db`。可给命令加 `--keychain /绝对路径/发行.keychain-db`，指定已建立并解锁的专用本地钥匙串。初始化使用系统 `openssl` 生成 RSA 3072、SHA-256、仅供代码签名的自签证书，有效期 10 年；中间私钥和导入文件在仓库外的受保护临时目录中，导入后清理。导入仅授权 `/usr/bin/codesign` 访问私钥，不开放给任意应用，不改钥匙串分区或系统信任设置。证书显示「未受信任」是预期行为，无须设为「始终信任」。

初始化将公有证书原子写入固定路径，绝不覆盖已有证书。将该公有证书随发行流程一同纳入版本管理。已有 pin 时，`init` 只检查原身份；没有对应私钥、证书不匹配或过期都直接报错，不重新生成，也不退回 ad hoc。即使 pin 文件丢失，只要指定钥匙串已有同名证书，初始化也拒绝轮换身份。应从仓库恢复原公有证书；若首次初始化已导入身份但写 pin 失败，从「钥匙串访问」导出该身份的公有 DER 证书到上述路径，再运行 `check`。

### 备份与恢复发行私钥

建立后立即在「钥匙串访问」中打开选定钥匙串的「我的证书」，找到 `Lianzhou Local Release Signing`，确认它能展开显示私钥。选中该签名身份，使用「文件 → 导出项目」导出加密的 `.p12`，设置独立强口令并把口令分开保管。备份放在仓库、构建目录和发行资产目录以外的安全位置。公有 `.cer` 不含私钥，不能代替这份备份；不要提交私钥、`.p12`、`.pfx` 或包含私钥的 PEM 文件。

换机时，先获取仓库中的原 `LocalSigning.cer`，再用「钥匙串访问」把原加密 `.p12` 导入默认或专用钥匙串，保留默认信任设置。也可使用下面的命令，导入口令由系统安全窗口输入，命令中不写密码：

```bash
security import "$SIGNING_BACKUP" -k "$SIGNING_KEYCHAIN" -T /usr/bin/codesign
bash macos/Scripts/local-signing.sh check --keychain "$SIGNING_KEYCHAIN"
```

`SIGNING_BACKUP` 指向仓库外的加密 `.p12`，`SIGNING_KEYCHAIN` 指向目标钥匙串。不要在新机器重新生成同名证书；相同名称不代表相同身份。丢失原私钥后，公有证书无法恢复签名能力，应先恢复安全备份。新证书属于身份迁移，不能当作普通版本更新悄悄替换。

### 制作发行安装包

准备项目锁定版本的 Sparkle 工具，将 `SPARKLE_BIN` 指向发行归档解包后的 `bin` 目录。制包使用登录钥匙串中 `lianzhou-macos` 账户的正式 Sparkle 签名密钥。脚本会核对它与 `macos/Config/Release.xcconfig` 中的公钥匹配。两个架构和后续发行共用此密钥。换打包机时，将同一把密钥从安全备份导入钥匙串。这把更新签名密钥与上述代码签名证书用途不同，均须保留。[Sparkle 2.10.1 工具](https://github.com/sparkle-project/Sparkle/releases/tag/2.10.1) · [密钥管理说明](https://sparkle-project.org/documentation/#3-segue-for-security-concerns)

```bash
VERSION=0.2.0
OUT="$PWD/build/release-$VERSION"
mkdir -p "$PWD/build"
bash macos/Scripts/package-release.sh --out "$OUT" --sparkle-bin "$SPARKLE_BIN" --version "$VERSION"
```

`--out` 指向新目录。制作试用包时，将 `VERSION` 设为带 `-preview.N` 的完整版本号。专用签名钥匙串需给制包命令加 `--signing-keychain "$SIGNING_KEYCHAIN"`。脚本先检查原代码签名私钥和 Sparkle 更新密钥，再交叉编译两个架构，按锁定文件下载、校验并加入核心。检查架构和最低 macOS 版本后，从核心、Sparkle 辅助进程、framework 到主应用逐层签名，保留 Sparkle 原有权限和运行标志，并严格校验每个架构切片的叶证书和 DR。两个架构主应用的 DR 必须完全一致，结果保存在 `$OUT/work/<架构>/designated-requirement.txt`。完整发行文件在 `$OUT/assets` 中，审计报告在 `$OUT/work` 中；DMG 内的应用名为 `连舟.app`。

无需私钥即可用仓库中的公有证书重新验签：

```bash
bash macos/Scripts/local-signing.sh verify --app "$APP"
codesign -d -r- "$APP"
```

从旧 ad hoc 版本首次迁移时，macOS 仍可能要求重新授权已有钥匙串项目一次；固定签名不会改写旧项目的访问权限。允许新身份访问后，后续发行继续使用这张证书和同一 bundle identifier，便可保持身份不随应用内容变化。无须删除已有登录信息或修改凭据存储。开发用 ad hoc 构建仍是另一种签名身份。

此自签证书用于保持应用身份，不提供 Apple Developer ID 或公证；首次下载的系统放行规则仍适用。它不替换 `Release.xcconfig` 中的 Sparkle 更新公钥。[Apple 代码签名身份与要求](https://developer.apple.com/library/archive/documentation/Security/Conceptual/CodeSigningGuide/Procedures/Procedures.html) · [Sparkle 签名说明](https://sparkle-project.org/documentation/#3-segue-for-security-concerns)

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
  --signing-stage local-self-signed --compression UDZO --out "$OUT/measure-bundle-$ARCH.json"
```

报告会列出 App、核心、扣除核心后的客户端和 DMG 的大小。给命令加上 `--baseline` 及旧包报告的路径，就能比较同一核心、架构、签名阶段和压缩方式下的体积。
