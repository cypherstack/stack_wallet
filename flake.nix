{
  description = "Stack Wallet Build Environment";

  inputs = {
    # Pinned to a specific nixpkgs rev for reproducible Flutter/Rust toolchain
    # versions. To bump it, edit the rev below and run `nix flake lock`
    # (`--update-input` cannot move a rev-pinned URL), then re-test
    # `make build-macos` and `make build-linux`.
    nixpkgs.url = "github:NixOS/nixpkgs/5845f98838c97f955775009bea141c8e442b692c";
    flake-utils.url = "github:numtide/flake-utils";
  };

  outputs = { self, nixpkgs, flake-utils }:
    flake-utils.lib.eachSystem [ "aarch64-darwin" "x86_64-linux" "aarch64-linux" ] (system:
      let
        pkgs = import nixpkgs { inherit system; };
        lib = pkgs.lib;
        # flutter_test pins Dart packages to the SDK. Use the app's Flutter
        # major/minor line, with the patch release fixed by flake.lock.
        flutterSeries =
          let
            pubspec = builtins.readFile ./scripts/app_config/templates/pubspec.template.yaml;
            # Match the version constraint, skipping the separate flutter SDK dependency.
            parseLine = line:
              builtins.match " +flutter:[ \t]+[\"']?\\^([0-9]+)\\.([0-9]+)\\.[0-9]+[\"']?[[:space:]]*"
                (builtins.head (lib.splitString "#" line));
          in lib.findFirst (series: series != null) null (map parseLine (lib.splitString "\n" pubspec));
        flutterSdk = if flutterSeries == null then
          throw "Expected a Flutter constraint of the form ^x.y.z in pubspec.template.yaml"
        else
          pkgs.flutterPackages."v${lib.concatStringsSep "_" flutterSeries}"
            or (throw "Update the nixpkgs pin to provide Flutter ${lib.concatStringsSep "." flutterSeries}");
        # The versions this repository builds with. This is the only place they are
        # written down: the dev shell installs the Rust toolchains and exports all of
        # them as STACK_* variables, which the Makefile reads. Flutter and Go come from
        # the pinned nixpkgs above: `flutter --version` shows what the shell has.
        rustVersion = "1.99.1";        # Xelis and the other native-asset crates
        dnssecRustVersion = "1.90.0";  # OpenAlias/DNSSEC resolver, built from source in every app
        xcodeVersion = "27.0";         # dnix source builds need exactly this Xcode installed (side by side is fine)
        clangMajor = lib.versions.major pkgs.llvmPackages.clang.version;

        commonPackages = with pkgs; [
          flutterSdk
          go
          rustup
          sccache
          git
          nix
          cmake
          meson
          ninja
          pkg-config
          gnumake
          rsync
          protobuf
          (python3.withPackages (ps: with ps; [
            pip toml tomli jinja2 markdown markupsafe pygments typogrify
          ]))
        ];

        linuxPackages = lib.optionals pkgs.stdenv.hostPlatform.isLinux (with pkgs; [
          gtk3 glib openssl xz libgcrypt gobject-introspection
          llvmPackages.libclang
          llvmPackages.clang
          opencv
          sysprof
          libsysprof-capture
          # 0.18 is the first patchelf with --clear-execstack, which
          # prepare_release_bundle.py requires.
          patchelfUnstable
          binutils
          tpm2-tss
          ocl-icd
          opencl-headers
        ]);

        macPackages = lib.optionals pkgs.stdenv.hostPlatform.isDarwin (with pkgs; [
          cocoapods
          libiconv
          autoconf
          automake
          libtool
        ]);

      in
      {
        checks.dev-shell = self.devShells.${system}.default;

        # Google's Android SDK programs (NDK, CMake, Ninja, aapt2) are built for generic
        # Linux. NixOS has no loader at the usual path, so `make build-android` runs the
        # APK build inside this FHS environment there.
        packages = { flutter-sdk = flutterSdk; } // lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
          android-fhs = pkgs.buildFHSEnv {
            name = "stack-android-fhs";
            targetPkgs = p: with p; [ zlib stdenv.cc.cc.lib ncurses5 libxcrypt-legacy which ];
            runScript = "env";
          };
        };

        devShells.default = pkgs.mkShell {
          buildInputs = commonPackages ++ linuxPackages ++ macPackages;

          # Read by the Makefile (`make check-reqs`, `make toolchain`). STACK_DEV_SHELL tells it
          # that this is this flake's shell and not some other Nix shell.
          STACK_DEV_SHELL = "1";
          STACK_RUST_VERSION = rustVersion;
          STACK_DNSSEC_RUST_VERSION = dnssecRustVersion;
          STACK_XCODE_VERSION = xcodeVersion;

          shellHook = ''
            echo "==================================================="
            echo "Stack Wallet Dev-Environment activated!"
            echo "Target System: ${system}"
            echo "==================================================="

            # Resolve the repository root, not the directory the shell was
            # entered from; .nix-shell and the rustup override are per checkout.
            APP_ROOT="$(git rev-parse --show-toplevel 2>/dev/null || pwd)"
            if [ ! -f "$APP_ROOT/flake.nix" ]; then
              APP_ROOT="$PWD"
            fi
            export APP_PROJECT_ROOT_DIR="$APP_ROOT"
            if [ -d "$HOME/.cargo/bin" ]; then
              case ":$PATH:" in
                *":$HOME/.cargo/bin:"*) ;;
                *) export PATH="$PATH:$HOME/.cargo/bin" ;;
              esac
            fi

            # The standalone Dart in the Nix Flutter wrapper cannot find the Flutter SDK on its own,
            # so `dart run`/`dart pub` in a Flutter project fail ("Flutter users should use flutter pub").
            if command -v flutter >/dev/null 2>&1; then
              FLUTTER_BIN_DIR="$(cd "$(dirname "$(command -v flutter)")" && pwd -P)"
              export FLUTTER_ROOT="$(dirname "$FLUTTER_BIN_DIR")"
            else
              echo "[WARN] flutter not on PATH; FLUTTER_ROOT not set." >&2
            fi

            # ==========================================
             # RUST TOOLCHAIN AUTOMATION
             # Host Rust toolchain; native-assets crates select their own pinned toolchain.
             # ==========================================
             for v in ${rustVersion} ${dnssecRustVersion}; do
               if ! rustup toolchain list | grep -q "^$v"; then
                 echo "Initializing Rust $v (this happens only once)..."
                 rustup toolchain install --no-self-update "$v"
               fi
             done

             if [[ "${system}" == *"darwin"* ]]; then
               rustup target add aarch64-apple-darwin x86_64-apple-darwin aarch64-apple-ios aarch64-apple-ios-sim --toolchain ${rustVersion}
             fi

            # ==========================================
            # LINUX (NixOS) SPECIFICS
            # ==========================================
            ${lib.optionalString pkgs.stdenv.hostPlatform.isLinux ''
            # echo "🐧 Linux detected: Patching shebangs for NixOS..."
              # Flutter's Linux CMake build forces CC=clang/CXX=clang++. libclang
              # also puts the unwrapped clang first on PATH, which cannot find
              # the NixOS crt/libstdc++ paths; prefer the clang wrapper.
              # Unconditional: buildInputs always puts these somewhere on PATH,
              # so a membership test would never prepend them. Runs once per shell.
              export PATH="${pkgs.llvmPackages.clang}/bin:$PATH"
              # stdenv also provides patchelf 0.15; put 0.18 first.
              export PATH="${pkgs.patchelfUnstable}/bin:$PATH"
              export LIBCLANG_PATH="${pkgs.llvmPackages.libclang.lib}/lib"
              export BINDGEN_EXTRA_CLANG_ARGS="-isystem ${pkgs.llvmPackages.libclang.lib}/lib/clang/${clangMajor}/include"
              export PROTOC="${pkgs.protobuf}/bin/protoc"
              export SYSPROF_PC_DIR="${pkgs.libsysprof-capture}/lib/pkgconfig"
              # mkShell adds `-rpath $out/lib` and $out is <checkout>/outputs/out, so every
              # binary linked in this shell would carry the checkout path in its RUNPATH
              # (not reproducible, and a leak of the build directory). Nothing is installed
              # there, so drop it.
              if [ -n "''${out:-}" ]; then
                export NIX_LDFLAGS="$(printf '%s' "$NIX_LDFLAGS" | sed "s| *-rpath $out/lib||g")"
              fi
              # The shell also passes -frandom-seed=<part of its own store path> to the C
              # compiler. `nix develop` computes that path, so it can differ between Nix
              # versions, and it ends up in the compiled libraries. Use a constant.
              export NIX_CFLAGS_COMPILE="$(printf '%s' "''${NIX_CFLAGS_COMPILE:-}" | sed -E 's/-frandom-seed=[a-z0-9]+/-frandom-seed=stackwallet/g')"
            ''}

            # ==========================================
            # MACOS XCODE SANDBOX ESCAPE
            # ==========================================
            ${lib.optionalString pkgs.stdenv.hostPlatform.isDarwin ''
              # Nix supplies the host tools, never Apple's compiler or SDK.
              # Flutter, CocoaPods and Xcode use the toolchain selected by
              # xcode-select. Do not export SDKROOT here: it makes an iOS build
              # compile against the macOS SDK.
              SELECTED_DEVELOPER="$(env -u DEVELOPER_DIR xcode-select -p 2>/dev/null || true)"
              case "$SELECTED_DEVELOPER" in
                *.app/Contents/Developer) ;;
                *)
                  echo "[WARN] No full Xcode selected. Install Xcode, then run: sudo xcode-select -s /Applications/Xcode.app/Contents/Developer"
                  ;;
              esac
              # dnix source builds need exactly Xcode ${xcodeVersion} installed; it need not be selected.
              dnix_xcode_found=0
              for app in /Applications/Xcode*.app; do
                [ -x "$app/Contents/Developer/usr/bin/xcodebuild" ] || continue
                [ "$(DEVELOPER_DIR="$app/Contents/Developer" xcodebuild -version 2>/dev/null | sed -n 's/^Xcode \([0-9.]*\).*/\1/p' | head -n1)" = "${xcodeVersion}" ] && dnix_xcode_found=1
              done
              [ "$dnix_xcode_found" = 1 ] || echo "[WARN] Xcode ${xcodeVersion} not found in /Applications; dnix source builds (PREBUILTS=0) need it: make bootstrap-xcode-download XCODE_VERSION=${xcodeVersion}"
              # nixpkgs' Darwin stdenv exports its vendored apple-sdk here
              # before this hook runs; clear it so xcrun and xcodebuild use the
              # live xcode-select. A per-command DEVELOPER_DIR=... still works.
              unset DEVELOPER_DIR
              # Leave the SDK choice to Xcode per build.
              unset SDKROOT
              export MACOSX_DEPLOYMENT_TARGET="12.0"

              # Force Apple's tools even though the Nix shell puts its own
              # clang and binutils first on PATH.
              export CC=/usr/bin/clang
              export CXX=/usr/bin/clang++
              unset LD
              export AR=/usr/bin/ar
              export AS=/usr/bin/as
              export NM=/usr/bin/nm
              export RANLIB=/usr/bin/ranlib
              export STRIP=/usr/bin/strip

              SDK_PATH="$(/usr/bin/xcrun --sdk macosx --show-sdk-path 2>/dev/null || true)"
              if [ -n "$SDK_PATH" ]; then
                if [ -n "$BINDGEN_EXTRA_CLANG_ARGS" ]; then
                  export BINDGEN_EXTRA_CLANG_ARGS="-isysroot $SDK_PATH $BINDGEN_EXTRA_CLANG_ARGS"
                else
                  export BINDGEN_EXTRA_CLANG_ARGS="-isysroot $SDK_PATH"
                fi
              fi
              export PROTOC="${pkgs.protobuf}/bin/protoc"

              # Stable, per-checkout directories instead of a fresh mktemp dir on every entry: a
              # random path forces the hooks to rebuild the native libraries. They belong to the
              # running shell, so they must not be inside .dart_tool or build/: `flutter clean`
              # deletes those, and the compiler then fails ("unable to make temporary file").
              NIX_BIN="$APP_ROOT/.nix-shell/bin"
              mkdir -p "$NIX_BIN"
              # Stable TMPDIR for the wrappers; keeps extracted build scratch
              # under the checkout so it is not orphaned in /tmp.
              export TMPDIR="$APP_ROOT/.nix-shell/tmp"
              mkdir -p "$TMPDIR"

              # Symlinks for the system compilers. Recreated every entry; the
              # directory itself is never removed.
              ln -sf /usr/bin/clang "$NIX_BIN/cc"
              ln -sf /usr/bin/clang++ "$NIX_BIN/c++"
              ln -sf /usr/bin/clang "$NIX_BIN/clang"
              ln -sf /usr/bin/clang++ "$NIX_BIN/clang++"

              # SMART LIPO & XCRUN WRAPPER
              # lipo wrapper: a build-tree copy of FlutterMacOS.framework may
              # need to be made writable. Never touch the Nix store path.
              rm -f "$NIX_BIN/lipo" "$NIX_BIN/xcrun"

              # The checkout path is written into the wrapper: APP_ROOT is not exported, and with
              # it empty the pattern below would match every path, the Flutter SDK included.
              {
                printf '#!/bin/bash\nAPP_ROOT=%q\n' "$APP_ROOT"
                cat <<'LIPO_EOF'
for arg in "$@"; do
    if [[ "$arg" == *"FlutterMacOS.framework"* ]]; then
        framework="''${arg%%FlutterMacOS.framework*}FlutterMacOS.framework"
        case "$framework" in
          *..*) ;;
          "$APP_ROOT"/*|"''${TMPDIR:-/tmp}"/*) chmod -R u+w "$framework" 2>/dev/null || true ;;
          *) ;;
        esac
    fi
done
exec /usr/bin/lipo "$@"
LIPO_EOF
              } > "$NIX_BIN/lipo"
              chmod +x "$NIX_BIN/lipo"

              # xcrun wrapper: `xcrun -f lipo` must resolve to the wrapper above.
              # Everything else passes straight through, so an iOS build keeps
              # its deployment target and SDK.
              # (The path goes in with %q, like above: a quote or $ in it must not reach the script.)
              {
                printf '#!/bin/bash\nNIX_BIN=%q\n' "$NIX_BIN"
                cat <<'XCRUN_EOF'
case "$1" in
  -f|--find)
    if [ "$2" = "lipo" ]; then
      echo "$NIX_BIN/lipo"
      exit 0
    fi
    ;;
  lipo)
    shift
    exec "$NIX_BIN/lipo" "$@"
    ;;
esac
exec /usr/bin/xcrun "$@"
XCRUN_EOF
              } > "$NIX_BIN/xcrun"
              chmod +x "$NIX_BIN/xcrun"

              if [ -x "$NIX_BIN/lipo" ] && [ -x "$NIX_BIN/xcrun" ]; then
                case ":$PATH:" in
                  *":$NIX_BIN:"*) ;;
                  *) export PATH="$NIX_BIN:$PATH" ;;
                esac
              else
                echo "[WARN] Apple tool wrappers are incomplete; using the Nix tools." >&2
              fi
            ''}

          '';
        };
      }
    );
}
