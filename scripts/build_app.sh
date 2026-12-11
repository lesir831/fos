#!/usr/bin/env bash
set -euo pipefail

# Build and assemble standalone arm64-only macOS app bundle for FOS (Fast Open Save).
# Usage:
#   ./scripts/build_app.sh [--configuration release|debug] [--output /path/to/FOS.app] \
#                          [--sign-identity <id> | --adhoc]
#
# Signing identity precedence:
#   1. --adhoc (explicit ad-hoc signing '-')
#   2. --sign-identity <id> (exact SHA-1, exact name, or unambiguous substring; '-' for ad-hoc)
#   3. FOS_SIGN_IDENTITY environment variable
#   4. Auto-select first valid "Developer ID Application" identity in keychain
#   5. Fallback to ad-hoc ('-') with a warning if no Developer ID Application exists

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

CONFIGURATION="release"
APP_BUNDLE="${PROJECT_ROOT}/build/FOS.app"
SIGN_IDENTITY_ARG=""
EXPLICIT_ADHOC=false

while [[ $# -gt 0 ]]; do
    case "$1" in
        -c|--configuration)
            if [[ $# -lt 2 ]]; then
                echo "Error: $1 requires a value" >&2
                exit 1
            fi
            CONFIGURATION="$2"
            shift 2
            ;;
        debug|release)
            CONFIGURATION="$1"
            shift
            ;;
        -o|--output)
            if [[ $# -lt 2 ]]; then
                echo "Error: $1 requires a value" >&2
                exit 1
            fi
            APP_BUNDLE="$2"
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
        -h|--help)
            cat <<EOF
Usage: $0 [options]

Options:
  -c, --configuration MODE   Build configuration: release or debug (default: release)
  -o, --output PATH          Output .app bundle path (default: build/FOS.app)
  -s, --sign-identity ID     Codesigning identity name or 40-char SHA-1 (overrides FOS_SIGN_IDENTITY; '-' for ad-hoc)
  --adhoc                    Force local ad-hoc signing ('-') without Hardened Runtime
  -h, --help                 Show this help message

Environment:
  FOS_SIGN_IDENTITY          Default signing identity if --sign-identity / --adhoc are not passed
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

if [[ "$CONFIGURATION" != "debug" && "$CONFIGURATION" != "release" ]]; then
    echo "Error: configuration must be 'debug' or 'release' (got '${CONFIGURATION}')" >&2
    exit 1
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

    echo "WARNING: No valid 'Developer ID Application' identity found in keychain; falling back to ad-hoc signing ('-')." >&2
    RESOLVED_SIGN_IDENTITY="-"
    RESOLVED_SIGN_NAME="ad-hoc (-)"
    IS_REAL_CERT="false"
}

REQUESTED_IDENTITY="${SIGN_IDENTITY_ARG:-${FOS_SIGN_IDENTITY:-}}"
resolve_signing_identity "${REQUESTED_IDENTITY}" "${EXPLICIT_ADHOC}"

INFO_PLIST="${PROJECT_ROOT}/Resources/Info.plist"
ENTITLEMENTS="${PROJECT_ROOT}/Resources/FOS.entitlements"
APP_ICON_ICNS="${PROJECT_ROOT}/Resources/AppIcon/AppIcon.icns"
APP_ICON_ICONSET="${PROJECT_ROOT}/Resources/AppIcon/AppIcon.iconset"
ASSETS_XCASSETS="${PROJECT_ROOT}/Resources/Assets.xcassets"
MENUBAR_ICON_DIR="${PROJECT_ROOT}/Resources/MenuBarIcon"

echo "==> Building FOS (${CONFIGURATION}, arm64-only)..."
cd "${PROJECT_ROOT}"
swift build -c "${CONFIGURATION}" --arch arm64

BIN_DIR="$(swift build -c "${CONFIGURATION}" --arch arm64 --show-bin-path)"
EXECUTABLE_PATH="${BIN_DIR}/FOS"

if [[ ! -x "${EXECUTABLE_PATH}" ]]; then
    echo "Error: built executable not found at ${EXECUTABLE_PATH}" >&2
    exit 1
fi

# Strictly verify arm64-only before bundling
ARCHS="$(lipo -archs "${EXECUTABLE_PATH}")"
if [[ "${ARCHS}" != "arm64" ]]; then
    echo "Error: expected strictly arm64 binary, got '${ARCHS}'" >&2
    exit 1
fi

echo "==> Assembling ${APP_BUNDLE}..."
rm -rf "${APP_BUNDLE}"
mkdir -p "${APP_BUNDLE}/Contents/MacOS"
mkdir -p "${APP_BUNDLE}/Contents/Resources"

# Executable
cp "${EXECUTABLE_PATH}" "${APP_BUNDLE}/Contents/MacOS/FOS"
chmod +x "${APP_BUNDLE}/Contents/MacOS/FOS"

# Info.plist, entitlements check, and PkgInfo
cp "${INFO_PLIST}" "${APP_BUNDLE}/Contents/Info.plist"
plutil -lint "${APP_BUNDLE}/Contents/Info.plist" >/dev/null
plutil -lint "${ENTITLEMENTS}" >/dev/null
printf 'APPL????' > "${APP_BUNDLE}/Contents/PkgInfo"

# Asset Catalog (Assets.car) if Assets.xcassets exists and actool is available.
# Run BEFORE copying AppIcon.icns so actool's minimal legacy .icns stub does not overwrite
# the full 10-resolution (up to 1024x1024) AppIcon.icns.
ASSETS_STATUS="skipped"
if [[ -d "${ASSETS_XCASSETS}" ]] && xcrun --find actool >/dev/null 2>&1; then
    ACTOOL_TMP_PLIST="$(mktemp -t fos_actool_info.XXXXXX.plist)"
    if xcrun actool "${ASSETS_XCASSETS}" \
        --compile "${APP_BUNDLE}/Contents/Resources" \
        --platform macosx \
        --minimum-deployment-target 14.0 \
        --app-icon AppIcon \
        --output-partial-info-plist "${ACTOOL_TMP_PLIST}" >/dev/null 2>&1; then
        ASSETS_STATUS="Assets.car"
    else
        echo "Warning: actool compilation failed; continuing with AppIcon.icns" >&2
        ASSETS_STATUS="failed (fallback to icns)"
    fi
    rm -f "${ACTOOL_TMP_PLIST}"
fi

# App Icon (.icns) — install full multi-resolution AppIcon.icns after actool
ICON_STATUS="missing"
if [[ -f "${APP_ICON_ICNS}" ]]; then
    cp -f "${APP_ICON_ICNS}" "${APP_BUNDLE}/Contents/Resources/AppIcon.icns"
    ICON_STATUS="AppIcon.icns"
elif [[ -d "${APP_ICON_ICONSET}" ]]; then
    iconutil -c icns "${APP_ICON_ICONSET}" -o "${APP_BUNDLE}/Contents/Resources/AppIcon.icns"
    ICON_STATUS="AppIcon.icns (compiled from iconset)"
fi

# Menu bar icon resources
MENUBAR_STATUS="none"
if [[ -d "${MENUBAR_ICON_DIR}" ]]; then
    COPIED_COUNT=0
    for asset in "${MENUBAR_ICON_DIR}"/*.png "${MENUBAR_ICON_DIR}"/*.pdf; do
        if [[ -f "${asset}" ]]; then
            cp "${asset}" "${APP_BUNDLE}/Contents/Resources/"
            COPIED_COUNT=$((COPIED_COUNT + 1))
        fi
    done
    if [[ ${COPIED_COUNT} -gt 0 ]]; then
        MENUBAR_STATUS="${COPIED_COUNT} file(s)"
    fi
fi

# Codesign with entitlements
if [[ "${IS_REAL_CERT}" == "true" ]]; then
    echo "==> Signing ${APP_BUNDLE} with '${RESOLVED_SIGN_NAME}' (Hardened Runtime + secure timestamp)..."
    codesign \
        --force \
        --deep \
        --options runtime \
        --timestamp \
        --entitlements "${ENTITLEMENTS}" \
        --sign "${RESOLVED_SIGN_IDENTITY}" \
        "${APP_BUNDLE}"
else
    echo "==> Signing ${APP_BUNDLE} (ad-hoc '-')..."
    codesign \
        --force \
        --deep \
        --entitlements "${ENTITLEMENTS}" \
        --sign - \
        "${APP_BUNDLE}"
fi

echo "==> Verifying code signature..."
codesign --verify --deep --strict --verbose=2 "${APP_BUNDLE}"

CODESIGN_INFO="$(codesign -dvvv "${APP_BUNDLE}" 2>&1)"
CODESIGN_AUTHORITIES="$(printf '%s\n' "${CODESIGN_INFO}" | grep '^Authority=' || true)"
CODESIGN_TEAM_ID="$(printf '%s\n' "${CODESIGN_INFO}" | awk -F= '/^TeamIdentifier=/{print $2; exit}')"
CODESIGN_FLAGS="$(printf '%s\n' "${CODESIGN_INFO}" | sed -n 's/.*\(flags=[^ ]*\).*/\1/p' | head -n 1)"
CODESIGN_TIMESTAMP="$(printf '%s\n' "${CODESIGN_INFO}" | awk -F= '/^Timestamp=/{print $2; exit}')"

if [[ "${IS_REAL_CERT}" == "true" ]]; then
    if [[ "${CODESIGN_FLAGS}" != *"runtime"* || "${CODESIGN_FLAGS}" == *"adhoc"* ]]; then
        echo "Error: expected Hardened Runtime signature without adhoc flag, got '${CODESIGN_FLAGS}'" >&2
        exit 1
    fi
    if [[ -z "${CODESIGN_TEAM_ID}" || "${CODESIGN_TEAM_ID}" == "not set" ]]; then
        echo "Error: expected valid TeamIdentifier for certificate signing, got '${CODESIGN_TEAM_ID:-empty}'" >&2
        exit 1
    fi
    if [[ -z "${CODESIGN_AUTHORITIES}" ]]; then
        echo "Error: expected Authority chain for certificate signing, got none" >&2
        exit 1
    fi
fi

# Final binary verification
BUNDLED_BIN="${APP_BUNDLE}/Contents/MacOS/FOS"
FINAL_ARCHS="$(lipo -archs "${BUNDLED_BIN}")"
FILE_DESC="$(file "${BUNDLED_BIN}")"
if [[ "${FINAL_ARCHS}" != "arm64" ]]; then
    echo "Error: bundled binary architecture verification failed: ${FINAL_ARCHS}" >&2
    exit 1
fi

echo "==> Build succeeded!"
echo "    Bundle:       ${APP_BUNDLE}"
echo "    Binary:       ${FILE_DESC}"
echo "    Archs (lipo): ${FINAL_ARCHS}"
echo "    App Icon:     ${ICON_STATUS}"
echo "    Assets.car:   ${ASSETS_STATUS}"
echo "    MenuBar Icon: ${MENUBAR_STATUS}"
echo "    Identity:     ${RESOLVED_SIGN_NAME} (${RESOLVED_SIGN_IDENTITY})"
if [[ -n "${CODESIGN_AUTHORITIES}" ]]; then
    while IFS= read -r auth_line; do
        echo "    ${auth_line}"
    done <<< "${CODESIGN_AUTHORITIES}"
else
    echo "    Authority=(none — ad-hoc)"
fi
echo "    TeamIdentifier=${CODESIGN_TEAM_ID:-not set}"
echo "    ${CODESIGN_FLAGS:-flags=unknown}"
if [[ -n "${CODESIGN_TIMESTAMP}" ]]; then
    echo "    Timestamp=${CODESIGN_TIMESTAMP}"
fi
