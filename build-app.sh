#!/bin/zsh
set -euo pipefail
cd "${0:A:h}"

ARCH="${1:-universal}"
if [[ "$ARCH" != "arm64" && "$ARCH" != "x86_64" && "$ARCH" != "universal" ]]; then
  print -u2 "用法: ./build-app.sh [universal|arm64|x86_64]"
  exit 1
fi

python3 scripts/check-wire-registry.py

VERSION_INFO=("${(@f)$(python3 scripts/version.py current)}")
APP_VERSION="${VERSION_INFO[1]}"
APP_BUILD="${VERSION_INFO[2]}"
BUILD_ROOT="${QUIETDESK_BUILD_DIR:-$PWD/.build}"
DIST_ROOT="${QUIETDESK_DIST_DIR:-$PWD/dist}"
BUILD_REVISION=""
if [[ -z "$(git status --porcelain --untracked-files=normal 2>/dev/null)" ]]; then
  BUILD_REVISION="$(git rev-parse --verify HEAD 2>/dev/null || true)"
fi
if [[ ! "$BUILD_REVISION" =~ '^[0-9a-f]{40}$' ]]; then BUILD_REVISION=""; fi

mkdir -p "$BUILD_ROOT/module-cache"
export CLANG_MODULE_CACHE_PATH="$BUILD_ROOT/module-cache"
export SWIFT_MODULECACHE_PATH="$BUILD_ROOT/module-cache"
if [[ "$ARCH" == "universal" ]]; then
  ARCHES=(arm64 x86_64)
else
  ARCHES=("$ARCH")
fi
BINARIES=()
ACCOUNT_HELPER_BINARIES=()
WORKSPACE_BINARIES=()
WORKSPACE_TARGET="${QUIETDESK_WORKSPACE_TARGET_DIR:-$BUILD_ROOT/desktop}"
WORKSPACE_TARGET="${WORKSPACE_TARGET:A}"
bash scripts/build-workspace-ui.sh
RUST_TARGETS=()
for TARGET_ARCH in "${ARCHES[@]}"; do
  RUST_ARCH="$TARGET_ARCH"
  if [[ "$RUST_ARCH" == arm64 ]]; then RUST_ARCH=aarch64; fi
  RUST_TARGETS+=(--target "$RUST_ARCH-apple-darwin")
  WORKSPACE_BINARIES+=("$WORKSPACE_TARGET/$RUST_ARCH-apple-darwin/release/QuietDeskWorkspace")
done
(
  cd windows
  export MACOSX_DEPLOYMENT_TARGET=14.0
  # rust-objcopy loads libLLVM from the active toolchain when stripping release binaries.
  export DYLD_FALLBACK_LIBRARY_PATH="$(rustc --print sysroot)/lib${DYLD_FALLBACK_LIBRARY_PATH:+:$DYLD_FALLBACK_LIBRARY_PATH}"
  # Keep Rust source locations useful without embedding the build account.
  export RUSTFLAGS="${RUSTFLAGS:-} --remap-path-prefix=$HOME=/build/quietdesk --remap-path-prefix=${CARGO_HOME:-$HOME/.cargo}=/build/cargo"
  export TAURI_CONFIG="{\"version\":\"$APP_VERSION\"}"
  cargo build --locked --release -p quietdesk-workspace --target-dir "$WORKSPACE_TARGET" "${RUST_TARGETS[@]}"
)
for TARGET_ARCH in "${ARCHES[@]}"; do
  swift build --jobs "${QUIETDESK_SWIFT_JOBS:-2}" --product QuietDesk -c release --arch "$TARGET_ARCH" --scratch-path "$BUILD_ROOT" --disable-sandbox \
    --cache-path "$BUILD_ROOT/cache" --config-path "$BUILD_ROOT/config" --security-path "$BUILD_ROOT/security"
  BIN_DIR="$(swift build -c release --arch "$TARGET_ARCH" --show-bin-path --scratch-path "$BUILD_ROOT" --disable-sandbox \
    --cache-path "$BUILD_ROOT/cache" --config-path "$BUILD_ROOT/config" --security-path "$BUILD_ROOT/security")"
  BINARIES+=("$BIN_DIR/QuietDesk")
  GO_ARCH="$TARGET_ARCH"
  if [[ "$GO_ARCH" == "x86_64" ]]; then GO_ARCH=amd64; fi
  ACCOUNT_HELPER_SLICE="$BIN_DIR/QuietDeskAccountHelper"
  CGO_ENABLED=0 GOARCH="$GO_ARCH" GOOS=darwin go -C account-helper build -mod=readonly -trimpath -buildvcs=false \
    -ldflags="-s -w" -o "${ACCOUNT_HELPER_SLICE:A}" .
  ACCOUNT_HELPER_BINARIES+=("$ACCOUNT_HELPER_SLICE")
done
APP="$DIST_ROOT/QuietDesk.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Helpers" "$APP/Contents/Resources"
cp "$PWD/Resources/QuietDesk.icns" "$APP/Contents/Resources/QuietDesk.icns"
# Remove duplicate resources left by an incremental build of the old workbench.
rm -f "$APP/Contents/Resources/DeskDeviceIllustration.jpg"
cp "$PWD/Resources/AccountHelper-Licenses.txt" "$APP/Contents/Resources/"
python3 desktop/notices.py "${RUST_TARGETS[2]}" > "$APP/Contents/Resources/Workspace-Licenses.txt"
cp -R "$BIN_DIR/QuietDesk_QuietDeskCore.bundle" "$APP/Contents/Resources/"
if [[ "${#BINARIES[@]}" == "2" ]]; then
  xcrun lipo -create "${BINARIES[@]}" -output "$APP/Contents/MacOS/QuietDesk.building"
  xcrun lipo -create "${ACCOUNT_HELPER_BINARIES[@]}" -output "$APP/Contents/Helpers/QuietDeskAccountHelper"
  xcrun lipo -create "${WORKSPACE_BINARIES[@]}" -output "$APP/Contents/Helpers/QuietDeskWorkspace"
else
  cp "${BINARIES[1]}" "$APP/Contents/MacOS/QuietDesk.building"
  cp "${ACCOUNT_HELPER_BINARIES[1]}" "$APP/Contents/Helpers/QuietDeskAccountHelper"
  cp "${WORKSPACE_BINARIES[1]}" "$APP/Contents/Helpers/QuietDeskWorkspace"
fi
mv -f "$APP/Contents/MacOS/QuietDesk.building" "$APP/Contents/MacOS/QuietDesk"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>local.quietdesk.app</string>
  <key>CFBundleDevelopmentRegion</key><string>zh-Hans</string>
  <key>CFBundleLocalizations</key><array><string>zh-Hans</string><string>en</string></array>
  <key>CFBundleName</key><string>QuietDesk</string>
  <key>CFBundleDisplayName</key><string>QuietDesk</string>
  <key>CFBundleExecutable</key><string>QuietDesk</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleIconFile</key><string>QuietDesk.icns</string>
  <key>CFBundleShortVersionString</key><string>$APP_VERSION</string>
  <key>CFBundleVersion</key><string>$APP_BUILD</string>
  <key>QuietDeskBuildRevision</key><string>$BUILD_REVISION</string>
  <key>QuietDeskWorkspace</key><true/>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSCameraUsageDescription</key><string>在你现场选择并批准后，向指定会话共享摄像头画面。</string>
  <key>NSMicrophoneUsageDescription</key><string>仅在你按住说话时，将麦克风语音发送给已获准的会话参与者。</string>
  <key>NSScreenCaptureUsageDescription</key><string>用于将这台 Mac 的屏幕传输到你自己的另一台 Mac。</string>
  <key>NSLocalNetworkUsageDescription</key><string>用于与你自己的另一台 Mac 建立远程桌面连接。</string>
  <key>NSInputMonitoringUsageDescription</key><string>仅在远程画面聚焦时，按你的设置处理 Caps Lock 并转发系统快捷键。</string>
  <key>NSAppleEventsUsageDescription</key><string>仅在你从已配对的控制端手动确认执行“重启电脑”或“关机”时，向系统登录窗口请求正常重启或关机。</string>
</dict></plist>
PLIST
python3 scripts/configure-update-feed.py --plist "$APP/Contents/Info.plist"
./scripts/sign.sh "$APP"
print "已生成: $APP ($ARCH · $APP_VERSION · build $APP_BUILD)"
