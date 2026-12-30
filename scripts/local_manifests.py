"""Create and verify complete local update feeds using the existing release tools."""
import base64
import json
import os
from pathlib import Path
import re
import runpy
import tempfile
import zipfile

from candidate import digest
from local_package import ROOT, WORK, build_environment, run

REPO = "nXiaoK/QuietDesk"
CONFIG = ROOT / "Resources/update-feed.json"
RELAY = "QuietDesk-relay-update.json"
RELAY_VERSION = "QuietDesk-relay-version.txt"
RELEASE = runpy.run_path(str(ROOT / "scripts/release-changes.py"))
MANIFESTS = RELEASE["CLIENT_MANIFEST_NAMES"]
KEY = "QUIETDESK_UPDATE_SIGNING_KEY"


def pin(variable, length):
    value = os.environ.get(variable, "").lower().replace(":", "")
    if len(value) != length or not re.fullmatch("[a-f0-9]+", value):
        raise ValueError(f"Missing or invalid {variable}")
    return value


def signing_tools(env):
    root = Path(env.get("ANDROID_HOME") or Path.home() / "Library/Android/sdk") / "build-tools"
    if env.get("QUIETDESK_ANDROID_BUILD_TOOLS"):
        selected = root / env["QUIETDESK_ANDROID_BUILD_TOOLS"]
    else:
        versions = [p for p in root.iterdir() if p.is_dir() and re.fullmatch(r"\d+\.\d+\.\d+", p.name)]
        if not versions:
            raise ValueError("Android build tools not found")
        selected = max(versions, key=lambda p: tuple(map(int, p.name.split("."))))
    if not all((selected / tool).is_file() for tool in ("apksigner", "aapt2")):
        raise ValueError("Android build tools require apksigner and aapt2")
    return selected


def android_signers(output):
    values = re.findall(r"^(?:Signer #\d+|V\d+(?:\.\d+)? Signer:) certificate SHA-256 digest: ([a-fA-F0-9]{64})$",
                        output, re.MULTILINE)
    return {value.lower() for value in values}


def verify_identities(folder, meta, temp, env):
    """Recheck the actual packages on the signing Mac, including transferred APKs."""
    v = meta["version"]
    archive = folder / f"QuietDesk-{v}-macOS-universal.zip"
    with zipfile.ZipFile(archive) as bundle:
        for info in bundle.infolist():
            if (info.filename.split("/")[0] not in {"QuietDesk.app", "__MACOSX"} or ".." in info.filename.split("/")
                    or "\\" in info.filename or (info.external_attr >> 28) == 10):
                raise ValueError("Unexpected path or symlink in app ZIP")
    run(["ditto", "-x", "-k", archive, temp], env)
    app = temp / "QuietDesk.app"
    identity = pin("QUIETDESK_SIGNING_LEAF_SHA1", 40)
    run(["codesign", "--verify", "--strict", "--deep", "--all-architectures",
         '-R=certificate leaf = H"' + identity + '"', app], env)
    for binary in ("MacOS/QuietDesk", "Helpers/QuietDeskAccountHelper", "Helpers/QuietDeskWorkspace"):
        run(["xcrun", "lipo", app / "Contents" / binary, "-verify_arch", "arm64", "x86_64"], env)
    run(["hdiutil", "verify", folder / f"QuietDesk-{v}-macOS-universal.dmg"], env)
    expected = pin("QUIETDESK_ANDROID_SIGNING_CERT_SHA256", 64)
    tools = signing_tools(env)
    for variant in ("arm64-v8a", "universal"):
        apk = folder / f"QuietDesk-{v}-Android-{variant}.apk"
        info = run([tools / "apksigner", "verify", "--print-certs", apk], env, True)
        if android_signers(info) != {expected}:
            raise ValueError("Unexpected Android signing certificate")
        info = run([tools / "aapt2", "dump", "badging", apk], env, True).splitlines()[0]
        if not all(field in info for field in ("name='local.quietdesk.mobile'",
                                               f"versionCode='{meta['build']}'", f"versionName='{v}'")):
            raise ValueError("Unexpected Android app identity or version")
    return app


def client_arguments(folder, meta, app):
    v = meta["version"]
    build = str(meta["build"])
    common = ["--version", v, "--build", build, "--revision", meta["revision"], "--repository", REPO]
    prefix = f"QuietDesk-{v}-"
    windows = [*common, "--config", CONFIG]
    for arch in ("x64", "arm64"):
        base = prefix + "Windows-" + arch
        windows.extend([f"--{arch}-zip", folder / (base + ".zip"),
                        f"--{arch}-installer", folder / (base + "-Setup.exe")])
    return {
        "macos": ["--app", app, "--archive", folder / (prefix + "macOS-universal.zip")],
        "windows": windows,
        "android": [*common, "--arm64-apk", folder / (prefix + "Android-arm64-v8a.apk"),
                    "--universal-apk", folder / (prefix + "Android-universal.apk")],
        "ios": [*common, "--ipa", folder / (prefix + "iOS-unsigned.ipa")],
        "linux": ["--version", v, "--build", build,
                  "--amd64-deb", folder / f"quietdesk-client_{v}-{build}_amd64.deb",
                  "--arm64-deb", folder / f"quietdesk-client_{v}-{build}_arm64.deb"],
    }


def sign(folder, meta, key):
    if not key:
        raise ValueError("No local update signing key")
    env = build_environment(meta, "audit")
    # Never give the signing key to the compiler, package builders or GitHub CLI.
    private = {**env, KEY: key}
    with tempfile.TemporaryDirectory(dir=WORK) as tmp:
        temp = Path(tmp)
        app = verify_identities(folder, meta, temp, env)
        swift = ["swift", "build", "--scratch-path", WORK / "signing-tool"]
        run([*swift, "--product", "QuietDeskUpdateTool"], env)
        tool = Path(run([*swift, "--show-bin-path"], env, True).strip()) / "QuietDeskUpdateTool"
        run([tool, "check-key", "--config", CONFIG], private)
        for platform, args in client_arguments(folder, meta, app).items():
            suffix = "" if platform == "macos" else "-" + platform
            extra = [] if platform == "linux" else [
                "--tag", "v" + meta["version"], "--notes-file", ROOT / "docs/upgrade-notice.md"]
            if platform == "macos":
                extra.extend(["--repository", REPO])
            manifest = folder / MANIFESTS[platform]
            run([tool, "sign" + suffix, *args, *extra, "--out", manifest], private)
            run([tool, "verify" + suffix, *args, "--manifest", manifest], env)
        helper = temp / "relay-release"
        run(["go", "-C", "relay", "build", "-mod=readonly", "-o", helper,
             "../scripts/relay-release/main.go"], env)
        run([helper, "sign", meta["version"], folder, folder / RELAY], private)
    (folder / RELAY_VERSION).write_text(meta["version"] + "\n")


def check_feeds(folder, meta):
    tag = "v" + meta["version"]
    assets = {p.name: {"size": p.stat().st_size, "digest": digest(p)} for p in folder.iterdir()}
    for platform, name in MANIFESTS.items():
        result = RELEASE["inspect_manifest"](platform, folder / name, REPO, {tag: assets})
        # These manifests are newly built, never carried forward from older releases.
        payload = json.loads(base64.b64decode(json.loads((folder / name).read_bytes())["payload"], validate=True))
        if platform != "linux" and payload.get("revision") != meta["revision"]:
            raise ValueError(f"Wrong {platform} source revision")
        if platform == "windows" and not all(payload["packages"][a].get("installer") for a in ("x64", "arm64")):
            raise ValueError("Both Windows installers must be signed into the manifest")
        if (result["tag"], result["build"]) != (tag, meta["build"]):
            raise ValueError(f"Stale {platform} manifest")
    env = build_environment(meta, "audit")
    version = run(["go", "-C", "relay", "run", "-mod=readonly", "../scripts/relay-release/main.go",
                   "verify", folder / RELAY], env, True).strip()
    if version != meta["version"] or (folder / RELAY_VERSION).read_text() != version + "\n":
        raise ValueError("Stale relay manifest")
    payload = json.loads(base64.b64decode(json.loads((folder / RELAY).read_bytes())["payload"], validate=True))
    for arch in ("amd64", "arm64"):
        for key, filename in (("artifacts", f"quietdesk-relay-linux-{arch}"),
                              ("images", f"quietdesk-relay-image-linux-{arch}.tar.gz")):
            item = assets[filename]
            if payload[key][arch] != {"size": item["size"], "sha256": item["digest"][7:]}:
                raise ValueError(f"Relay asset differs from signed manifest: {filename}")
