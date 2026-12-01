#!/bin/bash
# Audit a macOS .app bundle for the native release gates:
#   - every file is listed; symlinks are counted, never followed
#   - Mach-O files are thin binaries for --arch (default arm64) except Sparkle's
#     upstream universal binaries; Sparkle's arm64+x86_64 binaries are checked
#     on the --arch slice, and target slices must support --max-minos
#   - every Mach-O dependency resolves inside the bundle or Apple system paths
#   - no Qt framework, dylib, plugin, qt.conf, WebEngine helper or Qt translation
#   - the pinned zju-connect core exists once, is executable and (with --lock)
#     matches the lock SHA-256, architecture and minimum macOS version
#   - optional Xcode project and workflow inputs do not mention Qt build/link steps
#
# Offline only: this script never downloads, signs or modifies the bundle.
#
# Exit codes:
#   0  audit passed
#   1  audit failed (problems are listed in the report)
#   2  usage error

set -uo pipefail

PROG="$(basename "$0")"
CORE_REL="Contents/MacOS/zju-connect"

usage() {
    cat <<EOF
Usage: $PROG [--app PATH] [--lock PATH] [--project PATH] [--workflow PATH]
             [--arch arm64|x86_64] [--max-minos VERSION]
             [--report PATH [--force]]

Audit a native macOS app bundle and optional build inputs.

Options:
  --app PATH          .app bundle to audit (full file/Mach-O/core checks).
  --lock PATH         CoreBinary.lock.json; requires --app and verifies the
                      staged core SHA-256, --arch slice and minimum macOS
                      version. Run this before re-signing the core: signing
                      changes its SHA-256.
  --project PATH      .xcodeproj bundle or project.pbxproj to scan for Qt link
                      inputs. When a .xcodeproj directory is given, sibling
                      Config/*.xcconfig files are scanned too.
  --workflow PATH     workflow file or directory of *.yml/*.yaml files to scan
                      for Qt install/link steps.
  --arch ARCH         target architecture for the Mach-O checks (arm64 or
                      x86_64; default: arm64). Thin binaries must match it;
                      Sparkle's arm64+x86_64 universal binaries are checked on
                      this slice, and the lock arch must match too.
  --max-minos VER     reject Mach-O files whose minimum macOS version is newer
                      than VER (default: 13.0; pass an empty value to disable).
  --report PATH       write the report here instead of only stdout. An existing
                      path is refused unless --force is given.
  --force             allow replacing an existing --report file.
  -h, --help          show this help.

At least one of --app, --project or --workflow is required. The script is
read-only, does not use the network, and never signs, notarizes or uploads.
EOF
}

usage_error() {
    printf '%s: error: %s\n\n' "$PROG" "$*" >&2
    usage >&2
    exit 2
}

APP=""
LOCK=""
PROJECT=""
WORKFLOW=""
ARCH="arm64"
MAX_MINOS="13.0"
REPORT=""
FORCE=0

while [ "$#" -gt 0 ]; do
    case "$1" in
        --app)
            [ "$#" -ge 2 ] || usage_error "--app requires a value"
            APP="$2"
            shift 2
            ;;
        --lock)
            [ "$#" -ge 2 ] || usage_error "--lock requires a value"
            LOCK="$2"
            shift 2
            ;;
        --project)
            [ "$#" -ge 2 ] || usage_error "--project requires a value"
            PROJECT="$2"
            shift 2
            ;;
        --workflow)
            [ "$#" -ge 2 ] || usage_error "--workflow requires a value"
            WORKFLOW="$2"
            shift 2
            ;;
        --max-minos)
            [ "$#" -ge 2 ] || usage_error "--max-minos requires a value"
            MAX_MINOS="$2"
            shift 2
            ;;
        --arch)
            [ "$#" -ge 2 ] || usage_error "--arch requires a value"
            ARCH="$2"
            shift 2
            ;;
        --report)
            [ "$#" -ge 2 ] || usage_error "--report requires a value"
            REPORT="$2"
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

case "$ARCH" in
    arm64|x86_64) ;;
    *) usage_error "unsupported --arch (expected arm64 or x86_64): $ARCH" ;;
esac

[ -n "$APP$LOCK$PROJECT$WORKFLOW" ] \
    || usage_error "at least one of --app, --lock, --project or --workflow is required"
[ -z "$LOCK" ] || [ -n "$APP" ] || usage_error "--lock requires --app"

if [ -n "$REPORT" ]; then
    case "$REPORT" in
        /*) ;;
        *) REPORT="$(pwd)/$REPORT" ;;
    esac
    [ ! -L "$REPORT" ] || usage_error "report path is a symlink; refusing: $REPORT"
    if [ -e "$REPORT" ] && [ "$FORCE" -ne 1 ]; then
        usage_error "report already exists (use --force to replace): $REPORT"
    fi
    mkdir -p "$(dirname "$REPORT")" || usage_error "cannot create report directory for: $REPORT"
fi

RUN_DIR="$(mktemp -d "${TMPDIR:-/tmp}/ez4connect-audit.XXXXXX")" || exit 1
OUT="$RUN_DIR/report.txt"
ISSUES="$RUN_DIR/issues.txt"
: > "$OUT"
: > "$ISSUES"

cleanup() {
    rm -rf "$RUN_DIR"
}
trap cleanup EXIT

emit() {
    printf '%s\n' "$*" >> "$OUT"
}

issue() {
    printf '%s\n' "$*" >> "$ISSUES"
}

is_inside() {
    case "$1" in
        "$2"/*) return 0 ;;
        *) return 1 ;;
    esac
}

is_allowed_system() {
    case "$1" in
        /usr/lib/*|/System/*|/Library/Apple/System/Library/*) return 0 ;;
        *) return 1 ;;
    esac
}

is_forbidden_host() {
    case "$1" in
        /opt/homebrew/*|/usr/local/*|/Users/*|/private/tmp/*|/private/var/*|/tmp/*|/var/tmp/*|/var/folders/*|/Volumes/*)
            return 0
            ;;
        *) return 1 ;;
    esac
}

canonical_existing() {
    # Lexically canonicalize an existing path. The final component may be a
    # symlink; dependency targets are package-controlled build output.
    local path="$1" dir base
    [ -e "$path" ] || return 1
    dir="$(cd "$(dirname "$path")" 2>/dev/null && pwd -P)" || return 1
    base="$(basename "$path")"
    printf '%s/%s' "$dir" "$base"
}

version_gt() {
    # Exit 0 when version $1 is newer than version $2.
    awk -v a="$1" -v b="$2" '
        BEGIN {
            na = split(a, x, ".")
            nb = split(b, y, ".")
            n = (na > nb ? na : nb)
            for (i = 1; i <= n; i++) {
                if ((x[i] + 0) > (y[i] + 0)) exit 0
                if ((x[i] + 0) < (y[i] + 0)) exit 1
            }
            exit 1
        }
    '
}

macho_archs() {
    lipo -archs "$1" 2>/dev/null || true
}

macho_minos() {
    vtool -show-build "$@" 2>/dev/null | awk '
        $1 == "minos" { print $2; exit }
        $1 == "version" { version = $2 }
        END { if (version != "") print version }
    '
}

macho_sdk() {
    vtool -show-build "$@" 2>/dev/null | awk '$1 == "sdk" { print $2; exit }'
}

arch_count() {
    printf '%s' "$1" | wc -w | tr -d ' '
}

arch_contains() {
    case " $1 " in
        *" $2 "*) return 0 ;;
        *) return 1 ;;
    esac
}

# Sparkle ships arm64+x86_64 universal helper binaries; every other Mach-O is
# expected to be a thin slice for --arch.
is_sparkle_universal_macho() {
    case "$1" in
        Contents/Frameworks/Sparkle.framework/*) ;;
        *) return 1 ;;
    esac
    case "$2" in
        'arm64 x86_64'|'x86_64 arm64') return 0 ;;
        *) return 1 ;;
    esac
}

# Run otool on the slice selected for the current file. Thin binaries have no
# slice selector; Sparkle's universal binaries are inspected per --arch slice.
otool_macho() {
    local file="$1"
    shift
    if [ -n "${CURRENT_MACHO_ARCH:-}" ]; then
        otool -arch "$CURRENT_MACHO_ARCH" "$@" "$file" 2>/dev/null
    else
        otool "$@" "$file" 2>/dev/null
    fi
}

qtenv_path_check() {
    local rel="$1" lower
    lower="$(printf '%s' "$rel" | tr '[:upper:]' '[:lower:]')"
    case "$lower" in
        *qt*.framework*|*/libqt[0-9]*|*qtwebengineprocess*|*/qt.conf|*/translations/qt*.qm|*qtbase_*.qm|*qt_*.qm|*/libq*.dylib)
            issue "Qt-related file or directory in bundle: $rel"
            ;;
    esac
    case "$rel" in
        *"/venv/"*|*/venv|*"/site-packages/"*|*"/__pycache__/"*|*.pyc)
            issue "development artifact inside bundle: $rel"
            ;;
    esac
    case "$rel" in
        *"/opt/homebrew/"*|*"/usr/local/"*|*"/Cellar/"*)
            issue "build-host path inside bundle: $rel"
            ;;
    esac
    case "$rel" in
        *.dSYM|*.dSYM/*)
            issue "debug symbols inside bundle: $rel"
            ;;
    esac
}

check_resolved_path() {
    # $1 resolved path, $2 loading file (relative), $3 original dependency
    local path="$1" rel="$2" dep="$3" canon
    canon="$(canonical_existing "$path" || true)"
    if [ -z "$canon" ]; then
        issue "resolved dependency does not exist in $rel: $dep"
        return
    fi
    if is_inside "$canon" "$APP_ABS"; then
        emit "    dep $dep -> ${canon#"$APP_ABS"/} [bundle]"
        return
    fi
    if is_allowed_system "$canon"; then
        emit "    dep $dep -> $canon [system]"
        return
    fi
    if is_forbidden_host "$canon"; then
        issue "dependency resolves to a build-host path in $rel: $dep -> $canon"
    else
        issue "dependency resolves outside bundle/system prefixes in $rel: $dep -> $canon"
    fi
}

check_rpath_entries() {
    local file="$1" rel="$2" rpath
    while IFS= read -r rpath; do
        [ -n "$rpath" ] || continue
        case "$rpath" in
            @executable_path*|@loader_path*|@rpath*)
                ;;
            /*)
                if is_forbidden_host "$rpath"; then
                    issue "LC_RPATH points at a build-host path in $rel: $rpath"
                elif ! is_allowed_system "$rpath"; then
                    issue "LC_RPATH is outside system/bundle prefixes in $rel: $rpath"
                fi
                ;;
            *)
                issue "relative LC_RPATH in $rel: $rpath"
                ;;
        esac
    done <<EOF
$(otool_macho "$file" -l | awk '
    $1 == "cmd" && $2 == "LC_RPATH" { want = 1; next }
    want && $1 == "path" {
        line = $0
        sub(/^[ \t]*path /, "", line)
        sub(/ \(offset [0-9]+\)$/, "", line)
        print line
        want = 0
    }
')
EOF
}

resolve_dependency() {
    local file="$1" dep="$2" rel="$3"
    local tail rpath base candidate resolved rpaths

    case "$dep" in
        @rpath/*)
            tail="${dep#@rpath/}"
            resolved=""
            rpaths="$(otool_macho "$file" -l | awk '
                $1 == "cmd" && $2 == "LC_RPATH" { want = 1; next }
                want && $1 == "path" {
                    line = $0
                    sub(/^[ \t]*path /, "", line)
                    sub(/ \(offset [0-9]+\)$/, "", line)
                    print line
                    want = 0
                }
            ')"
            while IFS= read -r rpath; do
                [ -n "$rpath" ] || continue
                case "$rpath" in
                    @executable_path*)
                        base="$APP_ABS/Contents/MacOS${rpath#@executable_path}"
                        ;;
                    @loader_path*)
                        base="$(dirname "$file")${rpath#@loader_path}"
                        ;;
                    /*)
                        base="$rpath"
                        ;;
                    *)
                        continue
                        ;;
                esac
                candidate="$base/$tail"
                if [ -f "$candidate" ]; then
                    resolved="$candidate"
                    break
                fi
            done <<EOF
$rpaths
EOF
            if [ -z "$resolved" ]; then
                candidate="$APP_ABS/Contents/Frameworks/$tail"
                if [ -f "$candidate" ]; then
                    resolved="$candidate"
                fi
            fi
            if [ -z "$resolved" ]; then
                candidate="$(dirname "$file")/../Frameworks/$tail"
                if [ -f "$candidate" ]; then
                    resolved="$candidate"
                fi
            fi
            if [ -z "$resolved" ]; then
                issue "unresolved @rpath dependency in $rel: $dep"
            else
                check_resolved_path "$resolved" "$rel" "$dep"
            fi
            ;;
        @executable_path/*|@loader_path/*)
            case "$dep" in
                @executable_path/*)
                    candidate="$APP_ABS/Contents/MacOS/${dep#@executable_path/}"
                    ;;
                *)
                    candidate="$(dirname "$file")/${dep#@loader_path/}"
                    ;;
            esac
            if [ ! -f "$candidate" ]; then
                issue "unresolved bundle dependency in $rel: $dep"
            else
                check_resolved_path "$candidate" "$rel" "$dep"
            fi
            ;;
        /*)
            if is_forbidden_host "$dep"; then
                issue "dependency points at a build-host path in $rel: $dep"
            elif ! is_allowed_system "$dep"; then
                issue "dependency outside system prefixes in $rel: $dep"
            else
                emit "    dep $dep [system]"
            fi
            ;;
        *)
            issue "unresolvable dependency form in $rel: $dep"
            ;;
    esac
}

audit_macho() {
    local file="$1" rel="$2"
    local archs minos sdk dep dep_lines slice_arch
    MACHOS=$((MACHOS + 1))
    archs="$(macho_archs "$file")"
    slice_arch=""
    if is_sparkle_universal_macho "$rel" "$archs"; then
        # 保留 Sparkle 发布的辅助进程切片和签名，按目标架构切片检查系统版本。
        slice_arch="$ARCH"
    elif [ "$archs" = "$ARCH" ]; then
        slice_arch=""
    else
        issue "Mach-O is not a thin $ARCH binary: $rel (archs: ${archs:-unknown})"
        if [ "$(arch_count "$archs")" -gt 1 ] && arch_contains "$archs" "$ARCH"; then
            slice_arch="$ARCH"
        fi
    fi
    CURRENT_MACHO_ARCH="$slice_arch"

    if [ -n "$slice_arch" ]; then
        minos="$(macho_minos -arch "$slice_arch" "$file")"
        sdk="$(macho_sdk -arch "$slice_arch" "$file")"
    else
        minos="$(macho_minos "$file")"
        sdk="$(macho_sdk "$file")"
    fi

    emit "macho: $rel"
    emit "  archs: ${archs:-unknown} minOS: ${minos:-unknown} sdk: ${sdk:-unknown}"

    if [ -z "$minos" ]; then
        issue "cannot determine the minimum macOS version of: $rel"
    elif [ -n "$MAX_MINOS" ] && version_gt "$minos" "$MAX_MINOS"; then
        issue "Mach-O minimum macOS $minos is newer than --max-minos $MAX_MINOS: $rel"
    fi

    check_rpath_entries "$file" "$rel"

    dep_lines="$(otool_macho "$file" -L | tail -n +2)"
    dep_lines="$(printf '%s\n' "$dep_lines" | sed -E 's/^[[:space:]]+//; s/ \(compatibility version[^)]*\)//; s/ \(weak\)$//' | sed '/^$/d')"
    while IFS= read -r dep; do
        [ -n "$dep" ] || continue
        DEPS=$((DEPS + 1))
        resolve_dependency "$file" "$dep" "$rel"
    done <<EOF
$dep_lines
EOF
}

scan_build_inputs() {
    local path="$1" label="$2" hits line
    if [ ! -f "$path" ]; then
        issue "$label is not a regular file: $path"
        return
    fi
    hits="$(grep -Eni 'qmake|macdeployqt|aqtinstall|install-qt-action|QT_ROOT|QT_PLUGIN|libQt[0-9]?|Qt[0-9]+(Core|Gui|Widgets|Network|Svg|WebEngine)|Qt::|QtWebEngine|qt\.conf|brew[[:space:]]+install[^#]*[[:space:]]qt([[:space:]]|$)|/Qt/' "$path" 2>/dev/null || true)"
    if [ -n "$hits" ]; then
        issue "$label contains a Qt build/link input: $path"
        while IFS= read -r line; do
            emit "  $line"
        done <<EOF
$hits
EOF
    else
        emit "checked $label: $path"
    fi
}

scan_project() {
    local path="$1" pbx parent cfg
    if [ -d "$path" ]; then
        pbx="$path/project.pbxproj"
        if [ ! -f "$pbx" ]; then
            issue "Xcode project has no project.pbxproj: $path"
            return
        fi
        scan_build_inputs "$pbx" "Xcode project"
        parent="$(cd "$(dirname "$path")" && pwd -P)" || parent=""
        if [ -n "$parent" ] && [ -d "$parent/Config" ]; then
            for cfg in "$parent"/Config/*.xcconfig; do
                [ -e "$cfg" ] || continue
                scan_build_inputs "$cfg" "xcconfig"
            done
        fi
    elif [ -f "$path" ]; then
        scan_build_inputs "$path" "Xcode project"
    else
        issue "Xcode project path not found: $path"
    fi
}

scan_workflow() {
    local path="$1" file found=0
    if [ -d "$path" ]; then
        for file in "$path"/*.yml "$path"/*.yaml; do
            [ -f "$file" ] || continue
            found=1
            scan_build_inputs "$file" "workflow"
        done
        [ "$found" -eq 1 ] || issue "no workflow files found in: $path"
    elif [ -f "$path" ]; then
        scan_build_inputs "$path" "workflow"
    else
        issue "workflow path not found: $path"
    fi
}

FILES=0
LINKS=0
MACHOS=0
DEPS=0

emit "audit-bundle.sh report"
emit "generatedAt: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
emit "app: ${APP:-not-requested}"
emit "lock: ${LOCK:-not-requested}"
emit "project: ${PROJECT:-not-requested}"
emit "workflow: ${WORKFLOW:-not-requested}"
emit "arch: $ARCH"
emit "maxMinos: ${MAX_MINOS:-disabled}"
emit ""

if [ -n "$APP" ]; then
    for tool in plutil lipo otool vtool shasum find; do
        command -v "$tool" >/dev/null 2>&1 || issue "required tool not found: $tool"
    done

    APP_ABS=""
    if [ -L "$APP" ]; then
        issue "app path is a symlink; refusing to audit it: $APP"
    elif [ ! -d "$APP" ]; then
        issue "app bundle not found or not a directory: $APP"
    else
        APP_ABS="$(cd "$APP" && pwd -P)" || issue "cannot resolve app path: $APP"
    fi

    if [ -n "$APP_ABS" ]; then
        if [ ! -d "$APP_ABS/Contents" ] || [ -L "$APP_ABS/Contents" ]; then
            issue "invalid app bundle (Contents missing or symlinked): $APP_ABS"
        fi
        if [ ! -d "$APP_ABS/Contents/MacOS" ] || [ -L "$APP_ABS/Contents/MacOS" ]; then
            issue "invalid app bundle (Contents/MacOS missing or symlinked): $APP_ABS"
        fi

        LINKS="$(find "$APP_ABS" -type l -print 2>/dev/null | wc -l | tr -d ' ')"
        emit "files: regular files are listed below; symlinks counted but not followed: $LINKS"
        while IFS= read -r -d '' link; do
            raw_target="$(readlink "$link" 2>/dev/null || true)"
            [ -n "$raw_target" ] || continue
            case "$raw_target" in
                /*) candidate="$raw_target" ;;
                *) candidate="$(dirname "$link")/$raw_target" ;;
            esac
            canon_target="$(canonical_existing "$candidate" || true)"
            if [ -n "$canon_target" ] && ! is_inside "$canon_target" "$APP_ABS"; then
                issue "symlink escapes the bundle: ${link#"$APP_ABS"/} -> $raw_target"
            fi
        done < <(find "$APP_ABS" -type l -print0 2>/dev/null)

        while IFS= read -r -d '' file; do
            rel="${file#"$APP_ABS"/}"
            FILES=$((FILES + 1))
            qtenv_path_check "$rel"
            archs="$(macho_archs "$file")"
            if [ -n "$archs" ]; then
                audit_macho "$file" "$rel"
            else
                emit "file: $rel (not Mach-O)"
            fi
        done < <(find "$APP_ABS" -type f -print0 2>/dev/null)

        INFO_PLIST="$APP_ABS/Contents/Info.plist"
        EXE_REL=""
        if [ ! -f "$INFO_PLIST" ]; then
            issue "Info.plist is missing: $INFO_PLIST"
        else
            EXE_NAME="$(plutil -extract CFBundleExecutable raw -o - "$INFO_PLIST" 2>/dev/null || true)"
            case "$EXE_NAME" in
                ''|.|..|*/*)
                    issue "invalid CFBundleExecutable in $INFO_PLIST"
                    ;;
                *)
                    EXE_REL="Contents/MacOS/$EXE_NAME"
                    if [ ! -f "$APP_ABS/$EXE_REL" ]; then
                        issue "main executable is missing: $EXE_REL"
                    else
                        EXE_ARCHS="$(macho_archs "$APP_ABS/$EXE_REL")"
                        EXE_MINOS="$(macho_minos "$APP_ABS/$EXE_REL")"
                        emit "mainExecutable: $EXE_REL archs=${EXE_ARCHS:-unknown} minOS=${EXE_MINOS:-unknown}"
                        [ "$EXE_ARCHS" = "$ARCH" ] \
                            || issue "main executable is not a thin $ARCH binary (archs: ${EXE_ARCHS:-unknown})"
                        if [ -z "$EXE_MINOS" ]; then
                            issue "cannot determine the main executable minimum macOS version: $EXE_REL"
                        elif [ -n "$MAX_MINOS" ] && version_gt "$EXE_MINOS" "$MAX_MINOS"; then
                            issue "main executable minimum macOS $EXE_MINOS is newer than --max-minos $MAX_MINOS: $EXE_REL"
                        fi
                    fi
                    ;;
            esac
        fi

        CORE="$APP_ABS/$CORE_REL"
        if [ ! -e "$CORE" ] || [ -L "$CORE" ] || [ ! -f "$CORE" ]; then
            issue "pinned core is missing or not a regular file: $CORE_REL"
        else
            CORE_BYTES="$(stat -f '%z' "$CORE" 2>/dev/null || echo unknown)"
            CORE_SHA="$(shasum -a 256 "$CORE" | awk '{print $1}')"
            CORE_ARCHS="$(macho_archs "$CORE")"
            CORE_MINOS="$(macho_minos "$CORE")"
            emit "core: $CORE_REL bytes=$CORE_BYTES sha256=$CORE_SHA archs=${CORE_ARCHS:-unknown} minOS=${CORE_MINOS:-unknown}"
            [ -x "$CORE" ] || issue "core is not executable: $CORE_REL"
            [ "$CORE_ARCHS" = "$ARCH" ] \
                || issue "core is not a thin $ARCH binary (archs: ${CORE_ARCHS:-unknown})"

            if [ -n "$LOCK" ]; then
                if [ ! -f "$LOCK" ]; then
                    issue "lock file not found: $LOCK"
                else
                    LOCK_ARCH="$(plutil -extract arch raw -o - "$LOCK" 2>/dev/null || true)"
                    LOCK_SHA="$(plutil -extract binary.sha256 raw -o - "$LOCK" 2>/dev/null || true)"
                    LOCK_MINOS="$(plutil -extract binary.minOS raw -o - "$LOCK" 2>/dev/null || true)"
                    LOCK_SHA="$(printf '%s' "$LOCK_SHA" | tr '[:upper:]' '[:lower:]')"
                    [ -n "$LOCK_ARCH" ] || issue "lock is missing arch: $LOCK"
                    [ -n "$LOCK_SHA" ] || issue "lock is missing binary.sha256: $LOCK"
                    if [ -n "$LOCK_ARCH" ] && [ "$LOCK_ARCH" != "$ARCH" ]; then
                        issue "lock architecture $LOCK_ARCH does not match --arch $ARCH"
                    fi
                    if [ -n "$LOCK_ARCH" ] && [ "$CORE_ARCHS" != "$LOCK_ARCH" ]; then
                        issue "core architecture $CORE_ARCHS does not match lock $LOCK_ARCH"
                    fi
                    if [ -n "$LOCK_SHA" ] && [ "$CORE_SHA" != "$LOCK_SHA" ]; then
                        issue "core SHA-256 does not match lock (audit before re-signing the core): $CORE_REL"
                    fi
                    if [ -n "$LOCK_MINOS" ] && [ "$CORE_MINOS" != "$LOCK_MINOS" ]; then
                        issue "core minimum macOS $CORE_MINOS does not match lock $LOCK_MINOS"
                    fi
                    emit "lockCheck: sha256=$LOCK_SHA arch=$LOCK_ARCH minOS=${LOCK_MINOS:-unchecked}"
                fi
            else
                emit "lockCheck: skipped (no --lock; the SHA-256 cannot be checked)"
            fi
        fi

        CORE_DUPES="$(find "$APP_ABS" -type f -name 'zju-connect' -print 2>/dev/null)"
        CORE_COUNT="$(printf '%s\n' "$CORE_DUPES" | sed '/^$/d' | wc -l | tr -d ' ')"
        if [ "$CORE_COUNT" -ne 1 ]; then
            issue "expected exactly one zju-connect file, found $CORE_COUNT"
        fi
        while IFS= read -r dupe; do
            [ -n "$dupe" ] || continue
            [ "$dupe" = "$CORE" ] || issue "extra zju-connect copy in bundle: ${dupe#"$APP_ABS"/}"
        done <<EOF
$CORE_DUPES
EOF

        emit ""
        emit "machO files: $MACHOS"
        emit "dependencies examined: $DEPS"
    fi
    emit ""
fi

if [ -n "$PROJECT" ]; then
    emit "--- Xcode link inputs ---"
    scan_project "$PROJECT"
    emit ""
fi

if [ -n "$WORKFLOW" ]; then
    emit "--- workflow inputs ---"
    scan_workflow "$WORKFLOW"
    emit ""
fi

ISSUE_COUNT="$(wc -l < "$ISSUES" | tr -d ' ')"
emit "files examined: $FILES"
if [ "$ISSUE_COUNT" -eq 0 ]; then
    emit "AUDIT PASS"
else
    emit "issues ($ISSUE_COUNT):"
    while IFS= read -r line; do
        emit "  - $line"
    done < "$ISSUES"
    emit "AUDIT FAIL"
fi

cat "$OUT"

if [ -n "$REPORT" ]; then
    [ ! -L "$REPORT" ] || { printf '%s: error: report path became a symlink: %s\n' "$PROG" "$REPORT" >&2; exit 1; }
    if [ -e "$REPORT" ] && [ "$FORCE" -ne 1 ]; then
        printf '%s: error: report appeared while auditing (use --force): %s\n' "$PROG" "$REPORT" >&2
        exit 1
    fi
    cp "$OUT" "$REPORT" || { printf '%s: error: cannot write report: %s\n' "$PROG" "$REPORT" >&2; exit 1; }
fi

[ "$ISSUE_COUNT" -eq 0 ] && exit 0
exit 1
