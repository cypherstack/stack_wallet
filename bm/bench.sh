#!/usr/bin/env bash
# Time one `make build-*` run and append a row to bm/results/<host>.csv.
#
#   bash bm/bench.sh                         cold: `make clean`, then build, sccache as configured
#   bash bm/bench.sh --warm                  build again without cleaning
#   bash bm/bench.sh --clean app             `make clean-app` first (keeps .dart_tool/hooks_runner)
#   bash bm/bench.sh --clean native          `make clean-native` first (rebuilds Rust/Go/C libraries)
#   bash bm/bench.sh --sccache off           run without the sccache rustc-wrapper (config restored after)
#   bash bm/bench.sh --sccache on            require it (run `make sccache-setup` first)
#   bash bm/bench.sh --label some-name PREBUILTS=1
#
# Anything else is passed to make. VERSION, BUILD_NUM and CONFIRM=1 get defaults.
# With sccache installed, its hit/miss counters are reset before and read after the build.
set -euo pipefail

clean=full; sccache=keep; label=""; flags=()
while [ $# -gt 0 ]; do
  case "$1" in
    --warm) clean=none ;;
    --clean|--sccache|--label)
      [ $# -ge 2 ] || { echo "$1 needs a value (see the top of this file)" >&2; exit 2; }
      case "$1" in --clean) clean="$2" ;; --sccache) sccache="$2" ;; *) label="$2" ;; esac
      shift ;;
    *) flags+=("$1") ;;
  esac
  shift
done
flags_text="${flags[*]:-}"
case "$clean" in full|app|native|none) ;; *) echo "--clean: full|app|native|none" >&2; exit 2 ;; esac
case "$sccache" in keep|on|off) ;; *) echo "--sccache: on|off|keep" >&2; exit 2 ;; esac
[ -n "$label" ] || label="$clean-sccache-$sccache"
label="$(printf '%s' "$label" | tr -c 'A-Za-z0-9._-' '_')"   # the label goes into a CSV column

case "$(uname -s)" in
  Darwin) target=build-macos ;;
  Linux) target=build-linux ;;
  *) echo "bench.sh supports macOS and Linux only" >&2; exit 1 ;;
esac

# The Makefile needs VERSION and a BUILD_NUM that is not below the latest release
# tag, and build_app.sh asks a question unless CONFIRM=1.
extra=""
case " $flags_text " in *" VERSION="*) ;; *) extra="$extra VERSION=0.0.0" ;; esac
case " $flags_text " in
  *" BUILD_NUM="*) ;;
  *)
    # Like the Makefile: only the tags behind this commit count. Outside a git repository there are none.
    tag_num="$(git tag --merged HEAD -l 'build_*' --sort=-v:refname 2>/dev/null | sed -n 's/^build_\([0-9][0-9]*\)$/\1/p' | head -n1 || true)"
    extra="$extra BUILD_NUM=${tag_num:-1}"
    ;;
esac
case " $flags_text " in *" CONFIRM="*) ;; *) extra="$extra CONFIRM=1" ;; esac

# --- sccache on/off. Flutter hooks only see sccache through the rustc-wrapper
# line in the cargo config, so "off" runs with a copy that lacks that line. Your own file, or the
# symlink in its place, is moved aside untouched and moved back by a trap, also when the build
# crashes.
cargo_cfg="$HOME/.cargo/config.toml"   # the hooks do not see CARGO_HOME
backup="$cargo_cfg.bench.bak"
moved=0
has_wrapper() { [ -f "$cargo_cfg" ] && grep -q 'rustc-wrapper' "$cargo_cfg"; }
restore() {
  [ "$moved" = 1 ] || return 0
  rm -f "$cargo_cfg" && mv "$backup" "$cargo_cfg" && moved=0 && echo "[bench] cargo config restored"
}
trap restore EXIT
if [ -e "$backup" ] || [ -L "$backup" ]; then
  echo "[bench] $backup is left over from an interrupted run: it is your cargo config. Move it back first." >&2
  exit 1
fi
if [ "$sccache" = off ] && has_wrapper; then
  mv "$cargo_cfg" "$backup"
  moved=1
  # grep exits 1 when the wrapper line is the only line: the copy is then empty, which is fine.
  # cp -p first: the copy then has the owner and permissions of your file, not the umask's.
  cp -p "$backup" "$cargo_cfg"
  chmod u+w "$cargo_cfg"   # a read-only original must not stop the copy from being written
  grep -v 'rustc-wrapper' "$backup" > "$cargo_cfg" || [ $? -eq 1 ]
  if grep -q 'rustc-wrapper' "$cargo_cfg"; then
    echo "[bench] could not remove the wrapper line from the copy of $cargo_cfg; your file is restored." >&2
    exit 1
  fi
  echo "[bench] sccache disabled for this run (your config is at $backup meanwhile)"
elif [ "$sccache" = on ] && ! has_wrapper; then
  echo "[bench] --sccache on, but $cargo_cfg has no rustc-wrapper; run: make sccache-setup" >&2
  exit 1
fi
have_sccache=0; command -v sccache >/dev/null 2>&1 && have_sccache=1
[ "$have_sccache" = 1 ] && sccache --zero-stats >/dev/null 2>&1 || true

host="$(hostname -s 2>/dev/null || echo unknown)"
out="bm/results/$host.csv"
mkdir -p bm/results
[ -f "$out" ] || echo "date,label,commit,host,arch,os,clean,sccache,flags,wall_sec,success,disk_delta_kb,cache_hits,cache_misses" > "$out"

case "$clean" in
  full) make clean >/dev/null 2>&1 ;;
  app) make clean-app >/dev/null 2>&1 ;;
  native) make clean-native >/dev/null 2>&1 ;;
esac
disk_kb() { du -sk . 2>/dev/null | cut -f1 || true; }
disk_before="$(disk_kb)"
start="$(date +%s)"

# A failed build is a result too: keep going so the row is written.
set +e
# $extra holds only words made here (no spaces inside a word); your own arguments stay intact.
# shellcheck disable=SC2086
make "$target" ${flags[@]+"${flags[@]}"} $extra 2>&1 | tail -n 5
status=${PIPESTATUS[0]}
set -e
wall=$(( $(date +%s) - start ))

hits="-"; misses="-"
if [ "$have_sccache" = 1 ]; then
  stats="$(sccache --show-stats 2>/dev/null || true)"
  hits="$(printf '%s\n' "$stats" | awk '/^Cache hits[[:space:]]+[0-9]+/ {print $3; exit}')"
  misses="$(printf '%s\n' "$stats" | awk '/^Cache misses[[:space:]]+[0-9]+/ {print $3; exit}')"
  hits="${hits:--}"; misses="${misses:--}"
fi

echo "$(date -u +%Y-%m-%dT%H:%M:%SZ),$label,$(git rev-parse --short HEAD 2>/dev/null || echo unknown),$host,$(uname -m),$(uname -s),$clean,$sccache,${flags_text:--},$wall,$((status == 0)),$(( $(disk_kb) - disk_before )),$hits,$misses" >> "$out"

if [ "$status" = 0 ]; then echo "[bench] ok in ${wall}s (sccache hits/misses: $hits/$misses)"; else echo "[bench] build FAILED after ${wall}s; run make $target directly for the full output" >&2; fi
exit "$status"
