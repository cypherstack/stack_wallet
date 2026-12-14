#!/usr/bin/env bash

# Checks for a full Xcode.app and, if none is selected, points xcode-select at an installed one.
# Nix cannot provide Xcode. This script does not install it; without one it fails with
# instructions (see also scripts/download_xcode.sh).
#
# Run directly (bash script.sh). On error this exits the shell; do not source.
if [ -n "${ZSH_VERSION:-}" ]; then
  if [[ "${ZSH_EVAL_CONTEXT:-}" == *file* ]]; then
    set -uo pipefail                           # sourced in zsh, don't -e
  else
    set -euo pipefail                          # executed in zsh
  fi
elif [ -n "${BASH_VERSION:-}" ]; then
  if [[ "${BASH_SOURCE[0]}" != "$0" ]]; then
    set -uo pipefail                           # sourced in bash, don't -e
  else
    set -euo pipefail                          # executed in bash
  fi
else
  set -euo pipefail                            # unknown shell
fi
die() { echo "$@" >&2; exit 1; }

if [[ "$(uname -s)" != "Darwin" ]]; then
  die "This installer is for macOS only."
fi

echo "Checking Xcode..."

# Any full Xcode that is already selected stays selected, whatever its file name (Xcode.app,
# Xcode_27.1.app, Xcode-beta.app, ...) and wherever it lives. Only an unusable selection (none, or
# the Command Line Tools) is replaced by an Xcode found in $XCODE_APPS_DIR.
XCODE_APPS_DIR="${XCODE_APPS_DIR:-/Applications}"
SELECTED_DEV="$(xcode-select -p 2>/dev/null || true)"

if [[ "$SELECTED_DEV" == /*.app/Contents/Developer && -x "$SELECTED_DEV/usr/bin/xcodebuild" ]]; then
  XCODE_APP="${SELECTED_DEV%/Contents/Developer}"
else
  if [[ -n "${XCODE_APP:-}" ]]; then
    if [[ ! -x "$XCODE_APP/Contents/Developer/usr/bin/xcodebuild" ]]; then
      die "[ERROR] XCODE_APP is not a full Xcode.app: $XCODE_APP"
    fi
  elif [[ -d "$XCODE_APPS_DIR/Xcode.app" ]]; then
    XCODE_APP="$XCODE_APPS_DIR/Xcode.app"
  else
    # Prefer the newest versioned install; alphabetically Xcode_16.2.app comes
    # before Xcode_27.1.app, and Xcodes.app is not Xcode.
    XCODE_APP="$(find "$XCODE_APPS_DIR" -maxdepth 1 -type d -name 'Xcode*.app' ! -name 'Xcodes.app' -print 2>/dev/null | sort -V | tail -n 1 || true)"
  fi
  if [[ -z "$XCODE_APP" ]]; then
    die "[ERROR] Full Xcode is required for macOS/iOS builds (Command Line Tools alone are not enough). Install it, then re-run this script:
  - Mac App Store: search 'Xcode' and install, or run 'mas install 497799835' if you already have 'mas' set up
  - Or download the .xip directly from https://developer.apple.com/download/all/?q=xcode"
  fi
  case "$XCODE_APP" in
    *..*) die "[ERROR] Refusing to sudo-select an Xcode whose path contains '..': $XCODE_APP" ;;
    /Applications/*) ;;
    *) die "[ERROR] Refusing to sudo-select an Xcode outside /Applications (move it there): $XCODE_APP" ;;
  esac
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
bash "$SCRIPT_DIR/verify_xcode.sh" "$XCODE_APP" \
  || die "[ERROR] Xcode signature verification failed for $XCODE_APP."

if [[ "$SELECTED_DEV" == "$XCODE_APP/Contents/Developer" ]]; then
  echo "Xcode already selected: $XCODE_APP"
else
  echo "Xcode found at $XCODE_APP. Setting xcode-select path..."
  sudo /usr/bin/xcode-select -s "$XCODE_APP/Contents/Developer"
  # Check the licence and first-launch setup after changing the selection.
  tool="$XCODE_APP/Contents/Developer/usr/bin/xcodebuild"
  if ! sudo "$tool" -license check >/dev/null 2>&1; then
    echo "Accepting the Xcode license..."
    sudo "$tool" -license accept
  fi
  if ! sudo "$tool" -checkFirstLaunchStatus >/dev/null 2>&1; then
    echo "Running Xcode first-launch setup..."
    sudo "$tool" -runFirstLaunch
  fi
fi
