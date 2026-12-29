#!/usr/bin/env bash
set -euo pipefail

# Runs the Zcash end-to-end suite (integration_test/zcash): ZcashWallet with
# the app's own zcash-ffi library against a private regtest chain. The suite
# starts a zebrad and a lightwalletd for itself, on free local ports and in a
# temporary directory, and stops them when it ends.
#
# It needs a zebrad and a lightwalletd executable. They are taken from
# ZEBRAD_BIN and LIGHTWALLETD_BIN, or from PATH. The suite is tested with
# zebrad 7.0.0 and lightwalletd 0.6.1.
#
# A payment to a Sapling address and a move of Sapling funds need the Sapling
# proving parameters. The wallets download them
# unless SAPLING_PARAMS_DIR names a directory that holds sapling-spend.params
# and sapling-output.params.
#
# Usage: bash scripts/zcash_e2e_test.sh [device] [flutter test options]
# The device defaults to linux. A Linux host without a display needs one, for
# example
#   xvfb-run -a bash scripts/zcash_e2e_test.sh
# Set FLUTTER_BIN to use a Flutter executable other than the one on PATH.
#
# It runs on Linux only: the sandboxed macOS debug app cannot start zebrad
# (see docs/building/testing.md).

# Prints the absolute path of the executable named by $1, or by $2 on PATH.
executable() {
  local found
  if [[ -n "$1" ]]; then
    found="$1"
  else
    found="$(command -v "$2" || true)"
  fi
  if [[ -z "$found" || ! -x "$found" ]]; then
    printf '%s not found. Install it or set %s.\n' "$2" "$3" >&2
    return 1
  fi
  printf '%s/%s\n' "$(cd -- "$(dirname -- "$found")" && pwd)" "$(basename -- "$found")"
}

# Before the cd below, so that a path relative to the directory the script
# is run from is found.
zebrad="$(executable "${ZEBRAD_BIN:-}" zebrad ZEBRAD_BIN)"
lightwalletd="$(executable "${LIGHTWALLETD_BIN:-}" lightwalletd LIGHTWALLETD_BIN)"
if [[ -n "${SAPLING_PARAMS_DIR:-}" ]]; then
  SAPLING_PARAMS_DIR="$(cd -- "$SAPLING_PARAMS_DIR" && pwd)"
fi

cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.."

flutter_bin="${FLUTTER_BIN:-flutter}"
case "$(uname -s)" in
  Linux*) ;;
  Darwin*)
    printf 'The Zcash regtest suite runs on Linux only: the sandboxed macOS app cannot start zebrad.\n' >&2
    exit 1
    ;;
  *)
    printf 'The Zcash regtest suite runs on a Linux host.\n' >&2
    exit 1
    ;;
esac
# A first argument that is an option is one of flutter test's.
device=linux
if [[ $# -gt 0 && "$1" != -* ]]; then
  device="$1"
  shift
fi
if [[ "$device" != linux ]]; then
  printf 'The Zcash regtest suite runs on the linux device, not on %s.\n' "$device" >&2
  exit 1
fi

if [[ ! -f pubspec.yaml ]]; then
  printf 'pubspec.yaml not found. Configure the app first (scripts/build_app.sh).\n' >&2
  exit 1
fi
# An app without the ZCASH flag depends on zcash_flutter but does not build
# its library.
if ! grep -A1 '^    zcash_flutter:$' pubspec.yaml | grep -q '^      enabled: true$'; then
  printf 'The zcash_flutter library is not built. Configure an app with ZCASH enabled.\n' >&2
  exit 1
fi

# The suite stops its nodes itself. When the app dies first, this stops them:
# they keep their files below this directory, and their command lines name it.
run_dir="$(mktemp -d "${TMPDIR:-/tmp}/stack_zcash_e2e_run_XXXXXXXX")"
cleanup() {
  pkill -KILL -f -- "$run_dir/" || true
  rm -rf -- "$run_dir"
}
trap cleanup EXIT

TMPDIR="$run_dir" "$flutter_bin" test integration_test/zcash/zcash_regtest_test.dart \
  -d "$device" \
  --dart-define=ZEBRAD_BIN="$zebrad" \
  --dart-define=LIGHTWALLETD_BIN="$lightwalletd" \
  ${SAPLING_PARAMS_DIR:+--dart-define=SAPLING_PARAMS_DIR="$SAPLING_PARAMS_DIR"} \
  "$@"
