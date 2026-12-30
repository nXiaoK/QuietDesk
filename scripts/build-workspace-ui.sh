#!/usr/bin/env bash
# Only build tools use Node. The native host launches an offline Tauri binary.
set -euo pipefail
cd "$(dirname "$0")/../desktop"
npm ci --ignore-scripts --no-audit --no-fund
npm run build
