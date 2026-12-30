#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

check_root="${QUIETDESK_DIAGNOSTIC_CHECK_DIR:-$PWD/work/rwp-03/swift}"
evidence="${QUIETDESK_DIAGNOSTIC_EVIDENCE_DIR:-$PWD/outputs/rwp-03}"
mkdir -p "$check_root" "$evidence"
build=(swift build --scratch-path "$check_root" -j 2 -Xswiftc -gnone)
"${build[@]}" --target QuietDeskCore
bin="$("${build[@]}" --show-bin-path)"
swiftc -module-cache-path "$bin/ModuleCache" -I "$bin/Modules" "$bin"/QuietDeskCore.build/*.swift.o \
    -parse-as-library AppChecks/DiagnosticExportChecks.swift -o "$check_root/diagnostic-export-check"
printf 'attempt,first_decoded_frame_ms\n' > "$evidence/loopback-first-frame.csv"
"$check_root/diagnostic-export-check" "$evidence" >> "$evidence/loopback-first-frame.csv"
echo "Diagnostic export checks passed. Evidence: $evidence"
