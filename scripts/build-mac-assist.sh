#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

build_root="${QUIETDESK_ASSIST_BUILD_DIR:-$PWD/work/mac-assist}"
output_root="${QUIETDESK_ASSIST_OUTPUT_DIR:-$PWD/outputs}"
mkdir -p "$build_root" "$output_root"
build_root="$(cd "$build_root" && pwd)"
output_root="$(cd "$output_root" && pwd)"
stage="$(mktemp -d "$build_root/package.XXXXXX")"
trap 'rm -rf "$stage"' EXIT

python3 scripts/check-wire-registry.py
version_info="$(python3 scripts/version.py current)"
version="$(sed -n '1p' <<< "$version_info")"
build="$(sed -n '2p' <<< "$version_info")"
app="$stage/QuietDeskAssist.app"
mkdir -p "$app/Contents/"{MacOS,Helpers,Resources}

bundle_id="${QUIETDESK_ASSIST_BUNDLE_ID:-local.quietdesk.assist}"
if [[ ! "$bundle_id" =~ ^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$ ]]; then
    echo "Invalid assistance bundle ID." >&2
    exit 1
fi

for arch in arm64 x86_64; do
    swift_build=(swift build -j 2 --arch "$arch" --scratch-path "$build_root/swift")
    "${swift_build[@]}" --target QuietDeskCore
    bin="$("${swift_build[@]}" --show-bin-path)"
    swiftc -j 2 -parse-as-library -target "$arch-apple-macosx14.0" -I "$bin/Modules" \
        "$bin"/QuietDeskCore.build/*.swift.o Sources/QuietDesk/{ApprovedApplication,Capture,CaptureLifecycle,InputSources,InputSourceContext}.swift \
        Sources/QuietDeskAssist/*.swift -o "$stage/guest-$arch"

    go_arch="$arch"
    if [[ "$arch" == x86_64 ]]; then go_arch=amd64; fi
    CGO_ENABLED=0 GOOS=darwin GOARCH="$go_arch" go -C account build -p 2 -mod=readonly -trimpath -buildvcs=false \
        -ldflags="-s -w" -o "$stage/helper-$arch" ./cmd/quietdesk-assist-guest
done

guest="$app/Contents/MacOS/QuietDeskAssist"
helper="$app/Contents/Helpers/QuietDeskAssistKernel"
xcrun lipo -create "$stage"/guest-{arm64,x86_64} -output "$guest"
xcrun lipo -create "$stage"/helper-{arm64,x86_64} -output "$helper"
cp Resources/QuietDesk.icns "$app/Contents/Resources/"
cp LICENSE "$app/Contents/Resources/"
cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "https://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>$bundle_id</string>
  <key>QuietDeskHostSDKVersion</key><integer>1</integer>
  <key>CFBundleName</key><string>QuietDesk Assist</string>
  <key>CFBundleExecutable</key><string>QuietDeskAssist</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleIconFile</key><string>QuietDesk.icns</string>
  <key>CFBundleShortVersionString</key><string>$version</string>
  <key>CFBundleVersion</key><string>$build</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSScreenCaptureUsageDescription</key><string>你同意观看后，临时协助会向你已核对的技术员共享所选窗口或经你批准的主屏幕。</string>
</dict></plist>
PLIST

# Use an explicitly selected guest signing identity when preparing a distributed build.
identity="${QUIETDESK_ASSIST_SIGNING_IDENTITY:--}"
sign_args=(--sign "$identity")
if [[ "$identity" != "-" ]]; then sign_args+=(--options runtime --timestamp); fi
codesign --force "${sign_args[@]}" --identifier "$bundle_id.kernel" "$helper"
codesign --force "${sign_args[@]}" "$app"
codesign --verify --deep --strict "$app"
xcrun lipo "$guest" -verify_arch arm64 x86_64
xcrun lipo "$helper" -verify_arch arm64 x86_64
plutil -lint "$app/Contents/Info.plist"

archive="QuietDeskAssist-$version-macos-universal.zip"
ditto -c -k --sequesterRsrc --keepParent "$app" "$stage/$archive"
unzip -tq "$stage/$archive"
mv -f "$stage/$archive" "$output_root/"
(cd "$output_root" && shasum -a 256 "$archive" > "$archive.sha256")
printf '%s\n' "$output_root/$archive"
