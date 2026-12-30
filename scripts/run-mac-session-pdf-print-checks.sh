#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
root="${QUIETDESK_CHECK_BUILD_DIR:-$PWD/work/mac-session-pdf-print-checks}"
swift_build=(swift build --jobs 2 --scratch-path "$root")
"${swift_build[@]}" --target QuietDeskCore
bin="$("${swift_build[@]}" --show-bin-path)"
swiftc -j 2 -parse-as-library -target "$(uname -m)-apple-macosx14.0" -I "$bin/Modules" \
    "$bin"/QuietDeskCore.build/*.swift.o Sources/QuietDesk/{HostScreenUnlocker,MacPrintIngress,MacSessionPDFPrint,MacSessionPDFPrintControls}.swift \
    AppChecks/MacSessionPDFPrintChecks.swift -o "$root/MacSessionPDFPrintChecks"
"$root/MacSessionPDFPrintChecks"
