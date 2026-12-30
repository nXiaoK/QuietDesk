#!/bin/bash
set -euo pipefail
umask 077
pairing_code="${QUIETDESK_LAN_CHECK_CODE:-}"
unset QUIETDESK_LAN_CHECK_CODE
root="${QUIETDESK_CHECK_BUILD_DIR:-$(dirname "$0")/../work/windows-lan-viewer-checks}"
mkdir -p "$root"
root="$(cd "$root" && pwd -P)"
caller="$PWD"
cd "$(dirname "$0")/.."
check=WindowsLanViewerChecks
binary="$root/$check"
export CLANG_MODULE_CACHE_PATH="$root/ModuleCache"
export SWIFTPM_MODULECACHE_OVERRIDE="$CLANG_MODULE_CACHE_PATH"
# Include deletions and branch changes, even when the caller reuses a scratch directory.
stamp="$( {
    pwd
    uname -m
    shasum Package.swift scripts/run-windows-lan-viewer-checks.sh "AppChecks/$check.swift"
    find Sources -type f -exec shasum {} + | LC_ALL=C sort
} | shasum)"
if [[ ! -x "$binary" || ! -f "$binary.stamp" || "$(cat "$binary.stamp")" != "$stamp" ]]; then
    (
        swift_build=(swift build --jobs 4 --scratch-path "$root" --disable-sandbox --cache-path "$root/cache"
            --config-path "$root/configuration" --security-path "$root/security" -Xswiftc -DQUIETDESK_LAN_CHECK)
        "${swift_build[@]}" --product QuietDesk
        bin="$("${swift_build[@]}" --show-bin-path)"
        swiftc -parse-as-library -target "$(uname -m)-apple-macosx14.0" \
            -module-cache-path "$bin/ModuleCache" -I "$bin/Modules" \
            @"$bin/QuietDesk.product/Objects.LinkFileList" \
            "AppChecks/$check.swift" -o "$binary"
        echo "$stamp" > "$binary.stamp"
    ) >&2
fi
if [[ $# == 1 && $1 == --build-only ]]; then exit 0; fi
fixture="$(mktemp -d "$root/viewer-check.XXXXXXXX")"
app="$fixture/$check.app"
mkdir -p "$app/Contents/MacOS" "$fixture/viewer-home/Library"
ln "$binary" "$app/Contents/MacOS/$check"
bundle="local.quietdesk.checks.lan-viewer.$(uuidgen)"
preferences="$HOME/Library/Preferences/$bundle.plist"
[[ ! -e "$preferences" && ! -L "$preferences" ]] || exit 2
cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>$bundle</string>
<key>CFBundleExecutable</key><string>$check</string>
<key>CFBundleName</key><string>QuietDesk Synthetic LAN Viewer</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSUIElement</key><true/>
</dict></plist>
PLIST
cd "$caller"
# cfprefsd uses the real home even with CFFIXED_USER_HOME. Clear its cached
# domain after the child exits, then remove the empty plist it can leave behind.
cleanup_viewer_preferences() {
    /usr/bin/defaults delete "$bundle" >/dev/null 2>&1 || true
    /bin/rm -f "$preferences"
}
trap cleanup_viewer_preferences EXIT
QUIETDESK_LAN_CHECK_CODE="$pairing_code" CFFIXED_USER_HOME="$fixture/viewer-home" \
    "$app/Contents/MacOS/$check" "$@"
