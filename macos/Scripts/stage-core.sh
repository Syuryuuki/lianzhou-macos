#!/bin/bash
# Stage the pinned zju-connect core into a macOS .app bundle.
#
# Offline only: this script never downloads, signs or notarizes anything.
# It verifies the binary SHA-256, that the binary is a thin Mach-O for the
# lock architecture (arm64 or x86_64), and that the app's main executable is
# a thin Mach-O of the same architecture, before copying it to
# Contents/MacOS/zju-connect. Existing files are left untouched unless --force
# is given, and symlinked targets are always refused.

set -euo pipefail

PROG="$(basename "$0")"

usage() {
    cat <<EOF
Usage: $PROG --lock PATH --core PATH --app PATH [--force]

Stage a pinned zju-connect binary into a macOS app bundle.

Required:
  --lock PATH   CoreBinary.lock.json with the expected binary SHA-256, arch
                (arm64 or x86_64) and minimum macOS version.
  --core PATH   Local zju-connect binary already verified against the lock.
  --app PATH    Existing .app bundle whose Contents/MacOS directory will
                receive the core.

Optional:
  --force       Replace an existing regular core file. Symlinked destinations
                are always refused.
  -h, --help    Show this help.

The app's main executable (CFBundleExecutable from Contents/Info.plist) must
be a thin Mach-O with the same architecture as the lock and core; a
cross-paired app and core are refused before anything is written.

The script does not use the network and does not sign or notarize anything.
It refuses app bundles in installed locations such as /Applications or
~/Applications; stage into a build directory instead.
EOF
}

die() {
    printf '%s: error: %s\n' "$PROG" "$*" >&2
    exit 1
}

usage_error() {
    printf '%s: error: %s\n' "$PROG" "$*" >&2
    printf '\n' >&2
    usage >&2
    exit 2
}

LOCK=""
CORE=""
APP=""
FORCE=0

while [ "$#" -gt 0 ]; do
    case "$1" in
        --lock)
            [ "$#" -ge 2 ] || usage_error "--lock requires a value"
            LOCK="$2"
            shift 2
            ;;
        --core)
            [ "$#" -ge 2 ] || usage_error "--core requires a value"
            CORE="$2"
            shift 2
            ;;
        --app)
            [ "$#" -ge 2 ] || usage_error "--app requires a value"
            APP="$2"
            shift 2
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

[ -n "$LOCK" ] || usage_error "--lock is required"
[ -n "$CORE" ] || usage_error "--core is required"
[ -n "$APP" ] || usage_error "--app is required"

[ -f "$LOCK" ] || die "lock file not found: $LOCK"
command -v plutil >/dev/null 2>&1 || die "plutil is required to read the lock file"
command -v lipo >/dev/null 2>&1 || die "lipo is required to inspect the core architecture"
command -v shasum >/dev/null 2>&1 || die "shasum is required to verify the core"

LOCK_ARCH="$(plutil -extract arch raw -o - "$LOCK" 2>/dev/null)" \
    || die "cannot read arch from lock: $LOCK"
LOCK_SHA="$(plutil -extract binary.sha256 raw -o - "$LOCK" 2>/dev/null)" \
    || die "cannot read binary.sha256 from lock: $LOCK"
LOCK_MINOS="$(plutil -extract binary.minOS raw -o - "$LOCK" 2>/dev/null || true)"

case "$LOCK_ARCH" in
    ''|*[!A-Za-z0-9_]*)
        die "lock arch is malformed: $LOCK"
        ;;
esac
case "$LOCK_SHA" in
    ''|*[!0-9a-fA-F]*)
        die "lock binary.sha256 must be 64 hex characters: $LOCK"
        ;;
esac
[ "${#LOCK_SHA}" -eq 64 ] || die "lock binary.sha256 must be 64 hex characters: $LOCK"
LOCK_SHA="$(printf '%s' "$LOCK_SHA" | tr '[:upper:]' '[:lower:]')"
if [ -n "$LOCK_MINOS" ]; then
    case "$LOCK_MINOS" in
        *[!0-9.]*)
            die "lock binary.minOS is malformed: $LOCK"
            ;;
    esac
fi

case "$LOCK_ARCH" in
    arm64|x86_64) ;;
    *) die "unsupported lock arch (expected arm64 or x86_64): $LOCK_ARCH ($LOCK)" ;;
esac

[ -e "$CORE" ] || die "core not found: $CORE"
[ -f "$CORE" ] || die "core is not a regular file: $CORE"

ACTUAL_SHA="$(shasum -a 256 "$CORE" | awk '{print $1}')" || die "cannot hash core: $CORE"
if [ "$ACTUAL_SHA" != "$LOCK_SHA" ]; then
    die "core SHA-256 mismatch (expected $LOCK_SHA, got $ACTUAL_SHA): $CORE"
fi

CORE_ARCHS="$(lipo -archs "$CORE" 2>/dev/null)" || die "core is not a Mach-O executable: $CORE"
set -- $CORE_ARCHS
if [ "$#" -ne 1 ] || [ "$1" != "$LOCK_ARCH" ]; then
    die "core must be a thin $LOCK_ARCH Mach-O (found: ${CORE_ARCHS:-none}): $CORE"
fi

if [ -n "$LOCK_MINOS" ]; then
    command -v vtool >/dev/null 2>&1 || die "vtool is required to verify the minimum macOS version"
    CORE_MINOS="$(
        vtool -show-build "$CORE" 2>/dev/null | awk '
            $1 == "minos" { minos = $2 }
            $1 == "version" { version = $2 }
            END {
                if (minos != "") print minos
                else if (version != "") print version
            }
        '
    )" || die "cannot determine the core's minimum macOS version with vtool"
    [ -n "$CORE_MINOS" ] || die "cannot determine the core's minimum macOS version with vtool"
    if [ "$CORE_MINOS" != "$LOCK_MINOS" ]; then
        die "core minimum macOS version mismatch (lock $LOCK_MINOS, binary $CORE_MINOS): $CORE"
    fi
fi

[ -d "$APP" ] || die "app bundle not found or not a directory: $APP"
if [ -L "$APP" ]; then
    die "refusing to stage through a symlinked app path: $APP"
fi

APP_ABS="$(cd "$APP" && pwd -P)" || die "cannot resolve app bundle path: $APP"

canonical_dir() {
    [ -d "$1" ] || return 1
    (cd "$1" && pwd -P)
}

# Canonicalize the protected locations too: on macOS /var is a symlink to
# /private/var, so a lexical comparison can otherwise miss a real path.
APPLICATIONS_ABS="$(canonical_dir /Applications 2>/dev/null || printf '/Applications')"
SYSTEM_APPLICATIONS_ABS="$(canonical_dir /System/Applications 2>/dev/null || printf '/System/Applications')"
HOME_ABS=""
if [ -n "${HOME:-}" ]; then
    HOME_ABS="$(canonical_dir "$HOME" 2>/dev/null || true)"
fi

case "$APP_ABS" in
    "$APPLICATIONS_ABS"/*|"$SYSTEM_APPLICATIONS_ABS"/*)
        die "refusing to modify an installed application bundle: $APP_ABS"
        ;;
esac
if [ -n "$HOME_ABS" ]; then
    case "$APP_ABS" in
        "$HOME_ABS"/Applications/*)
            die "refusing to modify an installed application bundle: $APP_ABS"
            ;;
    esac
fi

[ -d "$APP_ABS/Contents" ] || die "invalid app bundle (missing Contents): $APP_ABS"
if [ -L "$APP_ABS/Contents" ]; then
    die "refusing to stage through a symlinked Contents directory: $APP_ABS/Contents"
fi
[ -d "$APP_ABS/Contents/MacOS" ] || die "invalid app bundle (missing Contents/MacOS): $APP_ABS"
if [ -L "$APP_ABS/Contents/MacOS" ]; then
    die "refusing to stage through a symlinked Contents/MacOS directory: $APP_ABS/Contents/MacOS"
fi

INFO_PLIST="$APP_ABS/Contents/Info.plist"
[ -f "$INFO_PLIST" ] || die "invalid app bundle (missing Contents/Info.plist): $APP_ABS"
if [ -L "$INFO_PLIST" ]; then
    die "refusing a symlinked Info.plist: $INFO_PLIST"
fi
APP_EXE_NAME="$(plutil -extract CFBundleExecutable raw -o - "$INFO_PLIST" 2>/dev/null)" \
    || die "cannot read CFBundleExecutable from: $INFO_PLIST"
case "$APP_EXE_NAME" in
    ''|.|..|*/*)
        die "invalid CFBundleExecutable in $INFO_PLIST: ${APP_EXE_NAME:-<empty>}"
        ;;
esac
APP_EXE="$APP_ABS/Contents/MacOS/$APP_EXE_NAME"
if [ -L "$APP_EXE" ]; then
    die "refusing a symlinked main executable: $APP_EXE"
fi
[ -f "$APP_EXE" ] || die "app main executable is missing or not a regular file: $APP_EXE"
APP_EXE_ARCHS="$(lipo -archs "$APP_EXE" 2>/dev/null)" \
    || die "app main executable is not a Mach-O file: $APP_EXE"
set -- $APP_EXE_ARCHS
if [ "$#" -ne 1 ] || [ "$1" != "$LOCK_ARCH" ]; then
    die "app main executable architecture (${APP_EXE_ARCHS:-none}) does not match core/lock architecture ($LOCK_ARCH): $APP_EXE"
fi

DEST="$APP_ABS/Contents/MacOS/zju-connect"

if [ -e "$DEST" ] || [ -L "$DEST" ]; then
    [ "$FORCE" -eq 1 ] || die "core already exists (use --force to replace): $DEST"
    if [ -L "$DEST" ]; then
        die "refusing to replace a symlinked core: $DEST"
    fi
    [ -f "$DEST" ] || die "existing destination is not a regular file: $DEST"
fi

TMP_DEST="$(mktemp "$APP_ABS/Contents/MacOS/.zju-connect.XXXXXX")" \
    || die "cannot create a temporary file next to $DEST"

cleanup() {
    rm -f "$TMP_DEST"
}
trap cleanup EXIT

cp "$CORE" "$TMP_DEST" || die "cannot copy core to temporary file: $TMP_DEST"
chmod 755 "$TMP_DEST" || die "cannot set executable permissions on: $TMP_DEST"

STAGED_SHA="$(shasum -a 256 "$TMP_DEST" | awk '{print $1}')" || die "cannot hash staged core: $TMP_DEST"
if [ "$STAGED_SHA" != "$LOCK_SHA" ]; then
    die "copied core SHA-256 mismatch (expected $LOCK_SHA, got $STAGED_SHA)"
fi

mv -f "$TMP_DEST" "$DEST" || die "cannot install core at: $DEST"
trap - EXIT

printf 'staged core: %s\n' "$DEST"
printf 'sha256: %s\n' "$LOCK_SHA"
printf 'arch: %s (thin)\n' "$LOCK_ARCH"
if [ -n "$LOCK_MINOS" ]; then
    printf 'minOS: %s\n' "$LOCK_MINOS"
fi
printf 'bytes: %s\n' "$(stat -f '%z' "$DEST")"
