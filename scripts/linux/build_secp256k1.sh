#!/usr/bin/env bash
set -e

mkdir -p build
cd build

if [ ! -d "secp256k1" ]; then
    git clone https://github.com/bitcoin-core/secp256k1
fi

cd secp256k1
git checkout 68b55209f1ba3e6c0417789598f5f75649e9c14c
git reset --hard

rm -rf build
mkdir -p build
cd build
cmake .. -DSECP256K1_ENABLE_MODULE_RECOVERY=ON
cmake --build .

SECP_SO="$(find lib -maxdepth 1 -type f -name 'libsecp256k1.so*' | sort | head -n1)"
if [ -z "$SECP_SO" ]; then
    echo "[ERROR] libsecp256k1 shared library not found after build."
    exit 1
fi

# Not what the app bundle ships: only build/libsecp256k1.so, which the Linux tests and
# docs/building/linux.md use.
mkdir -p ../../../../../build
cp "$SECP_SO" ../../../../../build/libsecp256k1.so

# The app ships the secp256k1 that coinlib_flutter builds itself, from the commit pinned in its
# CMakeLists.txt. coinlib expects that library in <build>/secp256k1/lib, but CMake from the Nix
# shell installs into lib64 instead (seen on NixOS and Ubuntu 24.04; lib64 is also CMake's
# default on distributions that are not Debian based, such as Fedora), and the build then fails
# with "file INSTALL cannot find .../secp256k1/lib/libsecp256k1.so". So lib points to lib64;
# where CMake installs into lib, the files simply arrive through that link.
# Never put the library built above into this place: it is another version.
# Match Flutter's architecture directory name (x64, arm64).
case "$(uname -m)" in
    x86_64|x64) FLUTTER_ARCH=x64 ;;
    aarch64|arm64) FLUTTER_ARCH=arm64 ;;
    *) FLUTTER_ARCH="$(uname -m)" ;;
esac
for mode in debug profile release; do
    prefix="../../../../../build/linux/${FLUTTER_ARCH}/${mode}/secp256k1"
    # Earlier versions of this script put their own copy into a real lib directory. It is that
    # copy, and not coinlib's own install, when lib64 exists next to it or when it has neither
    # the pkgconfig nor the cmake files that an install of secp256k1 brings.
    if [ -d "$prefix/lib" ] && [ ! -L "$prefix/lib" ]; then
        if [ -d "$prefix/lib64" ] || { [ ! -d "$prefix/lib/pkgconfig" ] && [ ! -d "$prefix/lib/cmake" ]; }; then
            rm -rf "$prefix/lib"
        fi
    fi
    if [ ! -e "$prefix/lib" ] && [ ! -L "$prefix/lib" ]; then
        mkdir -p "$prefix/lib64"
        ln -s lib64 "$prefix/lib"
    fi
done
