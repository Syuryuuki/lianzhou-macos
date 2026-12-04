#!/bin/bash
# 从锁定的源码和 VPN 核心制作两套 DMG 及各自的签名更新清单。
set -euo pipefail

usage() {
    printf '用法：bash %s --out 新目录 --sparkle-bin BIN目录 [--version X.Y.Z[-preview.N]] [--signing-keychain 钥匙串路径]\n' "$0"
}

fail() {
    printf '制包失败：%s\n' "$*" >&2
    exit 1
}

OUT=""
SPARKLE_BIN=""
VERSION=""
SIGNING_KEYCHAIN=""
RELEASE_REPO=Syuryuuki/lianzhou-macos
KEY_ACCOUNT="${RELEASE_REPO##*/}"
while [ "$#" -gt 0 ]; do
    case "$1" in
        --out|--sparkle-bin|--version|--signing-keychain)
            [ "$#" -ge 2 ] || fail "$1 缺少参数"
            case "$1" in
                --out) OUT="$2" ;;
                --sparkle-bin) SPARKLE_BIN="$2" ;;
                --version) VERSION="$2" ;;
                --signing-keychain) SIGNING_KEYCHAIN="$2" ;;
            esac
            shift 2
            ;;
        -h|--help) usage; exit 0 ;;
        *) fail "未知参数 $1" ;;
    esac
done

[ -n "$OUT" ] && [ -n "$SPARKLE_BIN" ] || { usage >&2; exit 2; }
version_pattern='^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-preview\.[1-9][0-9]*)?$'
[ -z "$VERSION" ] || [[ "$VERSION" =~ $version_pattern ]] || fail "发行版本格式错误：$VERSION"

SCRIPTS="$(cd "$(dirname "$0")" && pwd -P)"
MACOS="$(dirname "$SCRIPTS")"
REPO="$(dirname "$MACOS")"
# 固定代码签名身份与 Sparkle 更新密钥独立；缺少原私钥时在下载和构建前失败。
bash "$SCRIPTS/local-signing.sh" check --keychain "$SIGNING_KEYCHAIN"
case "$OUT" in
    /*) ;;
    *) OUT="$PWD/$OUT" ;;
esac
SPARKLE_BIN="$(cd "$SPARKLE_BIN" && pwd -P)" || fail "找不到 Sparkle 工具目录"
for tool in generate_keys generate_appcast sign_update; do
    [ -x "$SPARKLE_BIN/$tool" ] || fail "缺少 Sparkle 工具 $tool"
done
PUBLIC_KEY="$("$SPARKLE_BIN/generate_keys" --account "$KEY_ACCOUNT" -p)" \
    || fail "钥匙串缺少 $KEY_ACCOUNT 的 Sparkle 密钥。请按构建说明恢复正式更新密钥。"
[[ "$PUBLIC_KEY" =~ ^[A-Za-z0-9+/]{43}=$ ]] || fail "Sparkle 公钥格式错误"
EXPECTED_PUBLIC_KEY="$(awk '$1 == "LIANZHOU_UPDATE_PUBLIC_KEY" && $2 == "=" { print $3 }' "$MACOS/Config/Release.xcconfig")"
[ "$PUBLIC_KEY" = "$EXPECTED_PUBLIC_KEY" ] || fail "钥匙串的密钥与连舟正式更新公钥不匹配"

mkdir "$OUT" || fail "输出目录必须是新目录，且上一级目录已存在：$OUT"
OUT="$(cd "$OUT" && pwd -P)"
mkdir "$OUT/work" "$OUT/pending"

read_value() {
    plutil -extract "$1" raw -o - "$2"
}

BUILD_OPTIONS=(
    -quiet -project "$MACOS/EZ4Connect.xcodeproj" -scheme EZ4Connect
    -configuration Release -destination 'generic/platform=macOS'
    -clonedSourcePackagesDirPath "$OUT/work/packages"
    -onlyUsePackageVersionsFromResolvedFile
    CODE_SIGNING_ALLOWED=NO ONLY_ACTIVE_ARCH=NO
    LIANZHOU_AUTOMATIC_UPDATE_CHECKS_DEFAULT=YES
)
if [ -n "$VERSION" ]; then
    BUILD_OPTIONS+=("LIANZHOU_RELEASE_VERSION=$VERSION")
fi

verify_feed() {
    local feed="$1" dmg="$2" url="$3" build="$4" marketing="$5" signature
    "$SPARKLE_BIN/sign_update" --account "$KEY_ACCOUNT" --verify "$feed"
    signature="$(python3 -I - "$feed" "$dmg" "$url" "$build" "$marketing" <<'PY'
from pathlib import Path
import sys
import xml.etree.ElementTree as ET

feed, dmg, url, build, marketing = sys.argv[1:]
root = ET.parse(feed).getroot()
namespace = {"sparkle": "http://www.andymatuschak.org/xml-namespaces/sparkle"}
items = root.findall("./channel/item")
enclosures = root.findall(".//enclosure")
if len(items) != 1 or len(enclosures) != 1:
    sys.exit(f"{feed} 必须只包含一个安装包")
item = items[0]
enclosure = item.find("enclosure")
if (enclosure is None or enclosure.get("url") != url
        or enclosure.get("length") != str(Path(dmg).stat().st_size)
        or item.findtext("sparkle:version", namespaces=namespace) != build
        or item.findtext("sparkle:shortVersionString", namespaces=namespace) != marketing):
    sys.exit(f"{feed} 与当前 DMG 的地址、大小或版本不一致")
signature = enclosure.get(f"{{{namespace['sparkle']}}}edSignature")
if not signature:
    sys.exit(f"{feed} 缺少 DMG 的 EdDSA 签名")
print(signature)
PY
)" || fail "更新清单校验失败：$feed"
    "$SPARKLE_BIN/sign_update" --account "$KEY_ACCOUNT" --verify "$dmg" "$signature"
}

RELEASE_VERSION=""
RELEASE_BUILD=""
RELEASE_REQUIREMENT=""

package_arch() {
    local arch="$1" lock="$2" feed_name="$3"
    local work="$OUT/work/$arch" core archive url sha app info marketing version build
    local requirement dmg_name download_prefix
    mkdir -p "$work/download" "$work/extracted" "$work/feed"
    archive="$work/download/core.zip"
    core="$work/extracted/zju-connect"
    url="$(read_value url "$lock")"
    sha="$(read_value archive.sha256 "$lock")"
    curl --fail --location --retry 3 --silent --show-error \
        --proto '=https' --proto-redir '=https' -o "$archive" "$url"
    [ "$(stat -f '%z' "$archive")" = "$(read_value archive.sizeBytes "$lock")" ] \
        || fail "$arch 核心压缩包大小与锁定值不一致"
    printf '%s  %s\n' "$sha" "$archive" | shasum -a 256 -c
    unzip -p "$archive" zju-connect > "$core"

    xcodebuild "${BUILD_OPTIONS[@]}" -derivedDataPath "$work/derived" "ARCHS=$arch" build
    app="$work/derived/Build/Products/Release/EZ4Connect.app"
    info="$app/Contents/Info.plist"
    marketing="$(read_value CFBundleShortVersionString "$info")"
    version="$(read_value LianzhouReleaseVersion "$info")"
    build="$(read_value CFBundleVersion "$info")"
    [[ "$version" =~ $version_pattern ]] && [ "$version" = "${VERSION:-$marketing}" ] \
        && [ "${version%%-preview.*}" = "$marketing" ] || fail "$arch 应用发行版本与构建设置不一致"
    [ "$(read_value SUPublicEDKey "$info")" = "$PUBLIC_KEY" ] || fail "$arch 更新公钥未写入应用"
    if [ -z "$RELEASE_VERSION" ]; then
        RELEASE_VERSION="$version"
        RELEASE_BUILD="$build"
    fi
    [ "$version" = "$RELEASE_VERSION" ] && [ "$build" = "$RELEASE_BUILD" ] \
        || fail "两个架构的发行版本和构建号必须一致"

    bash "$SCRIPTS/stage-core.sh" --lock "$lock" --core "$core" --app "$app"
    cp "$lock" "$app/Contents/Resources/CoreBinary.lock.json"
    bash "$SCRIPTS/audit-bundle.sh" --app "$app" --lock "$lock" --arch "$arch" \
        --project "$MACOS/EZ4Connect.xcodeproj" --workflow "$REPO/.github/workflows" \
        --report "$work/audit.txt"

    bash "$SCRIPTS/local-signing.sh" sign --keychain "$SIGNING_KEYCHAIN" --app "$app"
    requirement="$(codesign -d -r- "$app" 2>/dev/null)"
    [ -n "$RELEASE_REQUIREMENT" ] || RELEASE_REQUIREMENT="$requirement"
    [ "$requirement" = "$RELEASE_REQUIREMENT" ] || fail "两个架构应用的签名 DR 必须一致"
    printf '%s\n' "$requirement" > "$work/designated-requirement.txt"

    dmg_name="Lianzhou-$version-macos-$arch.dmg"
    bash "$SCRIPTS/make-dmg.sh" --app "$app" --out "$work/feed/$dmg_name" --volume-name '连舟' --verify
    download_prefix="https://github.com/$RELEASE_REPO/releases/download/v$version/"
    "$SPARKLE_BIN/generate_appcast" --account "$KEY_ACCOUNT" --maximum-deltas 0 \
        --download-url-prefix "$download_prefix" -o "$work/feed/$feed_name" "$work/feed"
    verify_feed "$work/feed/$feed_name" "$work/feed/$dmg_name" "$download_prefix$dmg_name" "$build" "$marketing"
    mv "$work/feed/$dmg_name" "$work/feed/$feed_name" "$OUT/pending/"
}

# 每个清单独立生成，只包含对应架构的 DMG。保留 Apple 芯片版的既有清单名。
package_arch arm64 "$MACOS/CoreBinary.lock.json" appcast.xml
package_arch x86_64 "$MACOS/CoreBinary.x86_64.lock.json" appcast-x86_64.xml
mv "$OUT/pending" "$OUT/assets"
printf '发行资产：%s\n' "$OUT/assets"
(cd "$OUT/assets" && shasum -a 256 ./*.dmg ./*.xml)
