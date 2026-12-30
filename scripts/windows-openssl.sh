#!/bin/bash
# Build the Cargo-locked static OpenSSL without baking the build user's home
# directory into configuration, engine and module paths in the Windows PE.
set -euo pipefail

cd "$(dirname "$0")/.."

case "${1:-}" in
    x64)
        cpu=x86_64
        platform=mingw64
        # Match openssl-src's Windows configuration with the legacy feature.
        options=('--openssldir=SYS$MANAGER:[OPENSSL]')
        ;;
    arm64)
        cpu=aarch64
        platform=mingwarm64
        options=(no-dso no-legacy)
        ;;
    *) echo "Usage: $0 x64|arm64" >&2; exit 2 ;;
esac

read -r openssl_version openssl_source_dir < <(
    {
        cargo metadata --manifest-path windows/Cargo.toml --format-version 1 --locked --offline --filter-platform "$cpu-pc-windows-gnullvm" 2>/dev/null \
        || cargo metadata --manifest-path windows/Cargo.toml --format-version 1 --locked --filter-platform "$cpu-pc-windows-gnullvm"
    } | python3 -c '
import json, pathlib, sys
meta = json.load(sys.stdin)
pkg = next(p for p in meta["packages"] if p["name"] == "openssl-src")
src = pathlib.Path(pkg["manifest_path"]).resolve().parent / "openssl"
if not (src / "Configure").is_file():
    raise SystemExit(f"Bundled OpenSSL source not found at {src}")
print(pkg["version"], src)
'
)

build_root="${QUIETDESK_WINDOWS_TARGET_DIR:-$PWD/work/windows-build/target}"
prefix="$(cd "$(dirname "$build_root")" 2>/dev/null && pwd -P || echo "$(dirname "$build_root")")/openssl-$platform-staged-$openssl_version"
if [[ -f "$prefix/lib/libssl.a" && -f "$prefix/lib/libcrypto.a" && -f "$prefix/include/openssl/ssl.h" ]]; then
    echo "$prefix"
    exit 0
fi

mkdir -p "$(dirname "$prefix")"
staging="$(mktemp -d "$(dirname "$prefix")/.openssl-$platform.XXXXXX")"
trap 'rm -rf "$staging"' EXIT

cp -R "$openssl_source_dir" "$staging/src"
jobs="$(sysctl -n hw.ncpu 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)"
# Configure needs an absolute prefix. Only DESTDIR is used for local writes.
virtual_prefix="/QuietDesk-Windows/Build-$(uuidgen)/static"
(
    cd "$staging/src"
    CC="$cpu-w64-mingw32-clang" \
    CXX="$cpu-w64-mingw32-clang++" \
    AR="$cpu-w64-mingw32-llvm-ar" \
    RANLIB="$cpu-w64-mingw32-llvm-ranlib" \
    RC="$cpu-w64-mingw32-windres" \
    WINDRES="$cpu-w64-mingw32-windres" \
    perl ./Configure "$platform" "${options[@]}" \
        no-shared no-module no-tests no-comp no-zlib no-zlib-dynamic \
        no-ssl3 no-md2 no-rc5 no-weak-ssl-ciphers \
        no-camellia no-idea no-seed no-capieng no-apps no-docs \
        --libdir=lib "--prefix=$virtual_prefix" >/dev/null
    make -j"$jobs" build_libs >/dev/null
    make install_dev DESTDIR="$staging/root" >/dev/null
)

install="$staging/root$virtual_prefix"
test -f "$install/lib/libssl.a"
test -f "$install/lib/libcrypto.a"
test -f "$install/include/openssl/ssl.h"
if [[ ! -d "$prefix" ]]; then
    mv "$install" "$prefix"
fi
test -f "$prefix/lib/libssl.a"
test -f "$prefix/lib/libcrypto.a"
test -f "$prefix/include/openssl/ssl.h"
echo "$prefix"
