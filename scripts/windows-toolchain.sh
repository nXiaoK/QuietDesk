#!/bin/bash
# Sourced by the Windows build scripts: puts a pinned llvm-mingw cross toolchain on PATH, downloading and
# verifying it on first use, and points Cargo at it for the x86_64 and aarch64 Windows targets.
toolchain_release=20261104
toolchain_archive="llvm-mingw-$toolchain_release-ucrt-macos-universal.tar.xz"
toolchain_sha256=66cbd5178c4a71b0d473e68ede172f8eb7d15d023e67f39201d0a69e21f6bf3c
toolchain_root="${QUIETDESK_WINDOWS_TOOLCHAIN_DIR:-$PWD/work/toolchains}"
toolchain_directory="$toolchain_root/${toolchain_archive%.tar.xz}"
if [[ "$(uname -s)" != Darwin ]]; then
    echo "The pinned cross toolchain is the macOS build of llvm-mingw; on Windows build with cargo directly." >&2
    exit 1
fi
if [[ ! -x "$toolchain_directory/bin/x86_64-w64-mingw32-clang" || ! -x "$toolchain_directory/bin/aarch64-w64-mingw32-clang" ]]; then
    mkdir -p "$toolchain_root"
    curl -sSL --fail -o "$toolchain_root/$toolchain_archive.part" \
        "https://github.com/mstorsjo/llvm-mingw/releases/download/$toolchain_release/$toolchain_archive"
    echo "$toolchain_sha256  $toolchain_root/$toolchain_archive.part" | shasum -a 256 -c - >/dev/null
    mv "$toolchain_root/$toolchain_archive.part" "$toolchain_root/$toolchain_archive"
    tar -xJf "$toolchain_root/$toolchain_archive" -C "$toolchain_root"
fi
cmake_bin="$(bash scripts/windows-cmake.sh)" || return 1
export PATH="$toolchain_directory/bin:$cmake_bin:$PATH"
export CARGO_TARGET_X86_64_PC_WINDOWS_GNULLVM_LINKER=x86_64-w64-mingw32-clang
export CC_x86_64_pc_windows_gnullvm=x86_64-w64-mingw32-clang
export CXX_x86_64_pc_windows_gnullvm=x86_64-w64-mingw32-clang++
export AR_x86_64_pc_windows_gnullvm=x86_64-w64-mingw32-llvm-ar
export RANLIB_x86_64_pc_windows_gnullvm=x86_64-w64-mingw32-llvm-ranlib
# embed-resource passes the UTF-8 input code page to llvm-rc for app.rc.
export RC_x86_64_pc_windows_gnullvm="$toolchain_directory/bin/llvm-rc"
export CARGO_TARGET_AARCH64_PC_WINDOWS_GNULLVM_LINKER=aarch64-w64-mingw32-clang
export CC_aarch64_pc_windows_gnullvm=aarch64-w64-mingw32-clang
export CXX_aarch64_pc_windows_gnullvm=aarch64-w64-mingw32-clang++
export AR_aarch64_pc_windows_gnullvm=aarch64-w64-mingw32-llvm-ar
export RANLIB_aarch64_pc_windows_gnullvm=aarch64-w64-mingw32-llvm-ranlib
export RC_aarch64_pc_windows_gnullvm="$toolchain_directory/bin/llvm-rc"
# libopus 1.6.1 guards NEON prototype declarations behind OPUS_ARM_MAY_HAVE_NEON_INTR even when OPUS_PRESUME_NEON is on without RTCD.
export CFLAGS_aarch64_pc_windows_gnullvm="-DOPUS_ARM_MAY_HAVE_NEON_INTR -DOPUS_ARM_MAY_HAVE_NEON"
export CARGO_TARGET_DIR="${QUIETDESK_WINDOWS_TARGET_DIR:-$PWD/work/windows-build/target}"
mkdir -p "$CARGO_TARGET_DIR"
rust_channel="$(sed -n 's/^channel = "\(.*\)"/\1/p' windows/rust-toolchain.toml)"
rust_compiler="$(rustup which --toolchain "$rust_channel" rustc)" || return 1
export PATH="${rust_compiler%/*}:$PATH"
rustc --version
cargo --version
installed_targets="$(rustup target list --installed --toolchain "$rust_channel" 2>/dev/null || true)"
for rust_target in x86_64-pc-windows-gnullvm aarch64-pc-windows-gnullvm; do
    if ! grep -qx "$rust_target" <<< "$installed_targets"; then
        rustup target add --toolchain "$rust_channel" "$rust_target" >/dev/null 2>&1
    fi
done
if [[ "${QUIETDESK_SKIP_ARM64_OPENSSL:-0}" != "1" ]]; then
    openssl_arm64_dir="$(bash scripts/windows-openssl.sh arm64)" || return 1
    export AARCH64_PC_WINDOWS_GNULLVM_OPENSSL_NO_VENDOR=1
    export AARCH64_PC_WINDOWS_GNULLVM_OPENSSL_STATIC=1
    export AARCH64_PC_WINDOWS_GNULLVM_OPENSSL_DIR="$openssl_arm64_dir"
fi

# llvm-mingw's precompiled ARM64 libunwind embeds its producer's GitHub
# runner path in an assertion. Compiler prefix maps cannot reach that string.
# Remap only that filename in a private linker input, preserving COFF offsets.
quietdesk_windows_arm64_unwind() {
    python3 - "$toolchain_directory/aarch64-w64-mingw32/lib/libunwind.a" "$1" "$toolchain_release" <<'PY'
import pathlib, sys, tempfile
source, directory = map(pathlib.Path, sys.argv[1:3])
filename = b"llvm-project/libunwind/src/Registers.hpp\0"
original = b"/Users/runner/work/llvm-mingw/llvm-mingw/" + filename
mapped = f"/build/quietdesk/lib/llvm-mingw-{sys.argv[3]}/".encode() + filename
if len(original) != len(mapped):
    raise SystemExit("Invalid libunwind path mapping length")
data = source.read_bytes().replace(original, mapped)
directory.mkdir(parents=True, exist_ok=True)
target = directory / source.name
if not target.exists() or target.read_bytes() != data:
    with tempfile.NamedTemporaryFile(dir=directory, delete=False) as temp:
        temp.write(data)
    pathlib.Path(temp.name).replace(target)
PY
}

# Absolute paths from file!(), libopus assertions and OpenSSL configuration
# would otherwise disclose the build account in stripped Windows binaries.
quietdesk_windows_release_paths() {
    local arch="$1" rust_flags="" c_flags="" root
    for root in "$HOME" "${CARGO_HOME:-$HOME/.cargo}"; do
        [[ -n "$root" && "$root" != / ]] || continue
        rust_flags+=" --remap-path-prefix=$root=/build/quietdesk"
        c_flags+=" -ffile-prefix-map=$root=/build/quietdesk"
    done
    export CARGO_TARGET_X86_64_PC_WINDOWS_GNULLVM_RUSTFLAGS="${CARGO_TARGET_X86_64_PC_WINDOWS_GNULLVM_RUSTFLAGS:-}$rust_flags"
    export CARGO_TARGET_AARCH64_PC_WINDOWS_GNULLVM_RUSTFLAGS="${CARGO_TARGET_AARCH64_PC_WINDOWS_GNULLVM_RUSTFLAGS:-}$rust_flags"
    if [[ "$arch" != x64 ]]; then
        local unwind_dir="$CARGO_TARGET_DIR/quietdesk-arm64-unwind-$toolchain_release"
        quietdesk_windows_arm64_unwind "$unwind_dir" || return 1
        export CARGO_TARGET_AARCH64_PC_WINDOWS_GNULLVM_RUSTFLAGS+=" -Lnative=$unwind_dir"
    fi
    export TARGET_CFLAGS="${TARGET_CFLAGS:-}$c_flags"
    export TARGET_CXXFLAGS="${TARGET_CXXFLAGS:-}$c_flags"
    if [[ "$arch" != arm64 && -z "${X86_64_PC_WINDOWS_GNULLVM_OPENSSL_DIR:-}" ]]; then
        local openssl_x64_dir
        openssl_x64_dir="$(bash scripts/windows-openssl.sh x64)" || return 1
        export X86_64_PC_WINDOWS_GNULLVM_OPENSSL_NO_VENDOR=1
        export X86_64_PC_WINDOWS_GNULLVM_OPENSSL_STATIC=1
        export X86_64_PC_WINDOWS_GNULLVM_OPENSSL_DIR="$openssl_x64_dir"
    fi
}

quietdesk_verify_windows_paths() {
    python3 - "$@" <<'PY'
import os, pathlib, sys
roots = {pathlib.Path.home(), pathlib.Path.cwd(), pathlib.Path("/Users/runner")}
if os.environ.get("CARGO_HOME"):
    roots.add(pathlib.Path(os.environ["CARGO_HOME"]).resolve())
for name in sys.argv[1:]:
    data = pathlib.Path(name).read_bytes()
    for root in roots:
        if root.parent != root and any((str(root) + "/").encode(codec) in data for codec in ("utf-8", "utf-16le")):
            raise SystemExit(f"{pathlib.Path(name).name}: contains a local build path")
PY
}
