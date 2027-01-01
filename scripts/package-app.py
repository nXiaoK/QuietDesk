#!/usr/bin/env python3
"""Package the built application as a drag-and-drop DMG, ZIP and source ZIP."""

import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import struct
import subprocess
import tempfile
import zipfile

from version import ROOT, build_number, parse_version

INSTALL_NOTES_NAME = "安装说明.txt"


def require_clean_tree(root):
    if subprocess.check_output(["git", "-C", str(root), "status", "--porcelain", "--untracked-files=normal"], text=True):
        raise ValueError("Commit or stash changes before packaging source")


def write_source_archive(root, destination, revision, version, build):
    require_clean_tree(root)
    head = subprocess.check_output(["git", "-C", str(root), "rev-parse", "HEAD"], text=True).strip()
    if revision != head:
        raise ValueError("Rebuild the application from the current clean commit before packaging source")
    metadata = json.dumps({"version": version, "build": build}, indent=2) + "\n"
    subprocess.run([
        "git", "-C", str(root), "archive", "--format=zip", "-9", "-o", str(destination.resolve()),
        "--add-virtual-file=QuietDesk/version.json:" + metadata, "--prefix=QuietDesk/",
        head, "--", ".", ":(top,exclude,literal)version.json",
    ], check=True)


def extract_self_signed_certificate(executable_path):
    """Return the embedded PEM certificate if and only if the Mach-O binary is signed with a self-signed certificate."""
    data = Path(executable_path).read_bytes()
    if len(data) < 32:
        return None
    magic = struct.unpack(">I", data[:4])[0]
    if magic == 0xCAFEBABE:
        nfat = struct.unpack(">I", data[4:8])[0]
        if nfat < 1 or len(data) < 28:
            return None
        _, _, offset, size, _ = struct.unpack(">IIIII", data[8:28])
        macho = data[offset:offset + size]
    elif struct.unpack("<I", data[:4])[0] == 0xFEEDFACF:
        macho = data
    else:
        return None

    if len(macho) < 32 or struct.unpack("<I", macho[:4])[0] != 0xFEEDFACF:
        return None
    ncmds = struct.unpack("<I", macho[16:20])[0]
    pos = 32
    sig_offset = sig_size = None
    for _ in range(ncmds):
        if pos + 8 > len(macho):
            return None
        cmd, cmdsize = struct.unpack("<II", macho[pos:pos + 8])
        if cmd == 0x1D and cmdsize >= 16:  # LC_CODE_SIGNATURE
            _, _, sig_offset, sig_size = struct.unpack("<IIII", macho[pos:pos + 16])
            break
        pos += cmdsize
    if sig_offset is None:
        return None

    superblob = macho[sig_offset:sig_offset + sig_size]
    if len(superblob) < 12:
        return None
    sb_magic, _, count = struct.unpack(">III", superblob[:12])
    if sb_magic != 0xFADE0CC0:  # CSMAGIC_EMBEDDED_SIGNATURE
        return None
    cms_der = b""
    for index in range(count):
        idx_pos = 12 + index * 8
        if idx_pos + 8 > len(superblob):
            break
        slot_type, blob_offset = struct.unpack(">II", superblob[idx_pos:idx_pos + 8])
        if slot_type == 0x10000 and blob_offset + 8 <= len(superblob):  # CSSLOT_SIGNATURESLOT
            bw_magic, bw_len = struct.unpack(">II", superblob[blob_offset:blob_offset + 8])
            if bw_magic == 0xFADE0B01 and bw_len > 8:  # CSMAGIC_BLOBWRAPPER
                cms_der = superblob[blob_offset + 8:blob_offset + bw_len]
            break
    if not cms_der:
        return None

    pem_out = subprocess.check_output(
        ["/usr/bin/openssl", "pkcs7", "-inform", "DER", "-print_certs"],
        input=cms_der,
    ).decode("utf-8")
    blocks = re.findall(r"-----BEGIN CERTIFICATE-----.*?-----END CERTIFICATE-----", pem_out, re.S)
    if len(blocks) != 1:
        return None
    subject = subprocess.check_output(
        ["/usr/bin/openssl", "x509", "-noout", "-subject"], input=blocks[0], text=True
    ).partition("=")[2].strip()
    issuer = subprocess.check_output(
        ["/usr/bin/openssl", "x509", "-noout", "-issuer"], input=blocks[0], text=True
    ).partition("=")[2].strip()
    if not subject or subject != issuer:
        return None
    return blocks[0].strip() + "\n"


def write_install_notes(volume):
    # Gatekeeper can stop the first launch before the native guide can appear.
    notes = volume / INSTALL_NOTES_NAME
    notes.write_text("""QuietDesk · macOS

1. 将 QuietDesk 拖入「应用程序」，从那里打开应用。
2. 此版本使用自签证书，未经 Apple 公证。若 macOS 阻止首次打开，请先核对官方来源、版本和校验值，并参阅 Apple 的安全说明。来源不明或提示损坏时，请停止安装。
3. 启动后可在应用内查看签名证书，也可以跳过。稍后从菜单栏的 QuietDesk 图标选择「签名证书…」。录屏和辅助功能需要单独授权。

1. Drag QuietDesk to Applications and open it from there.
2. This build is self-signed and has not been notarized by Apple. If macOS blocks the first launch, verify the source, version and checksum, then consult Apple's guidance. Stop if the source is uncertain or the app is reported as damaged.
3. Review the signing certificate in the app or skip this step. To return, choose Signing Certificate from the QuietDesk menu bar icon. Screen Recording and Accessibility require separate permissions.

https://github.com/nXiaoK/QuietDesk/releases
https://support.apple.com/102445
""", encoding="utf-8")


def main():
    output = Path(os.environ.get("QUIETDESK_DIST_DIR", ROOT / "dist"))
    app = output / "QuietDesk.app"
    info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    version = info["CFBundleShortVersionString"]
    parse_version(version)
    build = build_number(info["CFBundleVersion"])
    subprocess.run(["codesign", "--verify", "--deep", "--strict", str(app)], check=True)
    architectures = set(subprocess.check_output(["xcrun", "lipo", "-archs", str(app / "Contents/MacOS/QuietDesk")], text=True).split())
    if architectures == {"arm64", "x86_64"}:
        architecture = "universal"
    elif architectures in ({"arm64"}, {"x86_64"}):
        architecture = next(iter(architectures))
    else:
        raise ValueError("Unexpected application architectures")
    helper = app / "Contents/Helpers/QuietDeskAccountHelper"
    helper_architectures = set(subprocess.check_output(["xcrun", "lipo", "-archs", str(helper)], text=True).split())
    if not os.access(helper, os.X_OK) or helper_architectures != architectures:
        raise ValueError("Account helper must run on every packaged architecture")
    workspace = app / "Contents/Helpers/QuietDeskWorkspace"
    if not info.get("QuietDeskWorkspace") or not os.access(workspace, os.X_OK):
        raise ValueError("Missing Tauri desktop workspace")
    if set(subprocess.check_output(["xcrun", "lipo", "-archs", workspace], text=True).split()) != architectures:
        raise ValueError("Tauri workspace must run on every packaged architecture")
    subprocess.run(["codesign", "--verify", "--strict", "-R=identifier \"local.quietdesk.workspace\"", workspace], check=True)
    notices = (app / "Contents/Resources/Workspace-Licenses.txt").read_text(encoding="utf-8")
    if not all(name in notices for name in ("## shadcn/ui", "## react -", "tauri 2.")):
        raise ValueError("Missing desktop component notices")
    icon = app / "Contents/Resources" / info["CFBundleIconFile"]
    if icon.read_bytes() != (ROOT / "Resources/QuietDesk.icns").read_bytes():
        raise ValueError("Application icon is missing or differs from its source")
    if (app / "Contents/Resources/DeskDeviceIllustration.jpg").exists():
        raise ValueError("Stale native workbench resource: DeskDeviceIllustration.jpg. Rebuild the app before packaging.")
    names = [f"QuietDesk-{version}-macOS-{architecture}.dmg", f"QuietDesk-{version}-macOS-{architecture}.zip", f"QuietDesk-{version}-Source.zip"]
    with tempfile.TemporaryDirectory(prefix=".package-", dir=output) as temporary:
        staging = Path(temporary)
        write_source_archive(ROOT, staging / names[2], info.get("QuietDeskBuildRevision"), version, build)
        volume = staging / "volume"
        volume.mkdir()
        subprocess.run(["ditto", str(app), str(volume / app.name)], check=True)
        (volume / "Applications").symlink_to("/Applications", target_is_directory=True)
        self_signed_cert = extract_self_signed_certificate(app / "Contents/MacOS" / info["CFBundleExecutable"])
        require_self_signed = os.environ.get("QUIETDESK_REQUIRE_SELF_SIGNED") == "1"
        if require_self_signed:
            if self_signed_cert is None or architecture != "universal":
                raise ValueError("macOS candidates require a self-signed Universal application")
            subprocess.run([ROOT / "scripts/check-cert-pin.sh", volume / app.name], check=True)
        if self_signed_cert is not None:
            write_install_notes(volume)
        subprocess.run(["hdiutil", "create", "-volname", "QuietDesk", "-srcfolder", str(volume), "-format", "UDZO", "-ov", str(staging / names[0])], check=True)
        subprocess.run(["hdiutil", "verify", str(staging / names[0])], check=True)
        subprocess.run(["ditto", "-c", "-k", "--sequesterRsrc", "--keepParent", str(app), str(staging / names[1])], check=True)
        if require_self_signed:
            restored = staging / "restored"
            subprocess.run(["ditto", "-x", "-k", staging / names[1], restored], check=True)
            subprocess.run([ROOT / "scripts/check-cert-pin.sh", restored / app.name], check=True)
        for name in names[1:]:
            with zipfile.ZipFile(staging / name) as archive:
                if archive.testzip() is not None:
                    raise ValueError("Corrupt package: " + name)
        for name in names:
            (staging / name).replace(output / name)
    checksums = output / f"SHA256SUMS-{version}.txt"
    checksums.write_text("".join(hashlib.sha256((output / name).read_bytes()).hexdigest() + "  " + name + "\n" for name in names))
    for name in [*names, checksums.name]:
        print(output / name)


if __name__ == "__main__":
    main()
