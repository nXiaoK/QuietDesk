#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

check_root="${QUIETDESK_CHECK_BUILD_DIR:-$PWD/work/apple-device-directory-checks}"
mkdir -p "$check_root"
check_root="$(cd "$check_root" && pwd -P)"
swift_build=(swift build --jobs 2 --scratch-path "$check_root")
"${swift_build[@]}" --target QuietDeskCore
build_directory="$("${swift_build[@]}" --show-bin-path)"
core_objects=("$build_directory"/QuietDeskCore.build/*.swift.o)
checks=("$@")
if [[ ${#checks[@]} -eq 0 ]]; then
    checks=(AccountAddressBookChecks AccountTelemetryChecks AppleIncidentChecks)
fi
for check in "${checks[@]}"; do
    swiftc -parse-as-library -target "$(uname -m)-apple-macosx14.0" \
        -I "$build_directory/Modules" "${core_objects[@]}" "AppChecks/$check.swift" -o "$build_directory/$check"
    "$build_directory/$check"
done
