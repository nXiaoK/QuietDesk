#!/bin/bash
# Link only the isolated fixture against the real Debug simulator objects.
set -euo pipefail
cd "$(dirname "$0")/.."
device="${1:?Provide the UUID of a disposable, booted iOS simulator}"
derived="${2:?Provide the app Simulator DerivedData path}"
archive="${3:?Provide its account helper archive}"
language="${4:-zh-Hans}"
appearance="${5:-light}"
[[ "$language" == zh-Hans || "$language" == en ]] && [[ "$appearance" == light || "$appearance" == dark ]] || exit 2
products="$derived/Build/Products/Debug-iphonesimulator"
objects="$derived/Build/Intermediates.noindex/QuietDeskMobile.build/Debug-iphonesimulator/QuietDeskMobile.build/Objects-normal/arm64"
root="${QUIETDESK_WORKSPACE_FIXTURE_DIR:-$PWD/work/mobile-workspace-checks}"
id=org.quietdesk.tests.mobileworkspace
bundle="$root/MobileWorkspaceChecks.app"
sim=(xcrun simctl)
if [[ -n "${QUIETDESK_SIMULATOR_SET:-}" ]]; then sim+=(--set "$QUIETDESK_SIMULATOR_SET"); fi
mkdir -p "$bundle"
xcrun --sdk iphonesimulator swiftc -parse-as-library -Xfrontend -disable-testable-attr-requires-testable-module \
    -target arm64-apple-ios17.0-simulator -module-cache-path "$derived/ModuleCache.noindex" \
    -sdk "$(xcrun --sdk iphonesimulator --show-sdk-path)" -I "$products" -I "$PWD/ios/QuietDeskAccountHelper" \
    -Xfrontend -entry-point-function-name -Xfrontend workspace_fixture_main -Xlinker -e -Xlinker _workspace_fixture_main \
    -Xlinker -filelist -Xlinker "$objects/QuietDeskMobile.LinkFileList" "$archive" \
    -framework Security -framework CoreFoundation -lresolv AppChecks/MobileWorkspaceSimulatorChecks.swift -o "$bundle/Checks"
cat >"$bundle/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>$id</string>
<key>CFBundleName</key><string>Synthetic mobile checks</string>
<key>CFBundleExecutable</key><string>Checks</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleVersion</key><string>1</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>CFBundleDevelopmentRegion</key><string>en</string>
<key>CFBundleLocalizations</key><array><string>zh-Hans</string><string>en</string></array>
<key>LSRequiresIPhoneOS</key><true/>
<key>MinimumOSVersion</key><string>17.0</string>
<key>UIDeviceFamily</key><array><integer>1</integer><integer>2</integer></array>
<key>UILaunchScreen</key><dict/>
<key>UIApplicationSceneManifest</key><dict>
<key>UIApplicationSupportsMultipleScenes</key><false/>
<key>UISceneConfigurations</key><dict/>
</dict></dict></plist>
PLIST
cp "$products/QuietDeskMobile.app/Assets.car" "$bundle/"
ditto "$products/QuietDeskMobile.app/QuietDesk_QuietDeskCore.bundle" "$bundle/QuietDesk_QuietDeskCore.bundle"
codesign --force --sign - "$bundle"
"${sim[@]}" install "$device" "$bundle"
container="$("${sim[@]}" get_app_container "$device" "$id" data)"
result="$container/Documents/result.txt"
rm -f "$result"
"${sim[@]}" launch --terminate-running-process "$device" "$id" -AppleLanguages "($language)" "--$appearance"
for _ in {1..50}; do
    if [[ -s "$result" ]]; then
        cp "$container/Documents/"*.png "$result" "$root/"
        cat "$root/result.txt"
        printf '\n'
        grep -q '^PASS ' "$root/result.txt"
        exit
    fi
    sleep 1
done
echo "No isolated workspace check result" >&2
exit 1
