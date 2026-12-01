#!/usr/bin/env bash
# set_cargo_protoc.sh <cargo config> <protoc>
#
# Puts PROTOC into the [env] table of a cargo config and leaves every other line alone. Only the
# line this script marked as its own is ever replaced; a PROTOC you set yourself stays.
set -euo pipefail

config="$1"
protoc="$2"
marker='# set by make build-linux'
line="PROTOC = \"$protoc\" $marker"

if [ ! -e "$config" ]; then
    mkdir -p "$(dirname "$config")"
    printf '[env]\n%s\n' "$line" > "$config"
    echo "[OK] Wrote $config (PROTOC=$protoc)"
    exit 0
fi

tmp="$(mktemp)"
trap 'rm -f "$tmp"' EXIT

if grep -qxF "$line" "$config"; then
    exit 0
elif grep -q "^PROTOC = .* ${marker}\$" "$config"; then
    LINE="$line" MARKER="$marker" awk '
        index($0, "PROTOC = ") == 1 && index($0, ENVIRON["MARKER"]) { print ENVIRON["LINE"]; next }
        { print }' "$config" > "$tmp"
elif grep -Eq '^[[:space:]]*(env\.)?PROTOC[[:space:]]*=|^[[:space:]]*\[env\.PROTOC\]' "$config"; then
    echo "[INFO] $config sets its own PROTOC; leaving it unchanged."
    exit 0
elif grep -Eq '^[[:space:]]*\[env\][[:space:]]*(#.*)?$' "$config"; then
    LINE="$line" awk '
        { print }
        !done && /^[[:space:]]*\[env\][[:space:]]*(#.*)?$/ { print ENVIRON["LINE"]; done = 1 }' "$config" > "$tmp"
elif grep -Eq '^[[:space:]]*env[[:space:]]*[.=]' "$config"; then
    echo >&2 "[ERROR] $config defines 'env' without an [env] table. Add this setting to it yourself:"
    echo >&2 "        PROTOC = \"$protoc\""
    exit 1
else
    { cat "$config"; printf '\n[env]\n%s\n' "$line"; } > "$tmp"
fi

# Write into the existing file, so that a symlink and the permissions stay as they are.
cat "$tmp" > "$config"
echo "[OK] Set PROTOC=$protoc in $config; the other settings are unchanged."
