#!/usr/bin/env bash
# set_cargo_protoc.sh <cargo config> <protoc>
#
# Puts PROTOC into the [env] table of a cargo config and leaves every other line alone. Only the
# line this script marked as its own is replaced, and a PROTOC you set yourself stays, unless it
# is written as PROTOC = "/absolute/path" and that program does not exist (cargo could not use
# it anyway). A file that uses TOML in a way this script does not read (quoted keys or headers,
# multi-line strings, env as an inline table) is not touched: the script says what to add.
set -euo pipefail

config="$1"
protoc="$2"
marker='# set by make build-linux'
line="PROTOC = \"$protoc\" $marker"

# The path goes into a TOML string as it is.
case "$protoc" in
    *\\*|*\"*|*"
"*)
        echo >&2 "[ERROR] The protoc path contains a backslash, a quote or a newline: $protoc"
        exit 1 ;;
esac

if [ -L "$config" ] && [ ! -e "$config" ]; then
    echo >&2 "[ERROR] $config is a symbolic link to a file that does not exist. Fix the link, or add this to the [env] table of your cargo config yourself:"
    echo >&2 "        PROTOC = \"$protoc\""
    exit 1
fi
if [ ! -e "$config" ]; then
    mkdir -p "$(dirname "$config")"
    printf '[env]\n%s\n' "$line" > "$config"
    echo "[OK] Wrote $config (PROTOC=$protoc)"
    exit 0
fi

# One pass over the file; fields are tab separated, "-" means none:
#   marked    line number of the PROTOC line this script wrote (in [env])
#   own       line number of another PROTOC in [env], or "table" for [env.PROTOC]/env.PROTOC
#   ownval    the value of that line when it is a plain "..." string
#   envline   line number of the [env] header
#   inline    "1" when env is defined without an [env] table (env = {...}, env.X = ...)
#   unsure    "1" when the file uses something this pass does not read
# PROTOC under any other table does not count: cargo only reads [env].
state="$(awk -v marker="$marker" '
    function show(v) { return v == "" ? "-" : v }
    { sub(/\r$/, "") }
    NR == 1 { sub(/^\357\273\277/, "") }
    /"""|'"'''"'/ { unsure = 1 }
    /^[ \t]*\[\[[ \t]*["'"'"']?env/ { unsure = 1 }
    /^[ \t]*\[\[/ { cur = "[[array]]"; next }
    /^[ \t]*\[[^],=[]*\][ \t]*(#.*)?$/ {
        h = $0; sub(/^[ \t]*\[[ \t]*/, "", h); sub(/[ \t]*\][ \t]*(#.*)?$/, "", h)
        # A quote anywhere in a header that mentions env ("env", env."PROTOC", ...) is not read.
        if (h ~ /["'"'"']/ && h ~ /env/) unsure = 1
        gsub(/[ \t]/, "", h); cur = h
        if (cur == "env" && !envline) envline = NR
        if (cur == "env.PROTOC") own = "table"
        next
    }
    cur == "" && /^[ \t]*["'"'"']env["'"'"']/ { unsure = 1 }
    cur == "" && /^[ \t]*env[ \t]*=/ { inline = 1; next }
    cur == "" && /^[ \t]*env[ \t]*\.[ \t]*PROTOC[ \t]*=/ { own = "table"; next }
    cur == "" && /^[ \t]*env[ \t]*\./ { inline = 1; next }
    cur == "env" && /^[ \t]*["'"'"']PROTOC["'"'"']/ { unsure = 1 }
    cur == "env" && /^[ \t]*PROTOC[ \t]*\./ { unsure = 1 }
    cur == "env" && /^[ \t]*PROTOC[ \t]*=/ {
        if (index($0, marker)) { marked = NR }
        else {
            own = NR
            # Only the plain form PROTOC = "/path" has a value we can check; a literal string,
            # an inline table or anything else is yours and stays.
            if ($0 ~ /^[ \t]*PROTOC[ \t]*=[ \t]*"[^"]*"[ \t]*(#.*)?$/) {
                v = $0; sub(/^[^=]*=[ \t]*"/, "", v); sub(/"[^"]*$/, "", v); ownval = v
            }
        }
    }
    END { printf "%s\t%s\t%s\t%s\t%s\t%s\n", show(marked), show(own), show(ownval), show(envline), show(inline), show(unsure) }
' "$config")"
IFS="$(printf '\t')" read -r marked own ownval envline inline unsure <<EOF
$state
EOF

if [ "$unsure" = "1" ] || { [ "$inline" = "1" ] && [ "$own" = "-" ]; }; then
    echo >&2 "[ERROR] $config uses TOML that set_cargo_protoc.sh does not read. Add this to its [env] table yourself:"
    echo >&2 "        PROTOC = \"$protoc\""
    exit 1
fi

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
elif [ "$own" = "table" ] || { [ "$own" != "-" ] && { [ -z "$ownval" ] || [ "${ownval#/}" = "$ownval" ] || [ -x "$ownval" ]; }; }; then
    echo "[INFO] $config sets its own PROTOC; leaving it unchanged."
    exit 0
elif [ "$own" != "-" ]; then
    echo "[INFO] $config has PROTOC=$ownval, which does not exist; replacing it."
    replace_line "$own"
elif [ "$envline" != "-" ]; then
    LINE="$line" awk -v n="$envline" '{ print } NR == n { print ENVIRON["LINE"] }' "$config" > "$tmp"
else
    { cat "$config"; printf '\n[env]\n%s\n' "$line"; } > "$tmp"
fi

if [ ! -w "$config" ]; then
    echo >&2 "[ERROR] $config is not writable. Make it writable, or add this to its [env] table yourself:"
    echo >&2 "        PROTOC = \"$protoc\""
    exit 1
fi
# Write into the existing file, so that a symlink and the permissions stay as they are.
cat "$tmp" > "$config"
echo "[OK] Set PROTOC=$protoc in $config; the other settings are unchanged."
