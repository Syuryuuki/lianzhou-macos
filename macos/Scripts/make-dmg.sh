#!/bin/bash
# Build a local UDZO DMG from a staged macOS .app bundle.
#
# The staging manifest is fixed: the app bundle plus an "Applications"
# symlink, compressed with UDZO (zlib-level 9). The same script is used for
# the native candidate and for the Qt baseline, so both sides share the
# staging and compression rules.
#
# Offline only: no signing, notarization, upload or publication. The input
# .app is never modified. An existing --out file is refused unless --force is
# given (symlinked or non-regular destinations are always refused).
#
# Exit codes:
#   0  DMG created
#   1  failure
#   2  usage error

set -euo pipefail

PROG="$(basename "$0")"

usage() {
    cat <<EOF
Usage: $PROG --app PATH --out PATH [--volume-name NAME] [--verify] [--force]

Create a local UDZO DMG for a staged macOS app bundle.

Required:
  --app PATH          .app bundle to package. It must contain
                      Contents/MacOS/zju-connect as a regular file.
  --out PATH          output .dmg file. Its directory must already exist.

Optional:
  --volume-name NAME  mounted volume name (default: app name without .app)
  --verify            run "hdiutil verify" on the temporary image before
                      installing it at --out
  --force             replace an existing regular --out file. Symlinks and
                      other non-regular destinations are always refused.
  -h, --help          show this help.

Staging manifest: the app bundle and an "Applications" symlink. Compression
is fixed to UDZO (zlib-level 9). This script does not sign, notarize, upload
or publish anything, and does not modify the input bundle.
EOF
}

die() {
    printf '%s: error: %s\n' "$PROG" "$*" >&2
    exit 1
}

usage_error() {
    printf '%s: error: %s\n\n' "$PROG" "$*" >&2
    usage >&2
    exit 2
}

APP=""
OUT=""
VOLUME_NAME=""
VERIFY=0
FORCE=0

while [ "$#" -gt 0 ]; do
    case "$1" in
        --app)
            [ "$#" -ge 2 ] || usage_error "--app requires a value"
            APP="$2"
            shift 2
            ;;
        --out)
            [ "$#" -ge 2 ] || usage_error "--out requires a value"
            OUT="$2"
            shift 2
            ;;
        --volume-name)
            [ "$#" -ge 2 ] || usage_error "--volume-name requires a value"
            VOLUME_NAME="$2"
            shift 2
            ;;
        --verify)
            VERIFY=1
            shift
            ;;
        --force)
            FORCE=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            usage_error "unknown argument: $1"
            ;;
    esac
done

[ -n "$APP" ] || usage_error "--app is required"
[ -n "$OUT" ] || usage_error "--out is required"

for tool in ditto hdiutil plutil shasum stat; do
    command -v "$tool" >/dev/null 2>&1 || die "required tool not found: $tool"
done

[ -e "$APP" ] || die "app bundle not found: $APP"
[ -d "$APP" ] || die "app bundle is not a directory: $APP"
[ ! -L "$APP" ] || die "refusing a symlinked app bundle: $APP"
APP_ABS="$(cd "$APP" && pwd -P)" || die "cannot resolve app bundle path: $APP"
[ -d "$APP_ABS/Contents/MacOS" ] || die "invalid app bundle (missing Contents/MacOS): $APP_ABS"
[ ! -L "$APP_ABS/Contents/MacOS" ] || die "refusing a symlinked Contents/MacOS: $APP_ABS"
CORE="$APP_ABS/Contents/MacOS/zju-connect"
[ -e "$CORE" ] || die "pinned core is missing (run stage-core.sh first): $CORE"
[ ! -L "$CORE" ] || die "refusing a symlinked core: $CORE"
[ -f "$CORE" ] || die "core is not a regular file: $CORE"

case "$OUT" in
    /*) ;;
    *) OUT="$(pwd)/$OUT" ;;
esac
OUT_DIR="$(dirname "$OUT")"
OUT_NAME="$(basename "$OUT")"
[ -d "$OUT_DIR" ] || die "output directory does not exist: $OUT_DIR"
OUT_DIR="$(cd "$OUT_DIR" && pwd -P)" || die "cannot resolve output directory: $OUT_DIR"
OUT="$OUT_DIR/$OUT_NAME"
case "$OUT_NAME" in
    *.dmg) ;;
    *) usage_error "--out must end with .dmg: $OUT" ;;
esac
[ ! -L "$OUT" ] || die "refusing a symlinked output path: $OUT"
if [ -e "$OUT" ]; then
    [ "$FORCE" -eq 1 ] || die "output already exists (use --force to replace): $OUT"
    [ -f "$OUT" ] || die "existing output is not a regular file: $OUT"
fi
case "$OUT" in
    "$APP_ABS"/*) die "refusing to write the DMG inside the app bundle: $OUT" ;;
esac

APP_NAME="$(basename "$APP_ABS")"
# 安装盘使用应用的显示名，避免把 Xcode 的目标名称带给用户。
DISPLAY_NAME="$(plutil -extract CFBundleDisplayName raw -expect string -o - "$APP_ABS/Contents/Info.plist" 2>/dev/null || true)"
if [ -n "$DISPLAY_NAME" ]; then
    case "$DISPLAY_NAME" in
        .|..|*[/:]*|*[[:cntrl:]]*) die "CFBundleDisplayName 不能用作应用文件名" ;;
    esac
    APP_NAME="${DISPLAY_NAME%.app}.app"
fi
if [ -z "$VOLUME_NAME" ]; then
    VOLUME_NAME="${APP_NAME%.app}"
fi
[ -n "$VOLUME_NAME" ] || usage_error "--volume-name must not be empty"
case "$VOLUME_NAME" in
    */*) usage_error "--volume-name must not contain '/': $VOLUME_NAME" ;;
esac

WORK="$(mktemp -d "${TMPDIR:-/tmp}/ez4connect-dmg.XXXXXX")" || die "cannot create temporary directory"
STAGE="$WORK/staging"
TMP_IMG="$WORK/image.dmg"
MANIFEST="$WORK/staging-manifest.txt"

cleanup() {
    rm -rf "$WORK"
}
trap cleanup EXIT

mkdir -p "$STAGE" || die "cannot create staging directory"
ditto "$APP_ABS" "$STAGE/$APP_NAME" || die "cannot copy app bundle into staging"

ln -s /Applications "$STAGE/Applications" || die "cannot create Applications symlink in staging"

APP_BYTES="$(du -sk "$STAGE/$APP_NAME" | awk '{print $1 * 1024}')"
{
    printf 'compression: UDZO\n'
    printf 'zlibLevel: 9\n'
    printf 'volumeName: %s\n' "$VOLUME_NAME"
    printf 'app: %s\n' "$APP_NAME"
    printf 'core: Contents/MacOS/zju-connect bytes=%s\n' "$(stat -f '%z' "$CORE")"
    printf 'stagingBytes: %s\n' "$APP_BYTES"
    printf 'item: %s/\n' "$APP_NAME"
    printf 'item: Applications -> /Applications\n'
} > "$MANIFEST"

printf 'staging manifest:\n'
sed 's/^/  /' "$MANIFEST"

hdiutil create \
    -volname "$VOLUME_NAME" \
    -srcfolder "$STAGE" \
    -fs HFS+ \
    -format UDZO \
    -imagekey zlib-level=9 \
    -ov \
    "$TMP_IMG" >/dev/null || die "hdiutil create failed"

FORMAT="$(hdiutil imageinfo "$TMP_IMG" 2>/dev/null | awk -F': ' '/^Format: /{print $2; exit}')"
[ "$FORMAT" = "UDZO" ] || die "created image is not UDZO (format: ${FORMAT:-unknown})"

if [ "$VERIFY" -eq 1 ]; then
    hdiutil verify "$TMP_IMG" >/dev/null || die "hdiutil verify failed for the temporary image"
fi

TMP_SHA="$(shasum -a 256 "$TMP_IMG" | awk '{print $1}')"
TMP_BYTES="$(stat -f '%z' "$TMP_IMG")"

if [ "$FORCE" -ne 1 ] && [ -e "$OUT" ]; then
    die "output appeared while packaging (use --force to replace): $OUT"
fi
if [ -e "$OUT" ]; then
    [ -f "$OUT" ] || die "existing output is not a regular file: $OUT"
    mv -f "$TMP_IMG" "$OUT" || die "cannot replace output: $OUT"
else
    mv "$TMP_IMG" "$OUT" || die "cannot install output: $OUT"
fi
trap - EXIT
rm -rf "$WORK"

printf 'dmg: %s\n' "$OUT"
printf 'bytes: %s\n' "$TMP_BYTES"
printf 'sha256: %s\n' "$TMP_SHA"
printf 'compression: UDZO\n'
printf 'volumeName: %s\n' "$VOLUME_NAME"
printf 'staged: %s/ + Applications -> /Applications\n' "$APP_NAME"
printf 'note: no signing, notarization, upload or publication was performed\n'
