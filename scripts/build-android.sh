#!/bin/bash
# Cross-compiles the Rust JNI core (arm64-v8a & x86_64) and packages/signs QuietDesk Android APKs
# using the local Android SDK build-tools (aapt2, javac, d8, zipalign 16KB, apksigner) with zero Maven dependencies.
# Usage: ./scripts/build-android.sh [all|arm64|x86_64]
verify_apk_signature() {
    local signer_tool="$1" apk="$2" expected="$3" verification actual
    verification="$("$signer_tool" verify --print-certs "$apk")" || return 1
    [[ -n "$expected" ]] || return 0

    # Build Tools 37 prefixes the signing scheme (e.g. "V3.0 Signer:").
    actual="$(awk '/^(Signer #[0-9]+|V[0-9]+(\.[0-9]+)? Signer:) certificate SHA-256 digest: [[:xdigit:]]+$/ {
        print tolower($NF)
    }' <<< "$verification")"
    if [[ "$actual" != "$expected" ]]; then
        echo "APK 签名证书 SHA-256 指纹与配置不匹配：$(basename "$apk")" >&2
        return 1
    fi
}

write_unsigned_apk() {
    python3 - "$@" <<'PY_APK'
from pathlib import Path
from shutil import copyfile
import sys
from zipfile import ZIP_DEFLATED, ZipFile

base, output, dex, tailnet_dir, variant, *native_inputs = sys.argv[1:]
copyfile(base, output)
with ZipFile(output, "a", compression=ZIP_DEFLATED) as apk:
    apk.write(dex, "classes.dex")
    licenses = ("LICENSE", "Resources/Tailnet-Licenses.txt", "windows/licenses/THIRD-PARTY-OPUS.txt")
    apk.writestr("META-INF/LICENSE.txt", b"".join(Path(path).read_bytes() for path in licenses))
    for abi, jni in zip(native_inputs[::2], native_inputs[1::2]):
        if variant == "universal" or variant == abi:
            # Android extracts these libraries on install. Stream them compressed for the 64 MiB updater limit.
            for lib in (Path(jni), Path(tailnet_dir) / abi / "libquietdesk_tailnet.so"):
                apk.write(lib, f"lib/{abi}/{lib.name}", compresslevel=9)
PY_APK
}

[[ "${BASH_SOURCE[0]}" == "$0" ]] || return 0
set -euo pipefail
cd "$(dirname "$0")/.."

python3 scripts/check-wire-registry.py

arch_mode="${1:-all}"
if [[ "$arch_mode" != "all" && "$arch_mode" != "arm64" && "$arch_mode" != "x86_64" ]]; then
    echo "用法: ./scripts/build-android.sh [all|arm64|x86_64]" >&2
    exit 1
fi

source scripts/android-toolchain.sh

version="${QUIETDESK_VERSION:-$(python3 scripts/version.py current | sed -n '1p')}"
build_num="${QUIETDESK_BUILD_NUMBER:-$(python3 scripts/version.py current | sed -n '2p')}"
work_root="${QUIETDESK_ANDROID_WORK_DIR:-$PWD/work/android-apk}"
output="${QUIETDESK_ANDROID_DIST_DIR:-$PWD/outputs/android}"
mkdir -p "$work_root" "$output"

# Use explicitly selected Android SDK packages when provided, otherwise discover the latest installed tools.
if [[ -n "${QUIETDESK_ANDROID_PLATFORM:-}" ]]; then
    platform_jar="$ANDROID_HOME/platforms/$QUIETDESK_ANDROID_PLATFORM/android.jar"
else
    platform_jar="$(ls -1d "$ANDROID_HOME"/platforms/android-*/android.jar 2>/dev/null | sort -V | tail -n 1 || true)"
fi
if [[ -n "${QUIETDESK_ANDROID_BUILD_TOOLS:-}" ]]; then
    build_tools="$ANDROID_HOME/build-tools/$QUIETDESK_ANDROID_BUILD_TOOLS"
else
    build_tools="$(ls -1d "$ANDROID_HOME"/build-tools/* 2>/dev/null | sort -V | tail -n 1 || true)"
fi
if [[ ! -f "$platform_jar" || ! -d "$build_tools" ]]; then
    echo "未找到 Android SDK platforms 或 build-tools（检查 ANDROID_HOME=$ANDROID_HOME 与 SDK 版本配置）" >&2
    exit 1
fi

expected_signer="$(printf '%s' "${QUIETDESK_ANDROID_SIGNING_CERT_SHA256:-}" | tr -d ':' | tr '[:upper:]' '[:lower:]')"
if [[ -n "${QUIETDESK_ANDROID_SIGNING_CERT_SHA256:-}" && ! "$expected_signer" =~ ^[0-9a-f]{64}$ ]]; then
    echo "QUIETDESK_ANDROID_SIGNING_CERT_SHA256 必须是 64 位十六进制 SHA-256 指纹" >&2
    exit 1
fi

aapt2="$build_tools/aapt2"
d8="$build_tools/d8"
zipalign="$build_tools/zipalign"
apksigner="$build_tools/apksigner"

if [[ "$arch_mode" == "all" ]]; then
    targets=(arm64 x86_64)
else
    targets=("$arch_mode")
fi

# 1. Cross-compile embedded Tailscale (`libquietdesk_tailnet.so`) and Rust JNI (`libquietdesk_mobile_jni.so`)
#    with 16 KB ELF max-page-size alignment.
QUIETDESK_ANDROID_WORK_DIR="$work_root" ./scripts/build-tailnet-mobile.sh android "$arch_mode"

native_inputs=()
for arch in "${targets[@]}"; do
    case "$arch" in
        arm64)
            rust_triple="aarch64-linux-android"
            abi="arm64-v8a"
            ;;
        x86_64)
            rust_triple="x86_64-linux-android"
            abi="x86_64"
            ;;
    esac
    (cd windows && cargo build --locked --release --target "$rust_triple" -p quietdesk-mobile-jni)
    so_path="$CARGO_TARGET_DIR/$rust_triple/release/libquietdesk_mobile_jni.so"
    "$ANDROID_NDK_HOME/toolchains/llvm/prebuilt/darwin-x86_64/bin/llvm-strip" --strip-unneeded "$so_path"
    native_inputs+=("$abi" "$so_path")
done

# 2. Compile Android resources, Java sources, and DEX bytecode.
res_stage="$work_root/res-compiled"
gen_src="$work_root/gen"
classes_dir="$work_root/classes"
dex_dir="$work_root/dex"
rm -rf "$res_stage" "$gen_src" "$classes_dir" "$dex_dir"
mkdir -p "$res_stage" "$gen_src" "$classes_dir" "$dex_dir"

"$aapt2" compile --dir android/app/src/main/res -o "$res_stage/resources.zip"
manifest_options=(--manifest android/app/src/main/AndroidManifest.xml)
if [[ -n "${QUIETDESK_ANDROID_APPLICATION_ID:-}" ]]; then
    if [[ ! "$QUIETDESK_ANDROID_APPLICATION_ID" =~ ^[a-z][a-z0-9_]*(\.[a-z][a-z0-9_]*)+$ ]]; then
        echo "Android 应用 ID 格式无效" >&2
        exit 1
    fi
    manifest_options+=(--rename-manifest-package "$QUIETDESK_ANDROID_APPLICATION_ID")
fi
"$aapt2" link \
    -I "$platform_jar" \
    "${manifest_options[@]}" \
    --min-sdk-version 29 \
    --target-sdk-version 35 \
    --version-code "$build_num" \
    --version-name "$version" \
    --java "$gen_src" \
    -o "$work_root/base-resources.apk" \
    "$res_stage/resources.zip"

python3 - "$gen_src" "${QUIETDESK_ACCOUNT_SERVER:-}" <<'PY_CONFIG'
from pathlib import Path
import json
import sys
from urllib.parse import urlsplit

origin = sys.argv[2]
if origin:
    url = urlsplit(origin)
    if (url.scheme != "https" or not url.hostname or url.username is not None or
            url.path or "?" in origin or "#" in origin):
        raise SystemExit("默认账号服务器必须是 HTTPS 源地址")
package = Path(sys.argv[1]) / "local/quietdesk/mobile/account"
package.mkdir(parents=True, exist_ok=True)
value = json.dumps(origin, ensure_ascii=True)
(package / "AccountBuildConfig.java").write_text(
    "package local.quietdesk.mobile.account;\n"
    "final class AccountBuildConfig {\n"
    f"    static final String DEFAULT_SERVER = {value};\n"
    "}\n", encoding="utf-8")
PY_CONFIG

java_sources=()
while IFS= read -r -d '' file; do
    java_sources+=("$file")
done < <(find android/app/src/main/java "$gen_src" -name "*.java" -print0)

javac --release 17 -encoding UTF-8 -classpath "$platform_jar" -d "$classes_dir" "${java_sources[@]}"

class_files=()
while IFS= read -r -d '' file; do
    class_files+=("$file")
done < <(find "$classes_dir" -name "*.class" -print0)

"$d8" --min-api 29 --lib "$platform_jar" --output "$dex_dir" "${class_files[@]}"

# 3. Prepare signing material: external user keystore when configured, otherwise isolated local build keystore in work/.
keystore_path="${QUIETDESK_ANDROID_KEYSTORE:-$work_root/local-build-debug.keystore}"
keystore_pass="${QUIETDESK_ANDROID_KEYSTORE_PASS:-quietdesk-local-dev}"
key_alias="${QUIETDESK_ANDROID_KEY_ALIAS:-quietdesk}"
if [[ -z "${QUIETDESK_ANDROID_KEYSTORE:-}" && ! -f "$keystore_path" ]]; then
    QUIETDESK_ANDROID_KEYSTORE_PASS="$keystore_pass" keytool -genkeypair \
        -keystore "$keystore_path" \
        -storepass:env QUIETDESK_ANDROID_KEYSTORE_PASS \
        -keypass:env QUIETDESK_ANDROID_KEYSTORE_PASS \
        -alias "$key_alias" \
        -keyalg RSA \
        -keysize 2048 \
        -validity 10000 \
        -dname "CN=QuietDesk Local Build, O=QuietDesk" >/dev/null 2>&1
fi

signed_stage="$(mktemp -d "$output/.signed-apks.XXXXXX")"
trap 'rm -rf "$signed_stage"' EXIT
package_work="$(mktemp -d "$work_root/apk-work.XXXXXX")"
trap 'rm -rf "$signed_stage" "$package_work"' EXIT

package_apk() {
    local variant_name="$1"
    local raw_apk="$package_work/unsigned.apk"
    local aligned_apk="$package_work/aligned.apk"
    local final_apk="$signed_stage/QuietDesk-$version-Android-$variant_name.apk"

    write_unsigned_apk "$work_root/base-resources.apk" "$raw_apk" "$dex_dir/classes.dex" \
        "$work_root/tailnet-libs" "$variant_name" "${native_inputs[@]}"
    "$zipalign" -P 16 -f 4 "$raw_apk" "$aligned_apk"
    rm -f "$raw_apk"
    QUIETDESK_ANDROID_KEYSTORE_PASS="$keystore_pass" "$apksigner" sign \
        --ks "$keystore_path" \
        --ks-key-alias "$key_alias" \
        --ks-pass env:QUIETDESK_ANDROID_KEYSTORE_PASS \
        --v1-signing-enabled true \
        --v2-signing-enabled true \
        --v3-signing-enabled true \
        --out "$final_apk" \
        "$aligned_apk"
    rm -f "$aligned_apk"
    "$zipalign" -c -P 16 4 "$final_apk"
    verify_apk_signature "$apksigner" "$final_apk" "$expected_signer"
}

if [[ "$arch_mode" == "all" ]]; then
    package_apk "arm64-v8a"
    package_apk "universal"
elif [[ "$arch_mode" == "arm64" ]]; then
    package_apk "arm64-v8a"
else
    package_apk "x86_64"
fi
for apk in "$signed_stage"/*.apk; do
    name="${apk##*/}"
    if [[ -f "$apk.idsig" ]]; then
        mv -f "$apk.idsig" "$output/$name.idsig"
    else
        rm -f "$output/$name.idsig"
    fi
    mv -f "$apk" "$output/$name"
done

(
    cd "$output"
    shopt -s nullglob
    apks=(QuietDesk-"$version"-Android-*.apk)
    shasum -a 256 "${apks[@]}" | tee "SHA256SUMS-$version-Android.txt"
)

if [[ "$arch_mode" == "all" && -n "${QUIETDESK_UPDATE_SIGNING_KEY:-}" ]]; then
    repo="${QUIETDESK_REPOSITORY:-nXiaoK/QuietDesk}"
    rev="$(git rev-parse HEAD 2>/dev/null || true)"
    tool_scratch="$work_root/update-tool"
    mkdir -p "$tool_scratch/ModuleCache"
    CLANG_MODULE_CACHE_PATH="$tool_scratch/ModuleCache" \
    SWIFTPM_MODULECACHE_OVERRIDE="$tool_scratch/ModuleCache" \
        swift run --scratch-path "$tool_scratch" --disable-sandbox QuietDeskUpdateTool sign-android \
        --version "$version" \
        --build "$build_num" \
        --revision "$rev" \
        --tag "v$version" \
        --repository "$repo" \
        --arm64-apk "$output/QuietDesk-$version-Android-arm64-v8a.apk" \
        --universal-apk "$output/QuietDesk-$version-Android-universal.apk" \
        --out "$output/QuietDesk-android-update.json"
    CLANG_MODULE_CACHE_PATH="$tool_scratch/ModuleCache" \
    SWIFTPM_MODULECACHE_OVERRIDE="$tool_scratch/ModuleCache" \
        swift run --scratch-path "$tool_scratch" --disable-sandbox QuietDeskUpdateTool verify-android \
        --version "$version" \
        --build "$build_num" \
        --revision "$rev" \
        --repository "$repo" \
        --arm64-apk "$output/QuietDesk-$version-Android-arm64-v8a.apk" \
        --universal-apk "$output/QuietDesk-$version-Android-universal.apk" \
        --manifest "$output/QuietDesk-android-update.json"
fi
