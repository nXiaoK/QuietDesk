#!/usr/bin/env bash
# Source only inside a signing step. Never copy credentials to the workspace or GITHUB_ENV.
set -e
set +x
if [[ "${USE_SIGNING_MAC:-false}" != true ]]; then return 0; fi

if [[ "${RUNNER_ENVIRONMENT:-}" != self-hosted || "${RUNNER_OS:-}" != macOS ||
      "${GITHUB_REPOSITORY:-}" != nXiaoK/QuietDesk || "${GITHUB_EVENT_NAME:-}" != workflow_dispatch ||
      "${GITHUB_REF:-}" != refs/heads/main || "${GITHUB_REF_PROTECTED:-}" != true ||
      "${GITHUB_ACTOR:-}" != nXiaoK || "${GITHUB_TRIGGERING_ACTOR:-}" != nXiaoK ]]; then
    echo "::error::Only the owner's manual protected-main job on the signing Mac can use local credentials." >&2
    exit 1
fi

key_dir="$HOME/.config/QuietDesk/actions"
case "$1" in
    macos) files=(macos.sha1) ;;
    android) files=(android.sha256 android.p12 android.password) ;;
    update) files=(update.key) ;;
    *) exit 1 ;;
esac
python3 - "$key_dir" "${files[@]}" <<'PY'
import os
from pathlib import Path
import sys

folder = Path(sys.argv[1])
workspace = Path(os.environ["GITHUB_WORKSPACE"]).resolve()
for item in (folder, *(folder / name for name in sys.argv[2:])):
    if (item.is_symlink() or item.resolve().is_relative_to(workspace)
            or not (item.is_dir() if item == folder else item.is_file() and item.stat().st_size)
            or item.stat().st_uid != os.getuid() or item.stat().st_mode & 0o077):
        sys.exit(f"Missing or unsafe signing configuration: {item.name}")
PY
case "$1" in
    macos)
        unset QUIETDESK_CODESIGN_P12_BASE64 QUIETDESK_CODESIGN_P12_PASSWORD
        QUIETDESK_SIGNING_LEAF_SHA1="$(<"$key_dir/macos.sha1")"
        export QUIETDESK_SIGNING_LEAF_SHA1
        ;;
    android)
        unset QUIETDESK_ANDROID_KEYSTORE_BASE64
        QUIETDESK_ANDROID_SIGNING_CERT_SHA256="$(<"$key_dir/android.sha256")"
        QUIETDESK_ANDROID_KEYSTORE_PASS="$(<"$key_dir/android.password")"
        : "${QUIETDESK_ANDROID_KEYSTORE_PASS:?Empty Android signing password}"
        export QUIETDESK_ANDROID_KEYSTORE_PASS QUIETDESK_ANDROID_SIGNING_CERT_SHA256
        export QUIETDESK_ANDROID_KEYSTORE="$key_dir/android.p12"
        ;;
    update)
        QUIETDESK_UPDATE_SIGNING_KEY="$(<"$key_dir/update.key")"
        : "${QUIETDESK_UPDATE_SIGNING_KEY:?Empty update signing key}"
        export QUIETDESK_UPDATE_SIGNING_KEY
        ;;
esac
