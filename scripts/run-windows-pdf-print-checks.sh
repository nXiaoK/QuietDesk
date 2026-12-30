#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
root="$PWD/work/windows-pdf-print-checks"
mkdir -p "$root"
export QUIETDESK_WINDOWS_PDF_FIXTURE="$root/mac-ipp-job.bin"
rm -f "$QUIETDESK_WINDOWS_PDF_FIXTURE"
bash scripts/run-mac-session-pdf-print-checks.sh
(
    cd windows
    cargo test --locked --jobs 2 -p quietdesk-core --lib mac_ipp_job_receives_one_approval_and_releases_on_cancel -- --ignored
)
