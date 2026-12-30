#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."
check_root="${QUIETDESK_CHECK_BUILD_DIR:-$PWD/work/account-go-checks}"
export GOCACHE="${GOCACHE:-$check_root/go-cache}"

unformatted="$(gofmt -l account)"
if [[ -n "$unformatted" ]]; then
    printf '%s\n' "$unformatted" >&2
    exit 1
fi
go -C account vet -mod=readonly ./...
go -C account test -mod=readonly ./...

python3 - <<'PYTHON'
import json
from pathlib import Path

account = json.loads(Path("account/wire/testdata/vectors.json").read_text())
expected = json.dumps(account["tickets"], indent=2) + "\n"
if Path("relay/testdata/ticket-vectors.json").read_text() != expected:
    raise SystemExit("relay ticket vectors differ from account/wire/testdata/vectors.json")
PYTHON
