# Building with make

The `Makefile` wraps `scripts/build_app.sh` and `flutter build`: it checks the requirements,
runs the build steps and picks the dnix mode. **Every `make` build needs Nix.** The flake
(`flake.nix`) is the toolchain, and the four [dnix](native-libraries.md) packages (native
wallet libraries) are compiled from source (`PREBUILTS=0`) or taken as verified prebuilts (`PREBUILTS=1`). Windows (Git Bash) is the one
exception: it has no Nix and uses the prebuilts. [Android](#android) also needs a JDK and the
Android SDK.

| | For | How |
|---|---|---|
| **Local builds** (this page) | testers, reproducing a build, your own builds | `make build-*` |
| CI development builds | pushes to `staging`, version tags, manual runs | `.github/workflows/build.yaml`: `build_app.sh ... -d -s`, then `flutter build`; no Nix |
| Official releases | users | published on the [Releases page](https://github.com/cypherstack/stack_wallet/releases) |

A local build is not a release: it is not signed for distribution, and the API keys are empty
stubs unless you provide your own `lib/external_api_keys.dart`.

## Quick start

macOS (Apple Silicon):

```sh
make bootstrap-macos                 # installs Nix (asks first) and checks the full Xcode
make bootstrap                       # enters the Nix shell (or: direnv allow)
# then, inside that shell:
make build-macos VERSION=x.y.z BUILD_NUM=nnn
```

Linux (x86_64), see also [Linux](#linux):

```sh
make bootstrap-nix                   # installs Nix (multi-user with systemd, else single-user)
make bootstrap                       # enters the Nix shell
# then, inside that shell:
make build-linux VERSION=x.y.z BUILD_NUM=nnn
```

On macOS the default `PREBUILTS=0` needs the pinned Xcode in `/Applications`
(`make bootstrap-xcode-download` fetches it; `make toolchain` shows the version);
`PREBUILTS=1` does not. Intel Macs are not supported.

Right after Nix is installed, the same terminal does not have `nix` on `PATH` yet.
`make bootstrap` finds the installation anyway; for `nix` or `direnv` commands of your own,
open a new terminal.

`VERSION` and `BUILD_NUM` are required. `BUILD_NUM` must not be below the latest `build_*`
tag contained in the checked-out commit, so an older release can be rebuilt (without such tags
this check is skipped). In scripts, use `nix develop --command make ...` instead of an
interactive shell.

The flake provides Flutter, Go, rustup, sccache, CMake, Meson, Ninja, pkg-config and protoc
from a pinned nixpkgs, and installs the Rust toolchains on first entry. Xcode comes from the
host.

## Versions

The two Rust versions (Xelis and the DNSSEC resolver) and the Xcode version that dnix source
builds need are set at the top of `flake.nix`. The shell exports them as `STACK_RUST_VERSION`, `STACK_DNSSEC_RUST_VERSION` and
`STACK_XCODE_VERSION`, which `make` reads. `make toolchain` shows them. Flutter and Go come
from the pinned nixpkgs: change its revision in `flake.nix`, then run `nix flake lock`.
The shell selects the Flutter major/minor release from the app's constraint in
`scripts/app_config/templates/pubspec.template.yaml`. The nixpkgs revision fixes the patch
release. Run `flutter --version` in the shell to see both the Flutter and Dart versions.
The CI image pins its Flutter version in the `Dockerfile`.

## Reproducibility

The flake pins nixpkgs (Flutter, Go, CMake and the other tools) and names the Rust versions;
Xcode, the JDK and the Android SDK come from the host. dnix checks its four packages against
recorded hashes in both modes. Compiled files contain absolute paths and the commit hash. **To compare two
builds, use the same commit, `VERSION`, `BUILD_NUM`, checkout path, home directory and, on
Linux, `PUB_CACHE`** (it defaults to `<checkout>/.pub-cache` on NixOS and to `~/.pub-cache`
elsewhere). On NixOS, or with a `PUB_CACHE` inside the checkout, `make build-linux` also puts
the flake's `PROTOC` into the `[env]` table of `.cargo/config.toml` in the checkout. It marks the
line it wrote with a comment and replaces that line again when the path changes. Every other
setting stays, and so does a `PROTOC` of your own, unless it is written as
`PROTOC = "/absolute/path"` and that path is not an executable file. If the file uses TOML the script
does not read (quoted keys or headers, multi-line strings, `env` as an inline table), the build
stops, leaves the file alone and tells you what to add.

Measured under these conditions, two clean builds from fresh clones each (the Linux rows are
from before the bundle shipped coinlib's own `libsecp256k1`; Linux: 244 entries, the 240
regular files and 4 links):

| App | Mode | The two builds ran on | Identical files |
|---|---|---|---|
| Linux | source, prebuilts | the same NixOS machine | 244 of 244 |
| Linux | source, prebuilts | two Ubuntu 24.04 runners | 244 of 244 |
| Linux | source, prebuilts | NixOS and an Ubuntu 24.04 runner, with the same `PUB_CACHE` | 244 of 244 |
| macOS | source, prebuilts | the same Mac | 363 of 363 |
| macOS | prebuilts | two hosted Macs | 362 of 363 (the main executable differs) |
| iOS | source, prebuilts | the same Mac | 389 or 390 of 392 |
| iOS | prebuilts | two hosted Macs | 390 of 392 |
| Android | prebuilts | the same Mac, and the same NixOS machine, with the same signing key | all files in the three APKs; only the APK signing block differs |
| Windows | prebuilts | the same Windows 11 VM | 224 of 243 |

On iOS the differing files are among the main executable, `mwebd` and `Assets.car` (in the
inspected case only its timestamp). The 19 Windows files differ in 4 to 30 bytes each; in the two
that were inspected these are linker timestamps.

The Linux bundle ships coinlib's own `libsecp256k1`. With it, two of the Linux comparisons
were repeated, between two Ubuntu 24.04 runners and on one NixOS machine: in both
modes all 240 regular files were identical (the four links were not compared separately). On
the NixOS machine the second source build took the four dnix packages from the Nix store, where
the first one had built them; the two runners each built their own. The comparison between
NixOS and Ubuntu was made with the earlier bundle.

For comparison, on NixOS (Linux, prebuilts) another home directory alone changed 3 files,
another checkout path alone changed 17.

## Bootstrap and checks

| Target | What it does |
|---|---|
| `bootstrap-nix` | installs Nix (macOS or Linux), if it is missing, with the official installer and enables `nix-command` and `flakes`. It asks before it runs the downloaded script; `NIX_INSTALL_YES=1` skips the question |
| `bootstrap-macos` | `bootstrap-nix`, then `bootstrap-xcode` |
| `bootstrap-xcode` | verifies Apple's Xcode signature and nested code. It keeps a selected full Xcode or selects a verified installation and completes licence and first-launch setup with `sudo` |
| `bootstrap-xcode-download` | opt-in: downloads the Xcode pinned in `flake.nix` from archive.org and checks its SHA-1; only Apple's `xip` extracts it. Before installing, and before it runs or selects an Xcode that is already there, `codesign` must confirm Apple's unmodified Xcode of the pinned build. Needs 20 GB free, refuses to run in CI. `ARGS=-y` skips the question, replaces an Xcode of another build at the target path without asking, **and** selects the new one, accepts its licence and runs the first-launch setup |
| `check-reqs`, `check-reqs-macos`, `check-sdk-macos`, `diagnose-env-macos` | check the shell, tools, Rust toolchains, Xcode and SDK; print the environment |

`PREBUILTS=0` (the default) needs the Xcode pinned in `flake.nix` (`make toolchain` shows it)
in `/Applications`, next to the one you use if that is another version. It need not be
selected, but a full Xcode has to be: the Command Line Tools alone are not enough.

## Linux

`make build-linux` supports x86_64 only. On ARM Linux the app cannot run: its database (Isar)
and the published wallet libraries have no `linux_arm64` build.

The flake supplies the tools. The first `make build-linux` also clones and builds JsonCPP and
libsecret (network access to github.com and git.cypherstack.com; a second run of these two steps needs no network). The
libsecp256k1 in the bundle is the one that `coinlib_flutter` builds from its own pinned commit.
With an earlier state of this change, a bare Ubuntu 24.04 container with the packages
`make git curl xz-utils ca-certificates sudo` was enough for `bootstrap-nix` and a build with
`PREBUILTS=1`.

At run time:

- The app needs `xdg-user-dir` (package `xdg-user-dirs`) on `PATH`.
- The Flutter engine from Nix does not search the bundle's `lib` folder, so
  `make build-linux` adds `$ORIGIN` to the `RUNPATH` of `libflutter_linux_gtk.so`. Without
  that (plain `flutter build linux` in the Nix shell) the window stays empty.
- On distributions other than NixOS, programs from Nix do not use the system's OpenGL
  drivers: the app aborts (`No provider of eglGetPlatformDisplayEXT`) or its window stays
  black. Start it from the repository root with Mesa from the flake's nixpkgs:

<!-- run-with-mesa -->
```sh
rev=$(sed -n 's|.*nixpkgs.url = "github:NixOS/nixpkgs/\([0-9a-f]*\)".*|\1|p' flake.nix)
mesa=$(nix build --no-link --print-out-paths "github:NixOS/nixpkgs/$rev#mesa" | head -n1)
glvnd=$(nix build --no-link --print-out-paths "github:NixOS/nixpkgs/$rev#libglvnd.out" | head -n1)
__EGL_VENDOR_LIBRARY_DIRS="$mesa/share/glvnd/egl_vendor.d" LIBGL_DRIVERS_PATH="$mesa/lib/dri" \
GBM_BACKENDS_PATH="$mesa/lib/gbm" LD_LIBRARY_PATH="$mesa/lib:$glvnd/lib" \
  build/linux/x64/release/bundle/stack_wallet
```

This was tested with software rendering. It does not provide the proprietary NVIDIA driver.

**The bundle is for the machine that built it, not for distribution:** its ELF interpreter and
`RUNPATH` point into `/nix/store`. For a bundle for a stock Ubuntu, build without Nix as in
the [Linux guide](linux.md).

## Windows

`make build-windows` runs in Git Bash, without Nix, with the verified prebuilts. It needs the
tools of the [Windows guide](windows.md) and **GNU Make**, which Git for Windows does not
include.

**Antivirus.** Microsoft Defender blocked the published Monero wallet DLL (package
`cs_monero_flutter_libs_windows`, `Trojan:Win32/Pomal!rfn`) on a Windows 11 build machine;
on one run also the Wownero DLL (`Trojan:Win32/Wacatac.A!ml`). The build then fails with
`MSB3073` in `INSTALL.vcxproj`, and the output does not mention the antivirus; the protection
history in Windows Security does.

We have not established whether these are false positives. Until that is clear, do not add
antivirus exclusions for this build, and do not put DLLs from another source in their place:
`pub` checks a package archive against `pubspec.lock` when it downloads it, not files copied
into the cache later.

## Android

The flake does **not** provide the Android toolchain. Install:

A JDK (set `JAVA_HOME` and put its `bin` on `PATH`) and the Android SDK with its platforms,
build tools, CMake and the NDKs. The versions CI uses are in the `android` stage of the
[`Dockerfile`](../../Dockerfile); the [Linux guide](linux.md#android-tools) describes the
Android Studio route. Set `ANDROID_HOME` or `ANDROID_SDK_ROOT`; without them the SDK that
Flutter is configured with is used.

```sh
make android-dev-key                 # once: a throw-away signing key, never for releases
make build-android VERSION=x.y.z BUILD_NUM=nnn
```

Android uses the verified prebuilts (`-d`) unless the Nix shell runs on x86_64 Linux, where it
follows `PREBUILTS`. `ANDROID_PREBUILTS=0` asks for the source build and needs exactly that host.

Two things differ from a normal Flutter setup:

- The flake's Flutter SDK is in the read-only `/nix/store`, and Gradle 9 rejects a project
  directory it cannot write to. `android/settings.gradle` therefore builds such Flutter
  plugins (`integration_test`) from a copy in `.dart_tool/readonly-plugins`. With a writable
  SDK it changes nothing.
- Google's SDK programs are built for generic Linux and do not start on plain NixOS. There
  (`/etc/NIXOS` exists) `make build-android` runs `flutter build apk` inside the flake's FHS
  environment `android-fhs`, without a Gradle daemon. `ANDROID_FHS=0` turns this off. Gradle
  or Flutter commands you run yourself do not get this environment.

## Targets

| Target | What it does |
|---|---|
| `build-macos`, `build-ios`, `build-linux` | configure the app (`build_app.sh`), fetch packages, `flutter build` (iOS without code signing). Linux also prepares the release bundle |
| `build-windows`, `build-android` | see [Windows](#windows) and [Android](#android) |
| `bootstrap`, `toolchain` | enter the Nix shell; show whether it is active, the pinned versions and tool paths |
| `clean` | `flutter clean`, Pods, `build/`, and `build`/`target` of the `flutter_lib` packages in `<checkout>/.pub-cache`. The running Nix shell keeps working |
| `clean-app`, `clean-native` | remove build output but keep the native libraries; remove only the native libraries |
| `sccache-setup`, `cache-stats` | opt-in sccache for the native builds; its statistics |

`make help` lists all targets.

## Variables

| Variable | Default | Meaning |
|---|---|---|
| `VERSION`, `BUILD_NUM` | required | app version and build number |
| `APP_NAME` | `stack_wallet` | `stack_wallet`, `stack_duo` or `campfire` |
| `PREBUILTS` | `0` on Apple Silicon and Linux in a Nix shell, else `1` | `0` builds the four dnix packages from source; `1` uses the verified prebuilts (`-d`) |
| `ANDROID_PREBUILTS` | `PREBUILTS` on x86_64 Linux in a Nix shell, else `1` | dnix mode for Android |
| `ANDROID_FHS` | `1` on NixOS, else `0` | `1` builds the APKs inside the flake's FHS environment |
| `CONFIRM` | `0` | `1` answers the wallet-data warning of `build_app.sh` |
| `FLUTTER` | from `PATH` | another Flutter binary |
| `ARGS` | empty | extra arguments for `bootstrap-xcode-download` (`-y`, `-d <path>`, `-c <cache dir>`) |
| `XCODE_VERSION` | the pin in `flake.nix` | Xcode version for `bootstrap-xcode-download` |
| `PUB_CACHE` | see [Reproducibility](#reproducibility) | pub cache of `build-linux` |
| `NIX_INSTALL_YES` | unset | `1` skips the question of `bootstrap-nix` |
| `SCCACHE_CARGO_CONFIG` | `~/.cargo/config.toml` | the file `sccache-setup` writes |

## Caches and benchmarks

Flutter runs the native builds with a filtered environment, so `RUSTC_WRAPPER` does not reach
them. `make sccache-setup` therefore writes `~/.cargo/config.toml` with a `rustc-wrapper` line
that points to `~/.cargo/stack-sccache/sccache`. That small script uses sccache when it is on
`PATH` and otherwise runs the compiler directly, so cargo keeps working outside the Nix shell.
If the config file exists, it is left alone and the target prints the line to add (and warns
about the line `rustc-wrapper = "sccache"`, which breaks cargo outside the Nix shell). Remove
the line, or the file, to turn it off. The
`bm/` scripts measure what each cache is worth: see [bm/README.md](../../bm/README.md).

If every native library is rebuilt on each run, the environment changed between runs (`PATH`
or a `NIX_*` variable). Build from the same shell.

On macOS the shell keeps its compiler wrappers and its `TMPDIR` in `.nix-shell/` of the
checkout (git ignores it). `make clean` leaves it alone; `git clean -fdx` deletes it, and the
running shell then fails until you leave and re-enter it. Nothing empties `.nix-shell/tmp`.
