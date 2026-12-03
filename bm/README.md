# Build and cache benchmarks

Run these in the shell you build in (`nix develop`). A changed `PATH` or `NIX_*` variable
makes Flutter rebuild the native libraries, so the first run in a new shell is not comparable.

| Script | What it does |
|---|---|
| `bench.sh` | times one `make build-macos` or `build-linux` and appends it to `bm/results/<host>.csv` (ignored by git) |
| `matrix.sh` | six runs: cold and warm without and with sccache, then `clean-app` and `clean-native`; prints the report |
| `report.sh` | prints the CSV as a table, each run compared with the first |

```sh
make sccache-setup                            # once, for the sccache runs
bash bm/matrix.sh PREBUILTS=1
bash bm/bench.sh                              # one cold build: it runs make clean first
bash bm/bench.sh --warm --label second-run    # nothing cleaned
bash bm/bench.sh --clean native --sccache off
```

A row records clean mode, sccache, make flags, seconds, success (a failed build is recorded
too), disk growth and sccache hits and misses.

- Flutter build hooks see sccache only through `~/.cargo/config.toml`, which
  `make sccache-setup` writes. For one run, `--sccache off` moves your config (or its symlink)
  aside, builds with a copy without that line, and moves it back.
  `RUSTC_WRAPPER`, `RUSTFLAGS` and `CARGO_HOME` do not reach the hooks.
- `make clean-app` keeps the native libraries; `make clean-native` removes only them.
- `CARGO_TARGET_DIR` has no effect: `native_toolchain_rust` passes `--target-dir`.
