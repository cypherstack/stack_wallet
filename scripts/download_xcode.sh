#!/usr/bin/env bash
# ==============================================================================
# scripts/download_xcode.sh
#
# Download and install Xcode from archive.org without an Apple ID, App Store
# login or the `xcodes` CLI. Opt-in only: `make bootstrap-xcode-download`.
#
# Integrity: the .xip is checked against the SHA-1 that archive.org lists for
# the item, and `pkgutil --check-signature` must accept it. Only Apple's
# /usr/bin/xip extracts it. Authenticity: before anything is installed, and
# before an Xcode that is already there is run or selected, `codesign` must
# confirm that the app is Apple's Xcode, unmodified, and its version.plist must
# show the pinned build.
#
# Notes:
#   - Redistribution of Xcode by third parties may violate Apple's license
#     terms and the item can be taken down at any time. Prefer the Mac App
#     Store or developer.apple.com when you can. Not for CI.
#   - dnix source builds of the Apple libraries need the Xcode version pinned
#     in flake.nix. That is the default here.
#
# Usage:
#   ./scripts/download_xcode.sh [-v <version>] [-d <app_path>] [-c <cache_dir>] [-y] [-n]
#
# Options:
#   -v <version>   Xcode version (default: xcodeVersion in flake.nix;
#                  supported: 27.1, 27.0, 16.2, 16.0)
#   -d <app_path>  Target .app path (default: /Applications/Xcode_<version>.app)
#   -c <cache_dir> Cache directory for the .xip (default: ~/.cache/xcode)
#   -n             Dry run: print what would happen, download nothing
#   -y             Non-interactive: skip the confirmation prompt, select this
#                  Xcode system-wide, accept its license and run first-launch setup
#   -h             Show this help
#
# Works with the macOS system bash 3.2.
# ==============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
XCODE_VERSION="$(sed -n 's/^ *xcodeVersion = "\([^"]*\)";.*/\1/p' "$SCRIPT_DIR/../flake.nix" 2>/dev/null || true)"
TARGET_DIR=""
CACHE_DIR="${XCODE_CACHE_DIR:-$HOME/.cache/xcode}"
DRY_RUN=0
ASSUME_YES=0

# Verified releases (archive.org metadata).
# Output: BUILD|SHA1|IA_ITEM|FILE_NAME
release_info() {
    case "$1" in
        27.1) echo "27A9275|d8b1d16397e6f2faab34bd48b19692a3f7797b9d|xcode-27.1|Xcode_27.1.xip" ;;
        27.0) echo "27A266a|04a7d831229ac95577f09398d87501a1c6fb92ad|xcode-27.0|Xcode_27.xip" ;;
        16.2) echo "16C5032a|aa1a3f12d4217ab04ea4064f40e92399192e15f9|xcode-16.2|Xcode_16.2.xip" ;;
        16.0) echo "16A242d|71b15ff10826474491ebca3d36a6ca5964b9e1c5|xcode-16.0|Xcode_16.xip" ;;
        *) return 1 ;;
    esac
}
SUPPORTED_VERSIONS="27.1 27.0 16.2 16.0"

usage() {
    sed -n '2,/^# =====*$/p' "$0" | sed -e '1d' -e '$d' -e 's/^# \{0,1\}//'
    exit "${1:-0}"
}

while getopts "v:d:c:nyh" opt; do
    case "${opt}" in
        v) XCODE_VERSION="$OPTARG" ;;
        d) TARGET_DIR="$OPTARG" ;;
        c) CACHE_DIR="$OPTARG" ;;
        n) DRY_RUN=1 ;;
        y) ASSUME_YES=1 ;;
        h) usage 0 ;;
        *) usage 1 ;;
    esac
done

if [[ "$(uname -s)" != "Darwin" ]]; then
    echo "[ERROR] This script must be run on macOS." >&2
    exit 1
fi

if [[ $DRY_RUN -eq 0 && ( "${CI:-}" == "true" || "${CI:-}" == "1" ) ]]; then
    echo "[ERROR] Refusing to download Xcode from archive.org in CI." >&2
    exit 1
fi

if [[ -z "$XCODE_VERSION" ]]; then
    echo "[ERROR] No Xcode version: flake.nix has no readable xcodeVersion. Pass -v <version>." >&2
    exit 1
fi

if ! RELEASE="$(release_info "$XCODE_VERSION")"; then
    echo "[ERROR] Unsupported Xcode version: '$XCODE_VERSION'. Supported: $SUPPORTED_VERSIONS" >&2
    exit 1
fi
IFS="|" read -r BUILD_NUM EXPECTED_SHA1 IA_ITEM FILE_NAME <<< "$RELEASE"

if [[ -z "$TARGET_DIR" ]]; then
    TARGET_DIR="/Applications/Xcode_${XCODE_VERSION}.app"
fi
if [[ "$TARGET_DIR" != *.app || "$TARGET_DIR" == "/" ]]; then
    echo "[ERROR] Target must be an .app path, got: $TARGET_DIR" >&2
    exit 1
fi

# A relative cache or target dir must not change meaning after the extraction cd below.
case "$CACHE_DIR" in
    /*) ;;
    *) CACHE_DIR="$PWD/$CACHE_DIR" ;;
esac
case "$TARGET_DIR" in
    /*) ;;
    *) TARGET_DIR="$PWD/$TARGET_DIR" ;;
esac

# sudo is only needed when the target directory is not writable (for example /Applications).
# The directory may not exist yet, so test the closest parent that does.
SUDO=""
probe="$(dirname "$TARGET_DIR")"
while [[ ! -e "$probe" ]]; do probe="$(dirname "$probe")"; done
if [[ ! -w "$probe" ]]; then
    SUDO="sudo"
fi

# XCODE_XIP_URL can point to another mirror (the SHA-1 and the Apple signature are still checked).
DOWNLOAD_URL="${XCODE_XIP_URL:-https://archive.org/download/${IA_ITEM}/${FILE_NAME}}"
TORRENT_URL="https://archive.org/download/${IA_ITEM}/${IA_ITEM}_archive.torrent"
XIP_PATH="${CACHE_DIR}/${FILE_NAME}"
XIP_PART="${XIP_PATH}.part"

finish_install() {
    if [[ $ASSUME_YES -eq 1 ]]; then
        # sudo runs this app's xcodebuild below: check that binary itself right before.
        if ! /usr/bin/codesign --verify --strict -R='anchor apple' "${TARGET_DIR}/Contents/Developer/usr/bin/xcodebuild"; then
            echo "[ERROR] ${TARGET_DIR}/Contents/Developer/usr/bin/xcodebuild is not signed by Apple. Not selecting it." >&2
            exit 1
        fi
        if [[ "$(xcode-select -p 2>/dev/null || true)" != "${TARGET_DIR}/Contents/Developer" ]]; then
            sudo xcode-select -s "${TARGET_DIR}/Contents/Developer"
        fi
        if ! xcodebuild -license check >/dev/null 2>&1; then
            sudo xcodebuild -license accept
        fi
        if ! xcodebuild -checkFirstLaunchStatus >/dev/null 2>&1; then
            sudo xcodebuild -runFirstLaunch
        fi
        echo "[SUCCESS] Xcode ${XCODE_VERSION} (${BUILD_NUM}) installed and selected."
        xcodebuild -version
    else
        local tool="${TARGET_DIR}/Contents/Developer/usr/bin/xcodebuild"
        echo "[SUCCESS] ${TARGET_DIR} is Xcode ${XCODE_VERSION} (${BUILD_NUM}). Once, accept its license and set it up:"
        echo "  sudo \"${tool}\" -license        # read and accept"
        echo "  sudo \"${tool}\" -runFirstLaunch"
        echo "dnix source builds find it in /Applications, so it need not be selected, as long as a full Xcode is selected (the"
        echo "Command Line Tools alone are not enough for make build-macos). To build with this one by default:"
        echo "  sudo xcode-select -s \"${TARGET_DIR}/Contents/Developer\""
    fi
}

# Apple's own signature (developer.apple.com downloads) or the Mac App Store's. Neither the check
# nor reading version.plist runs anything from the bundle.
XCODE_REQUIREMENT='identifier "com.apple.dt.Xcode" and (anchor apple or (anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.9] exists))'

app_build() {
    /usr/bin/plutil -extract ProductBuildVersion raw -o - "$1/Contents/version.plist" 2>/dev/null
}

verify_apple_xcode() {
    echo "Verifying that $1 is Apple's unmodified Xcode (this takes a moment)..."
    /usr/bin/codesign --verify --strict -R="$XCODE_REQUIREMENT" "$1"
}

echo "================================================================="
echo " Xcode from archive.org (SHA-1 and codesign verified)"
echo "================================================================="
echo " Xcode version : ${XCODE_VERSION} (build ${BUILD_NUM})"
echo " Target        : ${TARGET_DIR}"
echo " Source        : ${DOWNLOAD_URL}"
echo " Expected SHA-1: ${EXPECTED_SHA1}"
echo " Cache         : ${XIP_PATH}"
echo "================================================================="

# Already installed? Nothing in an existing bundle is run or selected before it is verified.
if [[ -e "$TARGET_DIR" ]]; then
    if ! CURRENT_BUILD="$(app_build "$TARGET_DIR")" || [[ -z "$CURRENT_BUILD" ]]; then
        echo "[ERROR] ${TARGET_DIR} exists but is not a complete Xcode (no readable Contents/version.plist)." >&2
        echo "        Nothing was run or changed. Remove it yourself, or choose another path with -d." >&2
        exit 1
    fi
    if [[ "$CURRENT_BUILD" == "$BUILD_NUM" ]]; then
        if ! verify_apple_xcode "$TARGET_DIR"; then
            echo "[ERROR] ${TARGET_DIR} is not Apple's unmodified Xcode." >&2
            echo "        Nothing was run or changed. Remove it yourself, or choose another path with -d." >&2
            exit 1
        fi
        echo "[OK] Xcode ${XCODE_VERSION} (${BUILD_NUM}) is already installed at ${TARGET_DIR}."
        if [[ $DRY_RUN -eq 1 ]]; then
            if [[ $ASSUME_YES -eq 1 ]]; then
                echo "[DRY-RUN] Already installed; would select it, accept the license and run first-launch setup."
            else
                echo "[DRY-RUN] Already installed; nothing to download."
            fi
            exit 0
        fi
        # With -y, finish selection/license/first-launch now instead of exiting
        # before the setup the caller explicitly asked for.
        finish_install
        exit 0
    fi
    echo "[WARN] ${TARGET_DIR} exists with build '${CURRENT_BUILD}', expected '${BUILD_NUM}'. It will be replaced."
    REPLACING=1
fi

if [[ $DRY_RUN -eq 1 ]]; then
    echo "[DRY-RUN] Would download : ${DOWNLOAD_URL}"
    echo "[DRY-RUN] Alternative    : ${TORRENT_URL}"
    echo "[DRY-RUN] Would verify   : SHA-1 ${EXPECTED_SHA1}, pkgutil, then codesign on the extracted app"
    exit 0
fi

mkdir -p "$(dirname "$TARGET_DIR")" 2>/dev/null || true

if [[ $ASSUME_YES -eq 0 ]]; then
    echo "This downloads ~2 GB, needs ~20 GB free while extracting, and uses sudo only if ${TARGET_DIR} is not writable."
    [[ ${REPLACING:-0} -eq 1 ]] && echo "It REPLACES the existing ${TARGET_DIR} (build '${CURRENT_BUILD}'), which is deleted first."
    echo "Redistribution of Xcode by third parties may conflict with Apple's license terms."
    if ! read -r -p "Continue? (yes/no): " ANSWER; then
        ANSWER=""
    fi
    [[ "$ANSWER" == "yes" ]] || { echo "Aborted."; exit 1; }
fi

mkdir -p "$CACHE_DIR"
FREE_KB="$(df -k "$CACHE_DIR" | awk 'NR==2 {print $4}')"
if [[ "$FREE_KB" -lt $((20 * 1024 * 1024)) ]]; then
    echo "[ERROR] At least 20 GB free are required in ${CACHE_DIR}." >&2
    exit 1
fi

# 1. Resumable download. A verified archive is reused; a partial .part file is
# resumed with curl -C - instead of being treated as a complete archive.
if [[ -f "$XIP_PATH" ]]; then
    CACHED_SHA1="$(shasum -a 1 "$XIP_PATH" | awk '{print $1}')"
    if [[ "$CACHED_SHA1" == "$EXPECTED_SHA1" ]]; then
        echo "Using cached archive: $XIP_PATH"
    else
        echo "[WARN] Cached archive does not match the expected SHA-1; downloading again." >&2
        rm -f "$XIP_PATH"
    fi
fi
if [[ ! -f "$XIP_PATH" ]]; then
    if [[ -f "$XIP_PART" ]]; then
        echo "Resuming partial download: $XIP_PART"
    else
        echo "Downloading ${FILE_NAME} (resumable; torrent alternative: ${TORRENT_URL})..."
    fi
    if ! curl -fL -C - --retry 8 --retry-delay 5 --retry-all-errors --progress-bar -o "$XIP_PART" "$DOWNLOAD_URL"; then
        echo "[WARN] Could not resume; restarting the download from scratch." >&2
        rm -f "$XIP_PART"
        curl -fL --retry 8 --retry-delay 5 --retry-all-errors --progress-bar -o "$XIP_PART" "$DOWNLOAD_URL"
    fi
    PART_SHA1="$(shasum -a 1 "$XIP_PART" | awk '{print $1}')"
    if [[ "$PART_SHA1" != "$EXPECTED_SHA1" ]]; then
        echo "[ERROR] SHA-1 mismatch, the download is corrupt or altered." >&2
        echo "  expected: $EXPECTED_SHA1" >&2
        echo "  got     : $PART_SHA1" >&2
        rm -f "$XIP_PART"
        exit 1
    fi
    mv "$XIP_PART" "$XIP_PATH"
fi

# 2. Integrity: SHA-1 from archive.org metadata
echo "Verifying SHA-1..."
ACTUAL_SHA1="$(shasum -a 1 "$XIP_PATH" | awk '{print $1}')"
if [[ "$ACTUAL_SHA1" != "$EXPECTED_SHA1" ]]; then
    echo "[ERROR] SHA-1 mismatch, the download is corrupt or altered." >&2
    echo "  expected: $EXPECTED_SHA1" >&2
    echo "  got     : $ACTUAL_SHA1" >&2
    rm -f "$XIP_PATH"
    exit 1
fi
echo "[OK] SHA-1 matches."

# 3. Authenticity: Apple's signature on the .xip
echo "Checking the archive signature (pkgutil)..."
if ! pkgutil --check-signature "$XIP_PATH"; then
    echo "[ERROR] Apple signature check failed. Not installing." >&2
    exit 1
fi
echo "[OK] The archive is signed. Apple's code signature on the extracted app is checked below."

# Remove the quarantine flag from the archive so that it is not copied to the extracted files.
xattr -d com.apple.quarantine "$XIP_PATH" 2>/dev/null || true

# 4. Extract with Apple's xip, which checks the archive's signature itself. Tools such as unxip do not.
EXTRACT_DIR="${CACHE_DIR}/extract_${BUILD_NUM}"
rm -rf "$EXTRACT_DIR"
mkdir -p "$EXTRACT_DIR"
echo "Extracting (5-10 minutes)..."
if ! (
    cd "$EXTRACT_DIR"
    /usr/bin/xip --expand "$XIP_PATH"
); then
    echo "[ERROR] /usr/bin/xip could not extract the archive (it checks the archive's signature itself)." >&2
    rm -rf "$EXTRACT_DIR"
    exit 1
fi
if [[ ! -d "${EXTRACT_DIR}/Xcode.app" ]]; then
    echo "[ERROR] Extraction failed: Xcode.app not found." >&2
    rm -rf "$EXTRACT_DIR"
    exit 1
fi

EXTRACTED_BUILD="$(app_build "${EXTRACT_DIR}/Xcode.app" || true)"
if [[ "$EXTRACTED_BUILD" != "$BUILD_NUM" ]]; then
    echo "[ERROR] The archive holds build '${EXTRACTED_BUILD:-unknown}', expected '${BUILD_NUM}'. Not installing." >&2
    rm -rf "$EXTRACT_DIR"
    exit 1
fi
if ! verify_apple_xcode "${EXTRACT_DIR}/Xcode.app"; then
    echo "[ERROR] The extracted app is not Apple's unmodified Xcode. Not installing." >&2
    rm -rf "$EXTRACT_DIR"
    exit 1
fi
echo "[OK] Apple's Xcode, build ${BUILD_NUM}."

# 5. Install
echo "Installing to ${TARGET_DIR}${SUDO:+ (sudo)}..."
$SUDO rm -rf "$TARGET_DIR"
$SUDO mv "${EXTRACT_DIR}/Xcode.app" "$TARGET_DIR"
$SUDO xattr -dr com.apple.quarantine "$TARGET_DIR" 2>/dev/null || true
rm -rf "$EXTRACT_DIR"

# 6. Select and first-launch only with -y; otherwise print the commands.
finish_install
