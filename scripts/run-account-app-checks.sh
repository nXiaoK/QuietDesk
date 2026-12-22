#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."
check_root="${QUIETDESK_CHECK_BUILD_DIR:-$PWD/work/account-app-checks}"
mkdir -p "$check_root"
check_root="$(cd "$check_root" && pwd -P)"
export CLANG_MODULE_CACHE_PATH="$check_root/ModuleCache"
export SWIFTPM_MODULECACHE_OVERRIDE="$CLANG_MODULE_CACHE_PATH"
mkdir -p "$CLANG_MODULE_CACHE_PATH"

CGO_ENABLED=0 go -C tailnet build -mod=readonly -tags ts_omit_logtail -o "$check_root/QuietDeskTailnet" .
go -C server build -mod=readonly -o "$check_root/quietdesk-server" ./cmd/quietdesk-server
swift_build=(swift build --scratch-path "$check_root" --disable-sandbox --cache-path "$check_root/cache" \
    --config-path "$check_root/configuration" --security-path "$check_root/security")
"${swift_build[@]}" --target QuietDeskCore
build_directory="$("${swift_build[@]}" --show-bin-path)"
core_objects=("$build_directory"/QuietDeskCore.build/*.swift.o)
swiftc -parse-as-library -target "$(uname -m)-apple-macosx14.0" \
    -module-cache-path "$build_directory/ModuleCache" -I "$build_directory/Modules" \
    "${core_objects[@]}" Sources/QuietDesk/{AppDataLocation,KeyStore,PlatformRelayRegistrations}.swift \
    AppChecks/PlatformRelayRegistrationChecks.swift -o "$build_directory/PlatformRelayRegistrationChecks"
"$build_directory/PlatformRelayRegistrationChecks"
swiftc -parse-as-library -target "$(uname -m)-apple-macosx14.0" \
    -module-cache-path "$build_directory/ModuleCache" -I "$build_directory/Modules" \
    "${core_objects[@]}" Sources/QuietDesk/ConfiguredRelayRegistrations.swift \
    AppChecks/ConfiguredRelayRegistrationChecks.swift -o "$build_directory/ConfiguredRelayRegistrationChecks"
"$build_directory/ConfiguredRelayRegistrationChecks"
swiftc -parse-as-library -target "$(uname -m)-apple-macosx14.0" \
    -module-cache-path "$build_directory/ModuleCache" -I "$build_directory/Modules" \
    "${core_objects[@]}" Sources/QuietDesk/{AppDataLocation,KeyStore,UnattendedPassword,AccountRouteRunner}.swift \
    AppChecks/AccountRouteProxyChecks.swift -o "$build_directory/AccountRouteProxyChecks"
"$build_directory/AccountRouteProxyChecks"
swiftc -parse-as-library -target "$(uname -m)-apple-macosx14.0" \
    -module-cache-path "$build_directory/ModuleCache" -I "$build_directory/Modules" \
    "${core_objects[@]}" Sources/QuietDesk/{AppDataLocation,KeyStore,UnattendedPassword,AccountRouteRunner}.swift \
    Sources/QuietDesk/{SessionMediaRoute,AccountViewerAttempt}.swift AppChecks/AccountDialBackChecks.swift -o "$build_directory/AccountDialBackChecks"
"$build_directory/AccountDialBackChecks"

swiftc -parse-as-library -target "$(uname -m)-apple-macosx14.0" \
    -module-cache-path "$build_directory/ModuleCache" -I "$build_directory/Modules" \
    "${core_objects[@]}" Sources/QuietDesk/{AppDataLocation,KeyStore,AccountCredentialTable,AccountHostAccess,ManagedHostAccess,HostScreenUnlocker}.swift \
    AppChecks/AccountHostReportChecks.swift -o "$build_directory/AccountHostReportChecks"
"$build_directory/AccountHostReportChecks"

swiftc -parse-as-library -target "$(uname -m)-apple-macosx14.0" \
    -module-cache-path "$build_directory/ModuleCache" -I "$build_directory/Modules" \
    "${core_objects[@]}" Sources/QuietDesk/AppDataLocation.swift Sources/QuietDesk/KeyStore.swift \
    Sources/QuietDesk/{AccountKernelProcess,AccountModel,ManagedHostAccess}.swift \
    Sources/QuietDesk/{FileTransferManager,PortMappingManager,PortMappingApprovalPanel,DeskTheme}.swift \
    AppChecks/AccountKernelChecks.swift -o "$build_directory/AccountKernelChecks"

swiftc -parse-as-library -target "$(uname -m)-apple-macosx14.0" \
    -module-cache-path "$build_directory/ModuleCache" -I "$build_directory/Modules" \
    "${core_objects[@]}" Sources/QuietDesk/{AppDataLocation,KeyStore,AccountKernelProcess,AccountCredentialTable,AccountHostAccess,ManagedHostAccess,AccountHostExchange,UnattendedPassword,HostScreenUnlocker,DiagnosticLog}.swift \
    AppChecks/AccountHostChecks.swift -o "$build_directory/AccountHostChecks"

"${swift_build[@]}" --product QuietDesk
policy_check="$build_directory/AccountIDHostPolicyChecks"
swiftc -parse-as-library -target "$(uname -m)-apple-macosx14.0" \
    -module-cache-path "$build_directory/ModuleCache" -I "$build_directory/Modules" \
    "${core_objects[@]}" "$build_directory"/QuietDesk.build/*.swift.o \
    AppChecks/AccountIDHostPolicyChecks.swift -o "$policy_check"
"$policy_check"

host_check_bundle="$check_root/AccountDeskHostChecks.app"
mkdir -p "$host_check_bundle/Contents/MacOS"
cat > "$host_check_bundle/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
    <key>CFBundleIdentifier</key><string>local.quietdesk.account.wp13-checks</string>
    <key>CFBundleExecutable</key><string>AccountDeskHostChecks</string>
    <key>CFBundleName</key><string>QuietDesk Synthetic Account Host Checks</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>LSBackgroundOnly</key><true/>
</dict></plist>
PLIST
host_desk_check="$host_check_bundle/Contents/MacOS/AccountDeskHostChecks"
swiftc -parse-as-library -target "$(uname -m)-apple-macosx14.0" \
    -module-cache-path "$build_directory/ModuleCache" -I "$build_directory/Modules" \
    "${core_objects[@]}" "$build_directory"/QuietDesk.build/*.swift.o \
    AppChecks/AccountDeskHostChecks.swift -o "$host_desk_check"

python3 - "$check_root" "$build_directory/AccountKernelChecks" "$build_directory/AccountHostChecks" "$host_desk_check" <<'PYTHON'
import os
from pathlib import Path
import secrets
import socket
import subprocess
import sys
import tempfile
import time
import urllib.request

root = Path(sys.argv[1])
checks, host_checks, desk_host_checks = map(Path, sys.argv[2:5])
with tempfile.TemporaryDirectory(prefix="fixture.", dir=root) as temporary:
    work = Path(temporary)
    master = work / "master"
    fd = os.open(master, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
    with os.fdopen(fd, "w") as file:
        file.write(secrets.token_hex(32) + "\n")
    password = secrets.token_urlsafe(28)
    outside_password = secrets.token_urlsafe(28)
    server = root / "quietdesk-server"
    flags = ["--data-dir", str(work / "server"), "--master-key-file", str(master)]
    subprocess.run([server, "init", *flags], check=True, stdout=subprocess.DEVNULL)
    subprocess.run([server, "admin", "create", *flags, "--username", "fixture-account", "--password-stdin"],
                   text=True, input=password+"\n", check=True, stdout=subprocess.DEVNULL)
    subprocess.run([server, "admin", "create", *flags, "--username", "fixture-outsider", "--password-stdin"],
                   text=True, input=outside_password+"\n", check=True, stdout=subprocess.DEVNULL)
    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        address = f"127.0.0.1:{listener.getsockname()[1]}"
    origin = "http://" + address
    wrapper = work / "account-helper"
    wrapper.write_text('#!/bin/bash\nprintf "%s\\n" "$$" >> "$QD_ACCOUNT_FIXTURE_PIDS"\nexec "$QD_ACCOUNT_FIXTURE_HELPER" "$@"\n')
    wrapper.chmod(0o700)
    environment = dict(os.environ, QD_ACCOUNT_FIXTURE_PIDS=str(work / "helper-pids"),
                       QD_ACCOUNT_FIXTURE_HELPER=str(root / "QuietDeskTailnet"))
    with (work / "server.log").open("w") as log:
        process = subprocess.Popen([server, "serve", *flags, "--listen", address,
                                    "--public-url", origin, "--behind-proxy"], stdout=log, stderr=log)
        try:
            for _ in range(90):
                if process.poll() is not None:
                    raise RuntimeError("isolated account server exited")
                try:
                    with urllib.request.urlopen(origin + "/healthz", timeout=1) as health:
                        if health.status == 200:
                            break
                except OSError:
                    time.sleep(0.06)
            else:
                raise RuntimeError("isolated account server did not become ready")
            subprocess.run([checks, wrapper, work, origin, "fixture-account"], text=True,
                           input=password+"\n", check=True, env=environment)
            host_work = work / "host-fixture"
            host_work.mkdir(mode=0o700)
            subprocess.run([host_checks, root / "QuietDeskTailnet", host_work, origin, "fixture-account", "fixture-outsider"],
                           text=True, input=password+"\n"+outside_password+"\n", check=True, timeout=125)
            if os.environ.get("QUIETDESK_ACCOUNT_HEADLESS") == "1":
                print("SKIP DeskModel host fixture (may prompt for Local Network access)")
            else:
                desk_work = work / "desk-host-fixture"
                desk_work.mkdir(mode=0o700)
                subprocess.run([desk_host_checks, root / "QuietDeskTailnet", desk_work, origin, "fixture-account"],
                               text=True, input=password+"\n", check=True, timeout=65)
        finally:
            if process.poll() is None:
                process.terminate()
                process.wait(timeout=9)
    log = (work / "server.log").read_text()
    if password in log or outside_password in log or "KioqKioqKioqKioqKioqKioqKioqKioqKioqKioqKio=" in log:
        raise RuntimeError("the account fixture wrote a secret to its logs")
PYTHON

go -C server test -mod=readonly -c -o "$check_root/native-id-fixture" ./e2e
swiftc -parse-as-library -target "$(uname -m)-apple-macosx14.0" \
    -module-cache-path "$build_directory/ModuleCache" -I "$build_directory/Modules" \
    "${core_objects[@]}" Sources/QuietDesk/{AppDataLocation,KeyStore,AccountKernelProcess,AccountCredentialTable,AccountHostAccess,ManagedHostAccess,AccountHostExchange,UnattendedPassword,HostScreenUnlocker,DiagnosticLog,AccountRouteRunner}.swift \
    AppChecks/AccountIDAppChecks.swift -o "$build_directory/AccountIDAppChecks"
python3 - "$check_root" "$build_directory/AccountIDAppChecks" <<'PYTHON'
import json
import os
from pathlib import Path
import secrets
import subprocess
import sys
import tempfile

root = Path(sys.argv[1])
checks = Path(sys.argv[2])
roles = ("host", "viewer", "lockout")
passwords = {role + "Password": secrets.token_urlsafe(32) for role in roles}
with tempfile.TemporaryDirectory(prefix="macos-id.", dir=root) as temporary:
    fixture = subprocess.Popen(
        [root / "native-id-fixture", "-test.run=^TestNativeIDConnectFixture$", "-test.timeout=0"],
        stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True,
        env=dict(os.environ, QUIETDESK_IDCONNECT_FIXTURE="1"),
    )
    try:
        fixture.stdin.write(json.dumps(passwords) + "\n")
        fixture.stdin.flush()
        manifest = fixture.stdout.readline()
        if json.loads(manifest).get("type") != "ready":
            raise RuntimeError("native ID fixture did not become ready")
        inspection = subprocess.run(
            [checks, root / "QuietDeskTailnet", temporary], text=True, timeout=150,
            input=manifest + "".join(passwords[role + "Password"] + "\n" for role in roles),
            stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
        )
        if any(password in inspection.stdout for password in passwords.values()):
            raise RuntimeError("the macOS ID check wrote a fixture password")
        print(inspection.stdout, end="")
        inspection.check_returncode()
    finally:
        fixture.stdin.close()
        try:
            fixture.wait(timeout=9)
        except subprocess.TimeoutExpired:
            fixture.kill()
            fixture.wait()
    if fixture.returncode:
        raise RuntimeError("native ID fixture did not stop cleanly")
PYTHON

if [[ "${QUIETDESK_ACCOUNT_HEADLESS:-0}" == 1 ]]; then
    echo "SKIP DeskModel relay sync and real Headscale viewer fixtures (headless mode)"
    exit 0
fi

relay_check_bundle="$check_root/AccountRelaySyncAppChecks.app"
mkdir -p "$relay_check_bundle/Contents/MacOS"
cat > "$relay_check_bundle/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
    <key>CFBundleIdentifier</key><string>local.quietdesk.account.wp36-relay-checks</string>
    <key>CFBundleExecutable</key><string>AccountRelaySyncAppChecks</string>
    <key>CFBundleName</key><string>QuietDesk Synthetic Relay Sync Checks</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>LSBackgroundOnly</key><true/>
</dict></plist>
PLIST
relay_sync_check="$relay_check_bundle/Contents/MacOS/AccountRelaySyncAppChecks"
swiftc -parse-as-library -target "$(uname -m)-apple-macosx14.0" \
    -module-cache-path "$build_directory/ModuleCache" -I "$build_directory/Modules" \
    "${core_objects[@]}" "$build_directory"/QuietDesk.build/*.swift.o \
    AppChecks/{RelaySyncLiveFixture,AccountRelaySyncAppChecks}.swift -o "$relay_sync_check"
python3 - "$check_root" "$relay_sync_check" <<'PYTHON'
from pathlib import Path
import subprocess
import sys
import tempfile

root, executable = map(Path, sys.argv[1:])
with tempfile.TemporaryDirectory(prefix="macos-relay-sync.", dir=root) as temporary:
    subprocess.run([executable, root / "QuietDeskTailnet", root / "native-id-fixture", temporary],
                   check=True, timeout=90)
PYTHON

if [[ "${QUIETDESK_ACCOUNT_SKIP_HEADSCALE:-0}" == 1 ]]; then
    echo "SKIP real Headscale Swift viewer fixture (account service and host checks ran)"
    exit 0
fi

swiftc -parse-as-library -target "$(uname -m)-apple-macosx14.0" \
    -module-cache-path "$build_directory/ModuleCache" -I "$build_directory/Modules" \
    "${core_objects[@]}" Sources/QuietDesk/AppDataLocation.swift Sources/QuietDesk/KeyStore.swift \
    Sources/QuietDesk/AccountKernelProcess.swift Sources/QuietDesk/UnattendedPassword.swift \
    Sources/QuietDesk/AccountRouteRunner.swift \
    AppChecks/AccountViewerChecks.swift -o "$build_directory/AccountViewerChecks"
QUIETDESK_MACOS_ACCOUNT_VIEWER_CHECK="$build_directory/AccountViewerChecks" \
    ./scripts/run-account-headscale-checks.sh --connectivity
