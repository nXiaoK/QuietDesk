#!/bin/bash
# Reuses the Debug arm64 Simulator product and embedded account helper archive from a local build.
# The supplied simulator must be a disposable iPad simulator reserved for this fixture.
set -euo pipefail
cd "$(dirname "$0")/.."

simulator="${1:?Specify a booted, disposable iPad Simulator UUID}"
derived="${2:?Specify the Debug iOS Simulator DerivedData path}"
account_archive="${3:?Specify the matching Simulator libquietdesk_account_helper.a}"
products="$derived/Build/Products/Debug-iphonesimulator"
objects="$derived/Build/Intermediates.noindex/QuietDeskMobile.build/Debug-iphonesimulator/QuietDeskMobile.build/Objects-normal/arm64"
root="${QUIETDESK_MOBILE_COLLAB_FIXTURE_DIR:-$PWD/work/rwp36/simulator-fixture}"
bundle_id=org.quietdesk.tests.rwp36
bundle="$root/RWP36Fixture.app"
mkdir -p "$bundle"
xcrun --sdk iphonesimulator swiftc -parse-as-library -Xfrontend -disable-testable-attr-requires-testable-module -j 2 -target arm64-apple-ios17.0-simulator \
    -module-cache-path "$derived/ModuleCache.noindex" -sdk "$(xcrun --sdk iphonesimulator --show-sdk-path)" \
    -I "$products" -I "$PWD/ios/QuietDeskAccountHelper" \
    -Xfrontend -entry-point-function-name -Xfrontend rwp36_main \
    -Xlinker -e -Xlinker _rwp36_main -Xlinker -filelist -Xlinker "$objects/QuietDeskMobile.LinkFileList" \
    "$account_archive" -framework Security -framework CoreFoundation -lresolv \
    AppChecks/MobileCollaborationSimulatorChecks.swift -o "$bundle/RWP36Fixture"

cat > "$bundle/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>$bundle_id</string>
<key>CFBundleName</key><string>SYNTHETIC QuietDesk RWP36</string>
<key>CFBundleExecutable</key><string>RWP36Fixture</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleVersion</key><string>1</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>LSRequiresIPhoneOS</key><true/>
<key>MinimumOSVersion</key><string>17.0</string>
<key>UIDeviceFamily</key><array><integer>1</integer><integer>2</integer></array>
<key>UILaunchScreen</key><dict/>
<key>UIApplicationSceneManifest</key><dict>
    <key>UIApplicationSupportsMultipleScenes</key><false/>
    <key>UISceneConfigurations</key><dict>
        <key>UIWindowSceneSessionRoleApplication</key><array><dict>
            <key>UISceneConfigurationName</key><string>RWP36</string>
            <key>UISceneDelegateClassName</key><string>RWP36FixtureSceneDelegate</string>
        </dict></array>
    </dict>
</dict>
</dict></plist>
PLIST
cp protocol/fixtures/rwp-33/rust.json "$bundle/rust.json"
codesign --force --sign - "$bundle"
if [[ "${4:-}" == "--headless" ]]; then
    xcrun simctl spawn "$simulator" "$bundle/RWP36Fixture" --headless
    exit
fi
xcrun simctl install "$simulator" "$bundle"
container="$(xcrun simctl get_app_container "$simulator" "$bundle_id" data)"
result="$container/Documents/rwp36-result.txt"
rm -f "$result"
xcrun simctl launch "$simulator" "$bundle_id"
for _ in {1..45}; do
    if [[ -s "$result" ]]; then
        cp "$result" "$root/result.txt"
        cat "$result"
        printf '\n'
        grep -q '^PASS:' "$result"
        exit
    fi
    sleep 1
done
echo "The isolated fixture did not write a result" >&2
exit 1
