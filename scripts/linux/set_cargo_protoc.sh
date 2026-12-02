#!/usr/bin/env bash
# set_cargo_protoc.sh <cargo config> <protoc>
#
# Puts PROTOC into the [env] table of a cargo config and leaves every other line alone. Only the
# line this script marked as its own is replaced, and a PROTOC you set yourself stays, unless it
# points to a program that does not exist (cargo could not use it anyway).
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

# One pass over the file; fields are tab separated, "-" means none:
#   marked    line number of the PROTOC line this script wrote (in [env])
#   own       line number of another PROTOC in [env], or "table" for [env.PROTOC]/env.PROTOC
#   ownval    the plain value of that line
#   envline   line number of the [env] header
#   inline    "1" when env is defined without an [env] table (env = {...}, env.X = ...)
# PROTOC under any other table does not count: cargo only reads [env].
state="$(awk -v marker="$marker" '
    function show(v) { return v == "" ? "-" : v }
    /^[ \t]*\[\[/ { cur = "[[array]]"; next }
    /^[ \t]*\[/ {
        h = $0; sub(/^[ \t]*\[[ \t]*/, "", h); sub(/[ \t]*\][ \t]*(#.*)?$/, "", h); cur = h
        if (cur == "env" && !envline) envline = NR
        if (cur == "env.PROTOC") own = "table"
        next
    }
    cur == "" && /^[ \t]*env[ \t]*=/ { inline = 1; next }
    cur == "" && /^[ \t]*env[ \t]*\.[ \t]*PROTOC[ \t]*=/ { own = "table"; next }
    cur == "" && /^[ \t]*env[ \t]*\./ { inline = 1; next }
    cur == "env" && /^[ \t]*PROTOC[ \t]*=/ {
        if (index($0, marker)) { marked = NR }
        else {
            own = NR; v = $0; sub(/^[^=]*=[ \t]*"/, "", v); sub(/".*$/, "", v); ownval = v
        }
    }
    END { printf "%s\t%s\t%s\t%s\t%s\n", show(marked), show(own), show(ownval), show(envline), show(inline) }
' "$config")"
IFS="$(printf '\t')" read -r marked own ownval envline inline <<EOF
$state
EOF

tmp="$(mktemp)"
trap 'rm -f "$tmp"' EXIT

replace_line() {
    LINE="$line" awk -v n="$1" 'NR == n { print ENVIRON["LINE"]; next } { print }' "$config" > "$tmp"
}

if [ "$marked" != "-" ]; then
    if [ "$(sed -n "${marked}p" "$config")" = "$line" ]; then
        exit 0
    fi
    replace_line "$marked"
elif [ "$own" = "table" ] || { [ "$own" != "-" ] && { [ -z "$ownval" ] || [ -x "$ownval" ]; }; }; then
    echo "[INFO] $config sets its own PROTOC; leaving it unchanged."
    exit 0
elif [ "$own" != "-" ]; then
    echo "[INFO] $config has PROTOC=$ownval, which does not exist; replacing it."
    replace_line "$own"
elif [ "$inline" = "1" ]; then
    echo >&2 "[ERROR] $config defines 'env' without an [env] table. Add this setting to it yourself:"
    echo >&2 "        PROTOC = \"$protoc\""
    exit 1
elif [ "$envline" != "-" ]; then
    LINE="$line" awk -v n="$envline" '{ print } NR == n { print ENVIRON["LINE"] }' "$config" > "$tmp"
else
    { cat "$config"; printf '\n[env]\n%s\n' "$line"; } > "$tmp"
fi

# Write into the existing file, so that a symlink and the permissions stay as they are.
cat "$tmp" > "$config"
echo "[OK] Set PROTOC=$protoc in $config; the other settings are unchanged."
