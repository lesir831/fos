#!/usr/bin/env bash
set -euo pipefail

# Build, lay out, sign, optionally notarize/staple, and verify a distributable macOS disk image (.dmg)
# for FOS (Fast Open Save, arm64-only).
# Usage:
#   ./scripts/build_dmg.sh [--rebuild] [--configuration release|debug] [--app /path/to/FOS.app] \
#                          [--output /path/to/FOS.dmg] [--volname FOS] \
#                          [--sign-identity <id> | --adhoc] \
#                          [--notarize | --notarize-profile <profile>] \
#                          [--refresh-background] [--no-finder-layout]

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

REBUILD=false
CONFIGURATION="release"
APP_BUNDLE="${PROJECT_ROOT}/build/FOS.app"
OUTPUT_DMG=""
VOLNAME="FOS"
SKIP_FINDER_LAYOUT=false
REFRESH_BACKGROUND=false
SIGN_IDENTITY_ARG=""
EXPLICIT_ADHOC=false
NOTARIZE_ENABLED=false
NOTARIZE_PROFILE=""

# Calibrated DMG layout geometry (logical points, 660x420 inner content canvas)
DMG_CONTENT_W=660
DMG_CONTENT_H=420
DMG_TITLEBAR_H=28
DMG_WIN_LEFT=200
DMG_WIN_TOP=160
DMG_ICON_SIZE=96
DMG_TEXT_SIZE=13
DMG_LEFT_ICON_X=185
DMG_RIGHT_ICON_X=475
DMG_ICON_Y=184

while [[ $# -gt 0 ]]; do
    case "$1" in
        --rebuild)
            REBUILD=true
            shift
            ;;
        -c|--configuration)
            if [[ $# -lt 2 ]]; then
                echo "Error: $1 requires a value" >&2
                exit 1
            fi
            CONFIGURATION="$2"
            shift 2
            ;;
        --app)
            if [[ $# -lt 2 ]]; then
                echo "Error: $1 requires a value" >&2
                exit 1
            fi
            APP_BUNDLE="$2"
            shift 2
            ;;
        -o|--output)
            if [[ $# -lt 2 ]]; then
                echo "Error: $1 requires a value" >&2
                exit 1
            fi
            OUTPUT_DMG="$2"
            shift 2
            ;;
        --volname)
            if [[ $# -lt 2 ]]; then
                echo "Error: $1 requires a value" >&2
                exit 1
            fi
            VOLNAME="$2"
            shift 2
            ;;
        -s|--sign-identity)
            if [[ $# -lt 2 ]]; then
                echo "Error: $1 requires a value" >&2
                exit 1
            fi
            SIGN_IDENTITY_ARG="$2"
            shift 2
            ;;
        --adhoc)
            EXPLICIT_ADHOC=true
            shift
            ;;
        --notarize)
            NOTARIZE_ENABLED=true
            shift
            ;;
        --notarize-profile)
            if [[ $# -lt 2 ]]; then
                echo "Error: $1 requires a value" >&2
                exit 1
            fi
            NOTARIZE_ENABLED=true
            NOTARIZE_PROFILE="$2"
            shift 2
            ;;
        --refresh-background)
            REFRESH_BACKGROUND=true
            shift
            ;;
        --no-finder-layout)
            SKIP_FINDER_LAYOUT=true
            shift
            ;;
        -h|--help)
            cat <<EOF
Usage: $0 [options]

Options:
  --rebuild                   Rebuild FOS.app via scripts/build_app.sh before packaging
  -c, --configuration MODE    Build configuration passed to build_app.sh (default: release)
  --app PATH                  Input app bundle path (default: build/FOS.app)
  -o, --output PATH           Output DMG path (default: build/FOS-<version>-arm64.dmg)
  --volname NAME              Mounted DMG volume name (default: FOS)
  -s, --sign-identity ID      Codesigning identity name or SHA-1 (overrides FOS_SIGN_IDENTITY; '-' for ad-hoc)
  --adhoc                     Force ad-hoc signing ('-') for app rebuild and skip DMG signing
  --notarize                  Notarize & staple DMG (uses --notarize-profile, FOS_NOTARY_PROFILE, or 'Appchivist-notary')
  --notarize-profile PROFILE  Explicit xcrun notarytool keychain profile to notarize & staple the DMG
  --refresh-background        Regenerate Resources/DMG/background.{png,@2x.png,tiff} before staging
  --no-finder-layout          Skip live Finder AppleScript layout (uses Resources/DMG/DS_Store.template if present)
  -h, --help                  Show this help message

Environment:
  FOS_SIGN_IDENTITY           Default signing identity if --sign-identity / --adhoc are not passed
  FOS_NOTARY_PROFILE          Default notarytool keychain profile when --notarize is passed
EOF
            exit 0
            ;;
        *)
            echo "Unknown argument: $1" >&2
            exit 1
            ;;
    esac
done

if [[ "${EXPLICIT_ADHOC}" == "true" && -n "${SIGN_IDENTITY_ARG}" ]]; then
    echo "Error: --adhoc and --sign-identity cannot be used together" >&2
    exit 1
fi

if [[ "${CONFIGURATION}" != "debug" && "${CONFIGURATION}" != "release" ]]; then
    echo "Error: configuration must be 'debug' or 'release' (got '${CONFIGURATION}')" >&2
    exit 1
fi

if [[ "${NOTARIZE_ENABLED}" == "true" && -z "${NOTARIZE_PROFILE}" ]]; then
    NOTARIZE_PROFILE="${FOS_NOTARY_PROFILE:-Appchivist-notary}"
fi

# Resolve signing identity into RESOLVED_SIGN_IDENTITY, RESOLVED_SIGN_NAME, IS_REAL_CERT.
RESOLVED_SIGN_IDENTITY=""
RESOLVED_SIGN_NAME=""
IS_REAL_CERT="false"

resolve_signing_identity() {
    local requested="$1"
    local explicit_adhoc="$2"

    if [[ "${explicit_adhoc}" == "true" || "${requested}" == "-" ]]; then
        RESOLVED_SIGN_IDENTITY="-"
        RESOLVED_SIGN_NAME="ad-hoc (-)"
        IS_REAL_CERT="false"
        return 0
    fi

    local identities_raw
    identities_raw="$(security find-identity -v -p codesigning 2>/dev/null || true)"
    local id_re='^[[:space:]]*[0-9]+\)[[:space:]]+([0-9A-Fa-f]{40})[[:space:]]+"([^"]+)"'

    if [[ -n "${requested}" ]]; then
        local req_upper
        req_upper="$(printf '%s' "${requested}" | tr '[:lower:]' '[:upper:]')"

        local exact_sha="" exact_name=""
        local partial_count=0 partial_sha="" partial_name=""
        local line sha name sha_upper

        while IFS= read -r line; do
            if [[ "${line}" =~ ${id_re} ]]; then
                sha="${BASH_REMATCH[1]}"
                name="${BASH_REMATCH[2]}"
                sha_upper="$(printf '%s' "${sha}" | tr '[:lower:]' '[:upper:]')"

                if [[ "${sha_upper}" == "${req_upper}" || "${name}" == "${requested}" ]]; then
                    exact_sha="${sha}"
                    exact_name="${name}"
                    break
                fi

                if [[ "${name}" == *"${requested}"* ]]; then
                    partial_count=$((partial_count + 1))
                    partial_sha="${sha}"
                    partial_name="${name}"
                fi
            fi
        done <<< "${identities_raw}"

        if [[ -n "${exact_sha}" ]]; then
            RESOLVED_SIGN_IDENTITY="${exact_sha}"
            RESOLVED_SIGN_NAME="${exact_name}"
            IS_REAL_CERT="true"
            return 0
        elif [[ ${partial_count} -eq 1 ]]; then
            RESOLVED_SIGN_IDENTITY="${partial_sha}"
            RESOLVED_SIGN_NAME="${partial_name}"
            IS_REAL_CERT="true"
            return 0
        elif [[ ${partial_count} -gt 1 ]]; then
            echo "Error: signing identity '${requested}' matched ${partial_count} valid identities; specify the full name or 40-char SHA-1." >&2
            echo "${identities_raw}" >&2
            exit 1
        else
            echo "Error: requested signing identity '${requested}' not found among valid codesigning identities." >&2
            echo "${identities_raw}" >&2
            exit 1
        fi
    fi

    # Default: auto-select valid Developer ID Application certificate
    local dev_count=0 first_sha="" first_name="" line sha name
    while IFS= read -r line; do
        if [[ "${line}" =~ ${id_re} ]]; then
            sha="${BASH_REMATCH[1]}"
            name="${BASH_REMATCH[2]}"
            if [[ "${name}" == "Developer ID Application:"* ]]; then
                dev_count=$((dev_count + 1))
                if [[ ${dev_count} -eq 1 ]]; then
                    first_sha="${sha}"
                    first_name="${name}"
                fi
            fi
        fi
    done <<< "${identities_raw}"

    if [[ ${dev_count} -ge 1 ]]; then
        if [[ ${dev_count} -gt 1 ]]; then
            echo "Note: found ${dev_count} valid 'Developer ID Application' identities; selecting '${first_name}' (${first_sha}). Override with --sign-identity or FOS_SIGN_IDENTITY." >&2
        fi
        RESOLVED_SIGN_IDENTITY="${first_sha}"
        RESOLVED_SIGN_NAME="${first_name}"
        IS_REAL_CERT="true"
        return 0
    fi

    echo "WARNING: No valid 'Developer ID Application' identity found in keychain; falling back to ad-hoc mode ('-')." >&2
    RESOLVED_SIGN_IDENTITY="-"
    RESOLVED_SIGN_NAME="ad-hoc (-)"
    IS_REAL_CERT="false"
}

REQUESTED_IDENTITY="${SIGN_IDENTITY_ARG:-${FOS_SIGN_IDENTITY:-}}"
resolve_signing_identity "${REQUESTED_IDENTITY}" "${EXPLICIT_ADHOC}"

if [[ "${NOTARIZE_ENABLED}" == "true" && "${IS_REAL_CERT}" != "true" ]]; then
    echo "Error: notarization requires a real Developer ID Application signing identity (not ad-hoc)" >&2
    exit 1
fi

# 1. Ensure FOS.app exists and is up-to-date when missing or --rebuild is passed
if [[ "${REBUILD}" == "true" ]] || [[ ! -d "${APP_BUNDLE}" ]] || [[ ! -x "${APP_BUNDLE}/Contents/MacOS/FOS" ]] || [[ ! -f "${APP_BUNDLE}/Contents/Info.plist" ]]; then
    echo "==> Building ${APP_BUNDLE} (${CONFIGURATION}, ${RESOLVED_SIGN_NAME}) via scripts/build_app.sh..."
    BUILD_APP_ARGS=(--configuration "${CONFIGURATION}" --output "${APP_BUNDLE}")
    if [[ "${IS_REAL_CERT}" == "true" ]]; then
        BUILD_APP_ARGS+=(--sign-identity "${RESOLVED_SIGN_IDENTITY}")
    else
        BUILD_APP_ARGS+=(--adhoc)
    fi
    "${SCRIPT_DIR}/build_app.sh" "${BUILD_APP_ARGS[@]}"
fi

if [[ ! -d "${APP_BUNDLE}" || ! -x "${APP_BUNDLE}/Contents/MacOS/FOS" || ! -f "${APP_BUNDLE}/Contents/Info.plist" ]]; then
    echo "Error: valid FOS.app bundle not found at ${APP_BUNDLE}" >&2
    exit 1
fi

# 2. Read version dynamically from Info.plist (fallback 1.0.0)
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "${APP_BUNDLE}/Contents/Info.plist" 2>/dev/null || true)"
VERSION="${VERSION//$'\r'/}"
VERSION="${VERSION//$'\n'/}"
if [[ -z "${VERSION}" ]]; then
    VERSION="1.0.0"
fi

if [[ -z "${OUTPUT_DMG}" ]]; then
    OUTPUT_DMG="${PROJECT_ROOT}/build/FOS-${VERSION}-arm64.dmg"
fi

# Pre-flight check on source app bundle
SOURCE_ARCHS="$(lipo -archs "${APP_BUNDLE}/Contents/MacOS/FOS")"
if [[ "${SOURCE_ARCHS}" != "arm64" ]]; then
    echo "Error: expected arm64-only FOS.app binary, got '${SOURCE_ARCHS}'" >&2
    exit 1
fi
codesign --verify --deep --strict "${APP_BUNDLE}"
SOURCE_APP_SIGN_INFO="$(codesign -dvvv "${APP_BUNDLE}" 2>&1)"
SOURCE_APP_FLAGS="$(printf '%s\n' "${SOURCE_APP_SIGN_INFO}" | sed -n 's/.*\(flags=[^ ]*\).*/\1/p' | head -n 1)"
if [[ "${IS_REAL_CERT}" == "true" && "${SOURCE_APP_FLAGS}" == *"adhoc"* ]]; then
    echo "Error: ${APP_BUNDLE} is ad-hoc signed (${SOURCE_APP_FLAGS}), but DMG signing is configured for '${RESOLVED_SIGN_NAME}'. Re-run with --rebuild (or --adhoc for unsigned local builds)." >&2
    exit 1
fi

# Ensure HiDPI DMG background assets exist in Resources/DMG/
DMG_RESOURCES_DIR="${PROJECT_ROOT}/Resources/DMG"
DMG_BG_TIFF="${DMG_RESOURCES_DIR}/background.tiff"
DMG_DS_TEMPLATE="${DMG_RESOURCES_DIR}/DS_Store.template"

if [[ "${REFRESH_BACKGROUND}" == "true" || ! -s "${DMG_BG_TIFF}" ]]; then
    if [[ -f "${SCRIPT_DIR}/generate_dmg_background.swift" ]]; then
        echo "==> Generating multi-representation HiDPI DMG background (v${VERSION})..."
        swift "${SCRIPT_DIR}/generate_dmg_background.swift" \
            --output-dir "${DMG_RESOURCES_DIR}" \
            --version "${VERSION}"
    else
        echo "Error: missing ${DMG_BG_TIFF} and ${SCRIPT_DIR}/generate_dmg_background.swift" >&2
        exit 1
    fi
fi

if [[ ! -s "${DMG_BG_TIFF}" ]]; then
    echo "Error: HiDPI DMG background missing at ${DMG_BG_TIFF}" >&2
    exit 1
fi

# Locate volume icon source
VOLUME_ICON_SRC=""
if [[ -f "${PROJECT_ROOT}/Resources/AppIcon/AppIcon.icns" ]]; then
    VOLUME_ICON_SRC="${PROJECT_ROOT}/Resources/AppIcon/AppIcon.icns"
elif [[ -f "${APP_BUNDLE}/Contents/Resources/AppIcon.icns" ]]; then
    VOLUME_ICON_SRC="${APP_BUNDLE}/Contents/Resources/AppIcon.icns"
fi

SETFILE_BIN=""
if command -v SetFile >/dev/null 2>&1; then
    SETFILE_BIN="$(command -v SetFile)"
elif xcrun --find SetFile >/dev/null 2>&1; then
    SETFILE_BIN="$(xcrun --find SetFile)"
fi

GETFILEINFO_BIN=""
if command -v GetFileInfo >/dev/null 2>&1; then
    GETFILEINFO_BIN="$(command -v GetFileInfo)"
elif xcrun --find GetFileInfo >/dev/null 2>&1; then
    GETFILEINFO_BIN="$(xcrun --find GetFileInfo)"
fi

is_gui_session_unlocked() {
    local console_info
    console_info="$(ioreg -n Root -d1 2>/dev/null || true)"
    if [[ "${console_info}" == *'"IOConsoleLocked" = Yes'* ]] || [[ "${console_info}" == *'"CGSSessionScreenIsLocked"=Yes'* ]]; then
        return 1
    fi
    if [[ "${console_info}" != *'"kCGSSessionOnConsoleKey"=Yes'* ]]; then
        return 1
    fi
    if ! pgrep -x Finder >/dev/null 2>&1; then
        return 1
    fi
    return 0
}

detach_disk() {
    local target="$1"
    [[ -n "${target}" ]] || return 0
    local attempt
    for attempt in 1 2 3 4 5; do
        if hdiutil detach "${target}" -quiet 2>/dev/null; then
            return 0
        fi
        sleep 1
    done
    hdiutil detach "${target}" -force -quiet 2>/dev/null || true
}

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/fos-dmg.XXXXXX")"
STAGING_DIR="${WORK_DIR}/staging"
RW_DMG="${WORK_DIR}/FOS-rw.dmg"
FALLBACK_RW_MOUNT="${WORK_DIR}/mnt-rw"
VERIFY_MOUNT="${WORK_DIR}/mnt-verify"
RW_MOUNT=""
RW_DEV=""
VERIFY_DEV=""

cleanup() {
    if [[ -n "${VERIFY_DEV}" ]]; then
        detach_disk "${VERIFY_DEV}"
        VERIFY_DEV=""
    elif [[ -d "${VERIFY_MOUNT}" ]] && mount | grep -Fq " on ${VERIFY_MOUNT} ("; then
        detach_disk "${VERIFY_MOUNT}"
    fi

    if [[ -n "${RW_DEV}" ]]; then
        detach_disk "${RW_DEV}"
        RW_DEV=""
    elif [[ -n "${RW_MOUNT}" && -d "${RW_MOUNT}" ]] && mount | grep -Fq " on ${RW_MOUNT} ("; then
        detach_disk "${RW_MOUNT}"
    fi

    rm -rf "${WORK_DIR}"
}
trap cleanup EXIT

# 3. Stage DMG contents
echo "==> Staging DMG contents for FOS ${VERSION} (arm64)..."
mkdir -p "${STAGING_DIR}/.background" "${FALLBACK_RW_MOUNT}" "${VERIFY_MOUNT}"

# Preserve symlinks, permissions, extended attributes, and code signatures
ditto "${APP_BUNDLE}" "${STAGING_DIR}/FOS.app"
ln -s /Applications "${STAGING_DIR}/Applications"
cp -f "${DMG_BG_TIFF}" "${STAGING_DIR}/.background/background.tiff"

VOLUME_ICON_STATUS="missing"
if [[ -n "${VOLUME_ICON_SRC}" ]]; then
    cp -f "${VOLUME_ICON_SRC}" "${STAGING_DIR}/.VolumeIcon.icns"
    VOLUME_ICON_STATUS="copied"
fi

# Calculate RW HFS+ image size with comfortable headroom for HFS+ metadata & HiDPI TIFF
STAGING_KB="$(du -sk "${STAGING_DIR}" | awk '{print $1}')"
RW_SIZE_MB=$(( (STAGING_KB / 1024) + 36 ))

echo "==> Creating temporary read-write HFS+ disk image (${RW_SIZE_MB} MB)..."
hdiutil create \
    -srcfolder "${STAGING_DIR}" \
    -volname "${VOLNAME}" \
    -fs HFS+ \
    -fsargs "-c c=64,a=16,e=16" \
    -format UDRW \
    -size "${RW_SIZE_MB}m" \
    -ov \
    "${RW_DMG}" >/dev/null

# Determine whether live Finder window layout can safely run
APPLY_FINDER_LAYOUT=false
FINDER_LAYOUT_STATUS="skipped"
if [[ "${SKIP_FINDER_LAYOUT}" == "true" ]]; then
    FINDER_LAYOUT_STATUS="skipped (--no-finder-layout)"
elif is_gui_session_unlocked; then
    APPLY_FINDER_LAYOUT=true
else
    FINDER_LAYOUT_STATUS="skipped (screen locked or headless session)"
fi

echo "==> Mounting temporary disk image to configure volume attributes..."
# Mount under canonical /Volumes/<VOLNAME> when live Finder layout runs and /Volumes/<VOLNAME> is free,
# so the Finder AliasRecord inside .DS_Store records canonical volume-relative & /Volumes/<VOLNAME> paths.
if [[ "${APPLY_FINDER_LAYOUT}" == "true" && ! -e "/Volumes/${VOLNAME}" ]]; then
    ATTACH_OUT="$(hdiutil attach -readwrite -noverify -noautoopen "${RW_DMG}")"
else
    ATTACH_ARGS=(-readwrite -noverify -noautoopen -mountpoint "${FALLBACK_RW_MOUNT}")
    if [[ "${APPLY_FINDER_LAYOUT}" != "true" ]]; then
        ATTACH_ARGS+=(-nobrowse)
    fi
    ATTACH_OUT="$(hdiutil attach "${ATTACH_ARGS[@]}" "${RW_DMG}")"
fi

RW_DEV="$(printf '%s\n' "${ATTACH_OUT}" | awk '/^\/dev\/disk/ {print $1; exit}')"
RW_MOUNT="$(printf '%s\n' "${ATTACH_OUT}" | awk -F'\t' '/\/Volumes\/|\/mnt-rw/ {gsub(/^[[:space:]]+|[[:space:]]+$/, "", $NF); print $NF; exit}')"
if [[ -z "${RW_DEV}" || -z "${RW_MOUNT}" || ! -d "${RW_MOUNT}" ]]; then
    echo "Error: failed to determine device node or mountpoint for RW DMG" >&2
    echo "${ATTACH_OUT}" >&2
    exit 1
fi

# Prevent Spotlight indexing on the temporary RW mount
mdutil -i off "${RW_MOUNT}" >/dev/null 2>&1 || true

# Set HFS+ HasCustomIcon bit on volume root and hide internal metadata directories/files
CUSTOM_ICON_BIT_SET=false
if [[ -n "${VOLUME_ICON_SRC}" ]]; then
    cp -f "${VOLUME_ICON_SRC}" "${RW_MOUNT}/.VolumeIcon.icns"
fi
if [[ -f "${RW_MOUNT}/.VolumeIcon.icns" ]]; then
    if [[ -n "${SETFILE_BIN}" ]]; then
        "${SETFILE_BIN}" -a C "${RW_MOUNT}"
        "${SETFILE_BIN}" -a V "${RW_MOUNT}/.VolumeIcon.icns"
        CUSTOM_ICON_BIT_SET=true
        VOLUME_ICON_STATUS=".VolumeIcon.icns + SetFile -a C"
    else
        chflags hidden "${RW_MOUNT}/.VolumeIcon.icns" 2>/dev/null || true
        VOLUME_ICON_STATUS=".VolumeIcon.icns (SetFile unavailable)"
    fi
fi

if [[ -d "${RW_MOUNT}/.background" ]]; then
    chflags hidden "${RW_MOUNT}/.background" 2>/dev/null || true
    if [[ -n "${SETFILE_BIN}" ]]; then
        "${SETFILE_BIN}" -a V "${RW_MOUNT}/.background" || true
    fi
fi

DMG_WIN_RIGHT=$(( DMG_WIN_LEFT + DMG_CONTENT_W ))
DMG_WIN_BOTTOM=$(( DMG_WIN_TOP + DMG_CONTENT_H + DMG_TITLEBAR_H ))

LAYOUT_APPLIED_LIVE=false
if [[ "${APPLY_FINDER_LAYOUT}" == "true" ]]; then
    echo "==> Applying Finder DMG window layout & HiDPI background (20s bounded timeout)..."
    if python3 - "${RW_MOUNT}" "${DMG_WIN_LEFT}" "${DMG_WIN_TOP}" "${DMG_WIN_RIGHT}" "${DMG_WIN_BOTTOM}" \
        "${DMG_ICON_SIZE}" "${DMG_TEXT_SIZE}" "${DMG_LEFT_ICON_X}" "${DMG_RIGHT_ICON_X}" "${DMG_ICON_Y}" <<'PY'
import os, subprocess, sys, time

mount_path = sys.argv[1]
left, top, right, bottom = [int(x) for x in sys.argv[2:6]]
icon_size, text_size = int(sys.argv[6]), int(sys.argv[7])
left_x, right_x, icon_y = int(sys.argv[8]), int(sys.argv[9]), int(sys.argv[10])
bg_path = os.path.join(mount_path, ".background", "background.tiff")

script = f'''
tell application "Finder"
    set dmgFolder to (POSIX file "{mount_path}" as alias)
    set bgFile to (POSIX file "{bg_path}" as alias)
    open dmgFolder
    delay 0.6
    set dmgWindow to container window of dmgFolder
    set current view of dmgWindow to icon view
    set toolbar visible of dmgWindow to false
    set statusbar visible of dmgWindow to false
    set the bounds of dmgWindow to {{{left}, {top}, {right}, {bottom}}}
    set viewOpts to the icon view options of dmgWindow
    set arrangement of viewOpts to not arranged
    set icon size of viewOpts to {icon_size}
    set text size of viewOpts to {text_size}
    set background picture of viewOpts to bgFile
    set position of item "FOS.app" of dmgFolder to {{{left_x}, {icon_y}}}
    set position of item "Applications" of dmgFolder to {{{right_x}, {icon_y}}}
    close dmgWindow
    delay 0.5
    open dmgFolder
    delay 0.6
    set dmgWindow to container window of dmgFolder
    set toolbar visible of dmgWindow to false
    set statusbar visible of dmgWindow to false
    set the bounds of dmgWindow to {{{left}, {top}, {right}, {bottom}}}
    update dmgFolder without registering applications
    delay 1.0
    close dmgWindow
end tell
'''
try:
    proc = subprocess.run(
        ["osascript", "-e", script],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        timeout=20,
    )
    if proc.returncode != 0:
        sys.stderr.write(f"osascript stderr: {proc.stderr}\n")
        sys.exit(proc.returncode)
    ds_store = os.path.join(mount_path, ".DS_Store")
    for _ in range(20):
        if os.path.isfile(ds_store) and os.path.getsize(ds_store) > 0:
            break
        time.sleep(0.2)
    if not (os.path.isfile(ds_store) and os.path.getsize(ds_store) > 0):
        sys.exit(2)

    # Normalize bwsp inside .DS_Store so TabBar, Pathbar, StatusBar, Toolbar, and Sidebar are all disabled
    import plistlib, struct
    raw = bytearray(open(ds_store, "rb").read())
    if raw[:4] == b"\x00\x00\x00\x01" and raw[4:8] == b"Bud1":
        alloc_off, _ = struct.unpack(">II", raw[8:16])
        alloc_pos = 4 + alloc_off
        addrs = struct.unpack(">256I", raw[alloc_pos+8:alloc_pos+8+1024])
        dir_pos = alloc_pos + 8 + 1024
        dir_count = struct.unpack(">I", raw[dir_pos:dir_pos+4])[0]
        dir_pos += 4
        dsdb_bid = None
        for _ in range(dir_count):
            nlen = raw[dir_pos]
            dname = raw[dir_pos+1:dir_pos+1+nlen].decode("ascii", "replace")
            bid = struct.unpack(">I", raw[dir_pos+1+nlen:dir_pos+5+nlen])[0]
            dir_pos += 5 + nlen
            if dname == "DSDB":
                dsdb_bid = bid
        if dsdb_bid is not None:
            def bslice(bid):
                a = addrs[bid]
                return 4 + (a & ~0x1f), 1 << (a & 0x1f)
            sb_off, _ = bslice(dsdb_bid)
            root_bid = struct.unpack(">I", raw[sb_off:sb_off+4])[0]
            node_off, node_size = bslice(root_bid)
            p_val, rec_cnt = struct.unpack(">II", raw[node_off:node_off+8])
            if p_val == 0:
                pos = node_off + 8
                out_recs = bytearray()
                for _ in range(rec_cnt):
                    rstart = pos
                    nchars = struct.unpack(">I", raw[pos:pos+4])[0]
                    pos += 4
                    rname = raw[pos:pos+nchars*2].decode("utf-16-be")
                    pos += nchars * 2
                    rcode = raw[pos:pos+4].decode("ascii")
                    rtype = raw[pos+4:pos+8].decode("ascii")
                    pos += 8
                    if rtype == "blob":
                        blen = struct.unpack(">I", raw[pos:pos+4])[0]
                        bdata = bytes(raw[pos+4:pos+4+blen])
                        pos += 4 + blen
                        if rname == "." and rcode == "bwsp":
                            bwsp = plistlib.loads(bdata)
                            bwsp["ShowToolbar"] = False
                            bwsp["ShowStatusBar"] = False
                            bwsp["ShowPathbar"] = False
                            bwsp["ShowTabView"] = False
                            bwsp["ShowSidebar"] = False
                            bwsp["ContainerShowSidebar"] = False
                            bdata = plistlib.dumps(bwsp, fmt=plistlib.FMT_BINARY)
                        out_recs += raw[rstart:rstart + 4 + nchars*2 + 8]
                        out_recs += struct.pack(">I", len(bdata)) + bdata
                    else:
                        if rtype == "bool":
                            pos += 1
                        elif rtype in ("long", "shor", "type"):
                            pos += 4
                        elif rtype in ("comp", "dutc"):
                            pos += 8
                        elif rtype == "ustr":
                            ulen = struct.unpack(">I", raw[pos:pos+4])[0]
                            pos += 4 + ulen * 2
                        out_recs += raw[rstart:pos]
                new_node = struct.pack(">II", 0, rec_cnt) + out_recs
                if len(new_node) <= node_size:
                    new_node += b"\x00" * (node_size - len(new_node))
                    raw[node_off:node_off+node_size] = new_node
                    open(ds_store, "wb").write(raw)
    sys.exit(0)
except subprocess.TimeoutExpired:
    sys.exit(124)
PY
    then
        LAYOUT_APPLIED_LIVE=true
        FINDER_LAYOUT_STATUS="applied live (${DMG_CONTENT_W}x${DMG_CONTENT_H} HiDPI icon view)"
        mkdir -p "${DMG_RESOURCES_DIR}"
        cp -f "${RW_MOUNT}/.DS_Store" "${DMG_DS_TEMPLATE}"
    else
        echo "Warning: live Finder window layout failed or timed out; checking cached DS_Store.template..." >&2
    fi
fi

# Fallback to cached Resources/DMG/DS_Store.template when headless, locked, or --no-finder-layout
if [[ "${LAYOUT_APPLIED_LIVE}" != "true" ]]; then
    if [[ -s "${DMG_DS_TEMPLATE}" ]]; then
        cp -f "${DMG_DS_TEMPLATE}" "${RW_MOUNT}/.DS_Store"
        FINDER_LAYOUT_STATUS="applied from cached template (${DMG_DS_TEMPLATE})"
    else
        FINDER_LAYOUT_STATUS="${FINDER_LAYOUT_STATUS} (no DS_Store.template available)"
    fi
fi

# Keep image clean of transient Spotlight/Trash/FSEvents metadata and hide internal dot directories
rm -rf "${RW_MOUNT}/.Trashes" "${RW_MOUNT}/.Spotlight-V100" "${RW_MOUNT}/.fseventsd" 2>/dev/null || true
mkdir -p "${RW_MOUNT}/.fseventsd" 2>/dev/null || true
touch "${RW_MOUNT}/.fseventsd/no_log" 2>/dev/null || true
for hidden_entry in "${RW_MOUNT}/.fseventsd" "${RW_MOUNT}/.Trashes" "${RW_MOUNT}/.background"; do
    if [[ -e "${hidden_entry}" ]]; then
        chflags hidden "${hidden_entry}" 2>/dev/null || true
        if [[ -n "${SETFILE_BIN}" ]]; then
            "${SETFILE_BIN}" -a V "${hidden_entry}" 2>/dev/null || true
        fi
    fi
done
if [[ -n "${VOLUME_ICON_SRC}" && ! -s "${RW_MOUNT}/.VolumeIcon.icns" ]]; then
    cp -f "${VOLUME_ICON_SRC}" "${RW_MOUNT}/.VolumeIcon.icns"
    if [[ -n "${SETFILE_BIN}" ]]; then
        "${SETFILE_BIN}" -a C "${RW_MOUNT}"
        "${SETFILE_BIN}" -a V "${RW_MOUNT}/.VolumeIcon.icns"
    fi
fi
sync

echo "==> Detaching temporary disk image (${RW_DEV})..."
detach_disk "${RW_DEV}"
RW_DEV=""
RW_MOUNT=""

# 4. Convert to compressed read-only UDZO DMG
mkdir -p "$(dirname "${OUTPUT_DMG}")"
rm -f "${OUTPUT_DMG}"

echo "==> Compressing final read-only UDZO DMG (zlib-level=9)..."
hdiutil convert "${RW_DMG}" \
    -format UDZO \
    -imagekey zlib-level=9 \
    -o "${OUTPUT_DMG}" >/dev/null

# 5. Sign the final .dmg file itself
DMG_SIGN_STATUS="unsigned (ad-hoc mode)"
DMG_AUTHORITIES=""
DMG_TEAM_ID=""
DMG_TIMESTAMP=""
if [[ "${IS_REAL_CERT}" == "true" ]]; then
    echo "==> Signing DMG with '${RESOLVED_SIGN_NAME}' (secure timestamp)..."
    codesign --force --timestamp --sign "${RESOLVED_SIGN_IDENTITY}" "${OUTPUT_DMG}"
    codesign --verify --strict --verbose=2 "${OUTPUT_DMG}"

    DMG_CODESIGN_INFO="$(codesign -dvvv "${OUTPUT_DMG}" 2>&1)"
    DMG_AUTHORITIES="$(printf '%s\n' "${DMG_CODESIGN_INFO}" | grep '^Authority=' || true)"
    DMG_TEAM_ID="$(printf '%s\n' "${DMG_CODESIGN_INFO}" | awk -F= '/^TeamIdentifier=/{print $2; exit}')"
    DMG_TIMESTAMP="$(printf '%s\n' "${DMG_CODESIGN_INFO}" | awk -F= '/^Timestamp=/{print $2; exit}')"

    if [[ -z "${DMG_TEAM_ID}" || "${DMG_TEAM_ID}" == "not set" || -z "${DMG_AUTHORITIES}" ]]; then
        echo "Error: DMG signature verification missing Authority or TeamIdentifier" >&2
        exit 1
    fi
    DMG_SIGN_STATUS="signed (${RESOLVED_SIGN_NAME})"
else
    echo "Warning: skipping DMG codesigning (ad-hoc mode)." >&2
fi

# 6. Optional notarization & stapling
NOTARIZATION_STATUS="skipped (pass --notarize or --notarize-profile)"
if [[ "${NOTARIZE_ENABLED}" == "true" ]]; then
    if ! xcrun --find notarytool >/dev/null 2>&1; then
        echo "Error: xcrun notarytool is unavailable on this machine" >&2
        exit 1
    fi
    echo "==> Submitting DMG for Apple Notarization (keychain profile: ${NOTARIZE_PROFILE})..."
    xcrun notarytool submit "${OUTPUT_DMG}" --keychain-profile "${NOTARIZE_PROFILE}" --wait
    echo "==> Stapling notarization ticket to DMG..."
    xcrun stapler staple "${OUTPUT_DMG}"
    xcrun stapler validate "${OUTPUT_DMG}"
    if [[ -d "${APP_BUNDLE}" ]]; then
        echo "==> Stapling notarization ticket to ${APP_BUNDLE}..."
        xcrun stapler staple "${APP_BUNDLE}" || true
        xcrun stapler validate "${APP_BUNDLE}" || true
    fi
    NOTARIZATION_STATUS="notarized & stapled (profile: ${NOTARIZE_PROFILE})"
fi

# 7. Thorough verification of produced DMG
echo "==> Verifying DMG integrity (hdiutil verify & codesign)..."
hdiutil verify "${OUTPUT_DMG}" >/dev/null
if [[ "${IS_REAL_CERT}" == "true" ]]; then
    codesign --verify --strict --verbose=2 "${OUTPUT_DMG}"
fi

echo "==> Mounting final DMG read-only for content verification..."
VERIFY_ATTACH_OUT="$(hdiutil attach -readonly -noverify -noautoopen -nobrowse -mountpoint "${VERIFY_MOUNT}" "${OUTPUT_DMG}")"
VERIFY_DEV="$(printf '%s\n' "${VERIFY_ATTACH_OUT}" | awk '/^\/dev\/disk/ {print $1; exit}')"
if [[ -z "${VERIFY_DEV}" ]]; then
    echo "Error: failed to mount final DMG for verification" >&2
    exit 1
fi

# Verify FOS.app codesign inside DMG
echo "    Checking codesign --verify --deep --strict..."
codesign --verify --deep --strict --verbose=2 "${VERIFY_MOUNT}/FOS.app"
MOUNTED_APP_SIGN_INFO="$(codesign -dvvv "${VERIFY_MOUNT}/FOS.app" 2>&1)"
MOUNTED_APP_AUTHORITY="$(printf '%s\n' "${MOUNTED_APP_SIGN_INFO}" | awk -F= '/^Authority=/{print $2; exit}')"
MOUNTED_APP_TEAM_ID="$(printf '%s\n' "${MOUNTED_APP_SIGN_INFO}" | awk -F= '/^TeamIdentifier=/{print $2; exit}')"
MOUNTED_APP_FLAGS="$(printf '%s\n' "${MOUNTED_APP_SIGN_INFO}" | sed -n 's/.*\(flags=[^ ]*\).*/\1/p' | head -n 1)"
if [[ "${IS_REAL_CERT}" == "true" ]]; then
    if [[ "${MOUNTED_APP_FLAGS}" != *"runtime"* || "${MOUNTED_APP_FLAGS}" == *"adhoc"* ]]; then
        echo "Error: mounted FOS.app expected Hardened Runtime signature, got '${MOUNTED_APP_FLAGS}'" >&2
        exit 1
    fi
    if [[ -z "${MOUNTED_APP_TEAM_ID}" || "${MOUNTED_APP_TEAM_ID}" == "not set" ]]; then
        echo "Error: mounted FOS.app missing valid TeamIdentifier" >&2
        exit 1
    fi
fi

# Verify arm64-only binary
echo "    Checking lipo -archs..."
MOUNTED_ARCHS="$(lipo -archs "${VERIFY_MOUNT}/FOS.app/Contents/MacOS/FOS")"
if [[ "${MOUNTED_ARCHS}" != "arm64" ]]; then
    echo "Error: expected arm64 binary inside DMG, got '${MOUNTED_ARCHS}'" >&2
    exit 1
fi

# Verify Applications symlink points to /Applications
echo "    Checking Applications symlink..."
if [[ ! -L "${VERIFY_MOUNT}/Applications" ]]; then
    echo "Error: Applications entry inside DMG is not a symlink" >&2
    exit 1
fi
APPS_LINK_TARGET="$(readlink "${VERIFY_MOUNT}/Applications")"
if [[ "${APPS_LINK_TARGET}" != "/Applications" ]]; then
    echo "Error: Applications symlink points to '${APPS_LINK_TARGET}' (expected '/Applications')" >&2
    exit 1
fi

# Verify HiDPI background.tiff and .DS_Store inside mounted DMG
echo "    Checking .background/background.tiff & .DS_Store..."
if [[ ! -s "${VERIFY_MOUNT}/.background/background.tiff" ]]; then
    echo "Error: .background/background.tiff missing or empty inside mounted DMG" >&2
    exit 1
fi
if [[ ! -s "${VERIFY_MOUNT}/.DS_Store" ]]; then
    echo "Warning: .DS_Store missing inside mounted DMG" >&2
fi

# Verify only FOS.app and Applications are non-hidden top-level entries
VISIBLE_ENTRIES="$(python3 - "${VERIFY_MOUNT}" <<'PY'
import os, stat, sys
root = sys.argv[1]
visible = []
for name in sorted(os.listdir(root)):
    if name.startswith("."):
        continue
    st = os.lstat(os.path.join(root, name))
    if getattr(st, "st_flags", 0) & getattr(stat, "UF_HIDDEN", 0x8000):
        continue
    visible.append(name)
print(",".join(visible))
PY
)"
if [[ "${VISIBLE_ENTRIES}" != "Applications,FOS.app" ]]; then
    echo "Error: expected visible DMG root entries 'Applications,FOS.app', got '${VISIBLE_ENTRIES}'" >&2
    exit 1
fi

# Verify AppIcon.icns inside FOS.app and volume icon
echo "    Checking AppIcon.icns..."
MOUNTED_APP_ICON="${VERIFY_MOUNT}/FOS.app/Contents/Resources/AppIcon.icns"
if [[ ! -s "${MOUNTED_APP_ICON}" ]]; then
    echo "Error: AppIcon.icns missing or empty inside mounted FOS.app" >&2
    exit 1
fi
if [[ -n "${VOLUME_ICON_SRC}" ]]; then
    if ! cmp -s "${VOLUME_ICON_SRC}" "${MOUNTED_APP_ICON}"; then
        echo "Error: AppIcon.icns inside mounted FOS.app does not match ${VOLUME_ICON_SRC}" >&2
        exit 1
    fi
    if [[ ! -s "${VERIFY_MOUNT}/.VolumeIcon.icns" ]] || ! cmp -s "${VOLUME_ICON_SRC}" "${VERIFY_MOUNT}/.VolumeIcon.icns"; then
        echo "Error: .VolumeIcon.icns missing or corrupted inside mounted DMG" >&2
        exit 1
    fi
fi

# Verify HFS+ custom icon attribute if SetFile & GetFileInfo are available
CUSTOM_ICON_VERIFIED="n/a"
if [[ "${CUSTOM_ICON_BIT_SET}" == "true" && -n "${GETFILEINFO_BIN}" ]]; then
    CUSTOM_ICON_FLAG="$("${GETFILEINFO_BIN}" -aC "${VERIFY_MOUNT}")"
    if [[ "${CUSTOM_ICON_FLAG}" != "1" ]]; then
        echo "Error: expected HFS+ HasCustomIcon bit (C=1) on mounted DMG volume, got '${CUSTOM_ICON_FLAG}'" >&2
        exit 1
    fi
    CUSTOM_ICON_VERIFIED="verified (C=1)"
fi

if [[ "${NOTARIZE_ENABLED}" == "true" ]]; then
    echo "    Checking Gatekeeper spctl assessment..."
    spctl -a -vv -t open --context context:primary-signature "${OUTPUT_DMG}"
    spctl -a -vv -t exec "${VERIFY_MOUNT}/FOS.app"
fi

echo "==> Detaching verification mount (${VERIFY_DEV})..."
detach_disk "${VERIFY_DEV}"
VERIFY_DEV=""

# 8. Compute size, SHA-1, and SHA-256
DMG_ABS_PATH="$(cd "$(dirname "${OUTPUT_DMG}")" && pwd)/$(basename "${OUTPUT_DMG}")"
DMG_FILENAME="$(basename "${DMG_ABS_PATH}")"
DMG_BYTES="$(stat -f '%z' "${DMG_ABS_PATH}")"
DMG_HUMAN_SIZE="$(du -h "${DMG_ABS_PATH}" | awk '{print $1}')"
DMG_SHA1="$(shasum -a 1 "${DMG_ABS_PATH}" | awk '{print $1}')"
DMG_SHA256="$(shasum -a 256 "${DMG_ABS_PATH}" | awk '{print $1}')"

echo ""
echo "==> DMG build & verification succeeded!"
echo "    Output:        ${DMG_ABS_PATH}"
echo "    Filename:      ${DMG_FILENAME}"
echo "    Version:       ${VERSION}"
echo "    Volume Name:   ${VOLNAME}"
echo "    Archs (lipo):  ${MOUNTED_ARCHS}"
echo "    DMG Signing:   ${DMG_SIGN_STATUS}"
if [[ -n "${DMG_AUTHORITIES}" ]]; then
    while IFS= read -r auth_line; do
        echo "      ${auth_line}"
    done <<< "${DMG_AUTHORITIES}"
    echo "      TeamIdentifier=${DMG_TEAM_ID}"
    if [[ -n "${DMG_TIMESTAMP}" ]]; then
        echo "      Timestamp=${DMG_TIMESTAMP}"
    fi
fi
echo "    App Signing:   Authority=${MOUNTED_APP_AUTHORITY:-ad-hoc} | TeamIdentifier=${MOUNTED_APP_TEAM_ID:-not set} | ${MOUNTED_APP_FLAGS:-flags=unknown}"
echo "    Notarization:  ${NOTARIZATION_STATUS}"
echo "    Volume Icon:   ${VOLUME_ICON_STATUS} (${CUSTOM_ICON_VERIFIED})"
echo "    Finder Layout: ${FINDER_LAYOUT_STATUS}"
echo "    Visible Root:  ${VISIBLE_ENTRIES}"
echo "    Size:          ${DMG_BYTES} bytes (${DMG_HUMAN_SIZE})"
echo "    SHA-1:         ${DMG_SHA1}"
echo "    SHA-256:       ${DMG_SHA256}"
