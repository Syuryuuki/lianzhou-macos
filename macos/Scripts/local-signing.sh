#!/bin/bash
# 固定发行证书只保存公有 DER；私钥导入本机钥匙串，不参与开发构建和公开 CI。
set -euo pipefail
umask 077

usage() {
    printf '用法：bash %s init|check|sign|verify [--keychain 钥匙串路径] [--app 应用路径]\n' "$0"
}

fail() {
    printf '本地签名失败：%s\n' "$*" >&2
    exit 1
}

SCRIPTS="$(cd "$(dirname "$0")" && pwd -P)"
CERTIFICATE="$(dirname "$SCRIPTS")/Config/LocalSigning.cer"
COMMON_NAME='Lianzhou Local Release Signing'
COMMAND="${1:-}"
[ "$#" -eq 0 ] || shift
KEYCHAIN=""
APP=""
while [ "$#" -gt 0 ]; do
    case "$1" in
        --keychain|--app)
            [ "$#" -ge 2 ] || fail "$1 缺少参数"
            case "$1" in
                --keychain) KEYCHAIN="$2" ;;
                --app) APP="$2" ;;
            esac
            shift 2
            ;;
        -h|--help) usage; exit 0 ;;
        *) fail "未知参数 $1" ;;
    esac
done
case "$COMMAND" in
    init|check) [ -z "$APP" ] || fail "$COMMAND 不接受 --app" ;;
    sign|verify) [ -n "$APP" ] || fail "$COMMAND 需要 --app" ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; exit 2 ;;
esac

# 私钥的中间文件放在仓库外，正常退出和失败都会清理。
TEMP="$(mktemp -d /private/tmp/lianzhou-local-signing.XXXXXX)"
PIN_TEMP=""
trap 'rm -rf "$TEMP"; [ -z "$PIN_TEMP" ] || rm -f "$PIN_TEMP"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

load_certificate() {
    [ -f "$CERTIFICATE" ] && [ ! -L "$CERTIFICATE" ] \
        || fail "缺少固定公有证书 ${CERTIFICATE}；首次使用请显式运行 init，换机请恢复原证书和私钥。"
    /usr/bin/openssl x509 -inform DER -in "$CERTIFICATE" -outform DER -out "$TEMP/public.cer" 2>/dev/null \
        && cmp -s "$CERTIFICATE" "$TEMP/public.cer" || fail "固定证书必须是纯公有 DER 证书"
    /usr/bin/openssl x509 -inform DER -in "$CERTIFICATE" -checkend 0 -noout >/dev/null \
        || fail "固定证书已过期，不能自动换证书或退回 ad hoc"
    FINGERPRINT="$(/usr/bin/openssl x509 -inform DER -in "$CERTIFICATE" -noout -fingerprint -sha1)"
    FINGERPRINT="$(printf '%s' "${FINGERPRINT#*=}" | tr -d ':' | tr '[:upper:]' '[:lower:]')"
    [[ "$FINGERPRINT" =~ ^[0-9a-f]{40}$ ]] || fail "无法读取固定证书指纹"
}

select_keychain() {
    if [ -z "$KEYCHAIN" ]; then
        KEYCHAIN="$(/usr/bin/security default-keychain -d user)" || fail "找不到用户默认钥匙串"
        KEYCHAIN="${KEYCHAIN#*\"}"
        KEYCHAIN="${KEYCHAIN%\"*}"
    fi
    [ -f "$KEYCHAIN" ] || fail "钥匙串不存在：$KEYCHAIN"
}

check_identity() {
    local identities
    # 自签证书未设为系统信任，-v 会将它排除；不带 -v 仍检查证书和私钥是否成对存在。
    identities="$(/usr/bin/security find-identity -p codesigning "$KEYCHAIN")" \
        || fail "无法读取签名钥匙串"
    printf '%s\n' "$identities" | awk -v hash="$FINGERPRINT" \
        'tolower($2) == hash { found = 1 } END { exit !found }' \
        || fail "钥匙串缺少固定证书对应的私钥；请恢复原签名身份，不会重建证书或退回 ad hoc。"
}

initialize() {
    if [ -e "$CERTIFICATE" ] || [ -L "$CERTIFICATE" ]; then
        load_certificate
        select_keychain
        check_identity
        printf '固定签名身份已存在：%s\n' "$FINGERPRINT"
        return
    fi
    select_keychain
    # 丢失公有 pin 时也不能悄悄轮换已有私钥。
    if /usr/bin/security find-certificate -c "$COMMON_NAME" "$KEYCHAIN" >/dev/null 2>&1; then
        fail "钥匙串已有同名证书，请恢复原来的 LocalSigning.cer，不会生成新身份。"
    fi
    cat > "$TEMP/openssl.cnf" <<'CONFIG'
[req]
distinguished_name = subject
x509_extensions = signing
prompt = no
[subject]
CN = Lianzhou Local Release Signing
[signing]
basicConstraints = critical,CA:FALSE
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
subjectKeyIdentifier = hash
authorityKeyIdentifier = keyid:always
CONFIG
    /usr/bin/openssl req -new -x509 -newkey rsa:3072 -sha256 -days 3650 -nodes \
        -config "$TEMP/openssl.cnf" -keyout "$TEMP/private.pem" -out "$TEMP/public.pem" \
        > /dev/null 2> "$TEMP/openssl.log" || fail "创建自签代码签名证书失败"
    /usr/bin/openssl rand -hex 32 > "$TEMP/passphrase"
    /usr/bin/openssl pkcs12 -export -inkey "$TEMP/private.pem" -in "$TEMP/public.pem" \
        -out "$TEMP/identity.p12" -passout "file:$TEMP/passphrase" \
        > /dev/null 2> "$TEMP/openssl.log" || fail "准备钥匙串导入失败"
    /usr/bin/security import "$TEMP/identity.p12" -k "$KEYCHAIN" \
        -P "$(< "$TEMP/passphrase")" -T /usr/bin/codesign > /dev/null \
        || fail "导入签名身份失败"
    rm -f "$TEMP/private.pem" "$TEMP/identity.p12" "$TEMP/passphrase"
    # 同目录排他链接使 pin 原子出现；即使已有同名文件，也绝不覆盖。
    PIN_TEMP="$(mktemp "$CERTIFICATE.XXXXXX")" || fail "身份已导入，但不能写入公有 pin；请从钥匙串导出原公有证书恢复。"
    /usr/bin/openssl x509 -in "$TEMP/public.pem" -outform DER -out "$PIN_TEMP"
    chmod 644 "$PIN_TEMP"
    ln "$PIN_TEMP" "$CERTIFICATE" || fail "身份已导入，但公有 pin 已存在或无法写入；请恢复原公有证书。"
    rm -f "$PIN_TEMP"
    PIN_TEMP=""
    load_certificate
    check_identity
    printf '已建立固定签名身份：%s\n公有证书：%s\n请备份钥匙串中的证书及私钥，再把公有证书纳入版本管理。\n' "$FINGERPRINT" "$CERTIFICATE"
}

prepare_target() {
    local target="$1" info executable
    [ -e "$target" ] || fail "缺少待签名组件：$target"
    if [ -d "$target" ]; then
        case "$target" in
            *.framework) info="$target/Resources/Info.plist" ;;
            *) info="$target/Contents/Info.plist" ;;
        esac
        TARGET_IDENTIFIER="$(plutil -extract CFBundleIdentifier raw -o - "$info")" \
            || fail "组件缺少 bundle identifier：$target"
        executable="$(plutil -extract CFBundleExecutable raw -o - "$info")" \
            || fail "组件缺少可执行文件名：$target"
        case "$target" in
            *.framework) TARGET_BINARY="$target/$executable" ;;
            *) TARGET_BINARY="$target/Contents/MacOS/$executable" ;;
        esac
    else
        # 裸 Mach-O 的自动标识可能带构建 UUID，显式使用稳定文件名。
        TARGET_IDENTIFIER="$(basename "$target")"
        TARGET_BINARY="$target"
    fi
    [[ "$TARGET_IDENTIFIER" =~ ^[A-Za-z0-9._-]+$ ]] || fail "组件签名标识格式错误：$target"
    [ -f "$TARGET_BINARY" ] || fail "组件可执行文件不存在：$TARGET_BINARY"
    REQUIREMENT="identifier \"$TARGET_IDENTIFIER\" and certificate leaf = H\"$FINGERPRINT\""
}

verify_target() {
    local target="$1" arch arches requirements canonical
    prepare_target "$target"
    canonical="$(/usr/bin/csreq -r "=$REQUIREMENT" -t)"
    /usr/bin/codesign --verify --strict --all-architectures -R "=$REQUIREMENT" "$target"
    arches="$(/usr/bin/lipo -archs "$TARGET_BINARY")" || fail "无法读取组件架构：$TARGET_BINARY"
    [ -n "$arches" ] || fail "组件必须是 Mach-O：$TARGET_BINARY"
    for arch in $arches; do
        requirements="$(/usr/bin/codesign -d -r- --arch "$arch" "$target" 2>/dev/null)"
        [ "$requirements" = "designated => $canonical" ] \
            || fail "$target ($arch) 的 DR 必须只包含固定标识和证书约束，不能绑定 cdhash"
        rm -f "$TEMP/leaf0"
        /usr/bin/codesign -d --arch "$arch" --extract-certificates="$TEMP/leaf" "$target" 2>/dev/null \
            || fail "无法提取签名证书：$target ($arch)"
        cmp -s "$CERTIFICATE" "$TEMP/leaf0" || fail "$target ($arch) 的签名证书与仓库不匹配"
    done
}

if [ "$COMMAND" = init ]; then
    initialize
    exit 0
fi
load_certificate
if [ "$COMMAND" != verify ]; then
    select_keychain
    check_identity
fi
if [ "$COMMAND" = check ]; then
    printf '固定签名身份就绪：%s\n' "$FINGERPRINT"
    exit 0
fi

[ -d "$APP" ] && [ ! -L "$APP" ] || fail "应用必须是实际目录：$APP"
APP="$(cd "$APP" && pwd -P)"
FRAMEWORK="$APP/Contents/Frameworks/Sparkle.framework"
TARGETS=(
    "$APP/Contents/MacOS/zju-connect"
    "$FRAMEWORK/Autoupdate"
    "$FRAMEWORK/Updater.app"
    "$FRAMEWORK/XPCServices/Downloader.xpc"
    "$FRAMEWORK/XPCServices/Installer.xpc"
    "$FRAMEWORK"
    "$APP"
)
# 先确认结构完整，再从内到外签名。显式替换 DR，保留 Sparkle 原有权限和运行标志。
for target in "${TARGETS[@]}"; do
    prepare_target "$target"
done
for target in "${TARGETS[@]}"; do
    if [ "$COMMAND" = sign ]; then
        prepare_target "$target"
        /usr/bin/codesign --force --sign "$FINGERPRINT" --keychain "$KEYCHAIN" --timestamp=none \
            --preserve-metadata=entitlements,flags --identifier "$TARGET_IDENTIFIER" \
            -r "=designated => $REQUIREMENT" "$target"
    fi
    verify_target "$target"
done
/usr/bin/codesign --verify --deep --strict --all-architectures "$APP"
printf '固定证书签名与所有架构的 DR 验证通过：%s\n' "$APP"
