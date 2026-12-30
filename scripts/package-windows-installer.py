#!/usr/bin/env python3
"""Package Windows Setup.exe installers (x64 and/or arm64) using Inno Setup 6."""

import argparse
import hashlib
import os
import re
from pathlib import Path
import shutil
import struct
import subprocess
import tempfile
import zipfile
from urllib.parse import urlsplit

from version import ROOT, build_number, current, parse_version

IMAGE_FILE_MACHINE_I386 = 0x014C
IMAGE_FILE_MACHINE_AMD64 = 0x8664
IMAGE_FILE_MACHINE_ARM64 = 0xAA64
IMAGE_SUBSYSTEM_WINDOWS_GUI = 2
MAX_INSTALLER_BYTES = 64 * 1024 * 1024

EXPECTED_EXE_MACHINE = {
    "x64": IMAGE_FILE_MACHINE_AMD64,
    "arm64": IMAGE_FILE_MACHINE_ARM64,
}


def inspect_pe(path: Path):
    """Return (machine, subsystem, pe32_plus) for a Windows PE image, or raise ValueError."""
    data = Path(path).read_bytes()
    if len(data) < 0x40 or data[:2] != b"MZ":
        raise ValueError(f"{path}: missing MZ header")
    pe_offset = struct.unpack_from("<I", data, 0x3C)[0]
    if pe_offset < 0x40 or pe_offset + 24 + 70 > len(data):
        raise ValueError(f"{path}: invalid PE header offset")
    if data[pe_offset:pe_offset + 4] != b"PE\x00\x00":
        raise ValueError(f"{path}: missing PE signature")
    machine, _, _, _, _, optional_size, _ = struct.unpack_from("<HHIIIHH", data, pe_offset + 4)
    optional_offset = pe_offset + 24
    if optional_size < 70 or optional_offset + optional_size > len(data):
        raise ValueError(f"{path}: truncated PE optional header")
    magic = struct.unpack_from("<H", data, optional_offset)[0]
    if magic not in (0x10B, 0x20B):
        raise ValueError(f"{path}: unexpected PE optional magic 0x{magic:04x}")
    subsystem = struct.unpack_from("<H", data, optional_offset + 68)[0]
    return machine, subsystem, magic == 0x20B


def validate_app_executable(path: Path, arch: str, *, expected_subsystem=IMAGE_SUBSYSTEM_WINDOWS_GUI):
    machine, subsystem, pe32_plus = inspect_pe(path)
    expected = EXPECTED_EXE_MACHINE[arch]
    if not pe32_plus or machine != expected:
        raise ValueError(f"{path}: expected PE32+ machine 0x{expected:04x} for {arch}, got 0x{machine:04x}")
    if subsystem != expected_subsystem:
        name = "GUI" if expected_subsystem == IMAGE_SUBSYSTEM_WINDOWS_GUI else "console"
        raise ValueError(f"{path}: expected Windows {name} subsystem ({expected_subsystem}), got {subsystem}")


def validate_installer_executable(path: Path):
    size = path.stat().st_size
    if size <= 0 or size > MAX_INSTALLER_BYTES:
        raise ValueError(f"{path}: invalid installer size {size}")
    machine, subsystem, _ = inspect_pe(path)
    if machine not in (IMAGE_FILE_MACHINE_I386, IMAGE_FILE_MACHINE_AMD64, IMAGE_FILE_MACHINE_ARM64):
        raise ValueError(f"{path}: unexpected installer PE machine 0x{machine:04x}")
    if subsystem != IMAGE_SUBSYSTEM_WINDOWS_GUI:
        raise ValueError(f"{path}: expected Windows GUI subsystem (2), got {subsystem}")


def find_iscc(explicit=None):
    candidates = []
    if explicit:
        candidates.append(Path(explicit))
    env_iscc = os.environ.get("ISCC_PATH")
    if env_iscc:
        candidates.append(Path(env_iscc))
    for name in ("ISCC", "iscc", "ISCC.exe"):
        found = shutil.which(name)
        if found:
            candidates.append(Path(found))
    for win_root in (os.environ.get("ProgramFiles(x86)"), os.environ.get("ProgramFiles"), r"C:\Program Files (x86)", r"C:\Program Files"):
        if win_root:
            candidates.append(Path(win_root) / "Inno Setup 6" / "ISCC.exe")
    for candidate in candidates:
        if candidate.is_file():
            return candidate
    raise FileNotFoundError("Inno Setup 6 compiler (ISCC.exe) not found; set --iscc or ISCC_PATH")


def write_checksums(output_dir: Path, version: str):
    names = sorted(
        p.name
        for p in output_dir.iterdir()
        if p.is_file()
        and p.name.startswith((f"QuietDesk-{version}-Windows-", f"QuietDesk-Assist-{version}-Windows-"))
        and (p.name.endswith(".zip") or p.name.endswith("-Setup.exe"))
    )
    if not names:
        raise ValueError(f"No Windows packages found in {output_dir} for version {version}")
    lines = [
        hashlib.sha256((output_dir / name).read_bytes()).hexdigest() + "  " + name + "\n"
        for name in names
    ]
    checksum_path = output_dir / f"SHA256SUMS-{version}-Windows.txt"
    # Keep LF line endings on Windows for shasum verification on macOS.
    checksum_path.write_bytes("".join(lines).encode("utf-8"))
    return checksum_path


class AuthenticodeSigning:
    def __init__(self, signtool: Path, thumbprint: str, timestamp_url: str, *, release=False):
        self.signtool = signtool.resolve(strict=True)
        self.thumbprint = thumbprint.upper()
        self.release = release
        if not re.fullmatch(r"[0-9A-F]{40}", self.thumbprint):
            raise ValueError("Specify the selected code-signing certificate's 40-digit store thumbprint")
        url = urlsplit(timestamp_url)
        if url.scheme != "https" or not url.hostname or not re.fullmatch(r"https://[A-Za-z0-9.:/_-]+", timestamp_url):
            raise ValueError("Specify an HTTPS RFC 3161 timestamp URL")
        if any(character in str(self.signtool) for character in '$"\r\n'):
            raise ValueError("The signtool path contains a character reserved by Inno Setup")
        self.sign_args = ["sign", "/sha1", self.thumbprint, "/fd", "SHA256", "/tr", timestamp_url, "/td", "SHA256"]

    def inno_argument(self):
        return f"/Smanaged=$q{self.signtool}$q {' '.join(self.sign_args)} $f"

    def verify(self, path: Path):
        # PowerShell receives the path as data even when it contains shell metacharacters.
        env = {**os.environ, "QUIETDESK_SIGNED_PE": str(path), "QUIETDESK_SIGNER": self.thumbprint,
               "QUIETDESK_RELEASE_SIGNATURE": "1" if self.release else "0"}
        subprocess.run(
            ["powershell.exe", "-NoProfile", "-NonInteractive", "-Command",
             "$s = Get-AuthenticodeSignature -LiteralPath $env:QUIETDESK_SIGNED_PE; "
             "if ($s.Status -ne 'Valid' -or $s.SignatureType -ne 'Authenticode' -or "
             "$s.SignerCertificate.Thumbprint -ne $env:QUIETDESK_SIGNER -or !$s.TimeStamperCertificate) { "
             "throw ('Unexpected Authenticode signer, trust, or timestamp status: ' + $s.Status) }; "
             "if ($env:QUIETDESK_RELEASE_SIGNATURE -eq '1' -and "
             "$s.SignerCertificate.Subject -eq $s.SignerCertificate.Issuer) { "
             "throw 'Release signing requires a CA-issued publisher certificate' }"],
            env=env,
            check=True,
        )

    def sign(self, path: Path):
        subprocess.run([str(self.signtool), *self.sign_args, str(path)], check=True)
        self.verify(path)

    def sign_component(self, path: Path, expected_version: str):
        env = {**os.environ, "QUIETDESK_COMPONENT_PE": str(path), "QUIETDESK_COMPONENT_VERSION": expected_version}
        subprocess.run(
            ["powershell.exe", "-NoProfile", "-NonInteractive", "-Command",
             "$v = [Diagnostics.FileVersionInfo]::GetVersionInfo($env:QUIETDESK_COMPONENT_PE); "
             "$actual = '{0}.{1}.{2}.{3}' -f $v.FileMajorPart,$v.FileMinorPart,$v.FileBuildPart,$v.FilePrivatePart; "
             "if ($actual -ne $env:QUIETDESK_COMPONENT_VERSION) { throw ('Unexpected component version: ' + $actual) }"],
            env=env,
            check=True,
        )
        self.sign(path)


def signed_zip(source, output, directory, payloads, notices, prepare):
    with zipfile.ZipFile(source) as original, zipfile.ZipFile(output, "w", zipfile.ZIP_DEFLATED) as signed:
        if sorted(original.namelist()) != sorted((*payloads, *notices)):
            raise ValueError(f"Unexpected or duplicate members in {source}")
        for name in (*payloads, *notices):
            path = directory / name
            path.write_bytes(original.read(name))
            if name in payloads:
                prepare(path)
            signed.write(path, name)


def build_installers(
    *,
    root: Path = ROOT,
    dist_dir: Path,
    version: str,
    build: int,
    arches=("x64", "arm64"),
    iscc_path=None,
    signing=None,
    assist_dir=None,
):
    parse_version(version)
    build = build_number(build)
    iss_path = root / "windows" / "installer" / "QuietDesk.iss"
    if not iss_path.read_bytes().startswith(b"\xef\xbb\xbf"):
        raise ValueError(f"{iss_path} must start with UTF-8 BOM for Inno Setup Unicode parsing")
    compiler = find_iscc(iscc_path)
    dist_dir.mkdir(parents=True, exist_ok=True)
    created = []
    with tempfile.TemporaryDirectory(prefix=".quietdesk-inno-", dir=dist_dir) as temp_root:
        staging_root = Path(temp_root)
        for arch in arches:
            if arch not in EXPECTED_EXE_MACHINE:
                raise ValueError(f"Unsupported Windows architecture: {arch}")
            zip_path = dist_dir / f"QuietDesk-{version}-Windows-{arch}.zip"
            if not zip_path.is_file():
                raise FileNotFoundError(f"Missing portable archive required to build installer: {zip_path}")
            arch_dir = staging_root / arch
            arch_dir.mkdir(parents=True, exist_ok=True)
            exe_path = arch_dir / "QuietDesk.exe"
            expected_version = f"{version}.{build}"
            if signing is None:
                with zipfile.ZipFile(zip_path) as archive:
                    if archive.testzip() is not None:
                        raise ValueError(f"Corrupt ZIP archive: {zip_path}")
                    exe_path.write_bytes(archive.read(exe_path.name))
                    (arch_dir / "LICENSE").write_bytes(archive.read("LICENSE"))
                validate_app_executable(exe_path, arch)
            else:
                def sign_app(path):
                    validate_app_executable(path, arch)
                    signing.sign_component(path, expected_version)

                signed_zip(zip_path, staging_root / zip_path.name, arch_dir, (exe_path.name,),
                           ("LICENSE", "THIRD-PARTY-OPUS.txt"), sign_app)

            variants = [("", signing, [])]

            if assist_dir is not None:
                assist = f"QuietDesk-Assist-{version}-Windows-{arch}.zip"

                def sign_assist(path):
                    machine, subsystem, pe32_plus = inspect_pe(path)
                    expected_subsystem = 2 if path.name == "QuietDeskAssist.exe" else 3
                    if not pe32_plus or machine != EXPECTED_EXE_MACHINE[arch] or subsystem != expected_subsystem:
                        raise ValueError(f"{path}: unexpected PE architecture or subsystem")
                    signing.sign(path)

                (arch_dir / "assist").mkdir()
                signed_zip(
                    assist_dir / assist, staging_root / assist, arch_dir / "assist",
                    ("QuietDeskAssist.exe", "QuietDeskAssistKernel.exe"),
                    ("LICENSE", "THIRD-PARTY-OPUS.txt", "THIRD-PARTY.md"), sign_assist,
                )

            for suffix, signer, variant_args in variants:
                out_stage = staging_root / f"out-{arch}{suffix}"
                out_stage.mkdir()
                if signer is not None:
                    variant_args += ["/DCodeSigning=yes", signer.inno_argument()]
                subprocess.run([
                    str(compiler), "/Q", f"/DMyAppVersion={version}", f"/DMyAppBuild={build}",
                    f"/DTargetArch={arch}", f"/DBinaryPath={exe_path}", f"/DOutputDir={out_stage}",
                    f"/DRepoRoot={root}", *variant_args, str(iss_path),
                ], check=True)
                installer_name = f"QuietDesk-{version}-Windows-{arch}{suffix}-Setup.exe"
                built_installer = out_stage / installer_name
                validate_installer_executable(built_installer)
                if signer is not None:
                    signer.verify(built_installer)
                shutil.move(built_installer, staging_root / installer_name)
                created.append(dist_dir / installer_name)

        for artifact in staging_root.iterdir():
            if artifact.is_file():
                artifact.replace(dist_dir / artifact.name)
    checksum_file = write_checksums(dist_dir, version)
    return created, checksum_file


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--dist-dir", type=Path, default=Path(os.environ.get("QUIETDESK_WINDOWS_DIST_DIR", ROOT / "outputs" / "windows")))
    parser.add_argument("--version", default=None)
    parser.add_argument("--build", default=None)
    parser.add_argument("--arch", choices=["all", "x64", "arm64"], default="all")
    parser.add_argument("--iscc", type=Path, default=None)
    signing = parser.add_argument_group("optional Authenticode for standard distributions")
    signing.add_argument("--signtool", type=Path)
    signing.add_argument("--signer")
    signing.add_argument("--timestamp-url")
    signing.add_argument("--assist-dir", type=Path)
    args = parser.parse_args()

    standard_options = (args.signtool, args.signer, args.timestamp_url)
    if any(standard_options) and not all(standard_options):
        parser.error("--signtool, --signer and --timestamp-url must be supplied together")
    if args.assist_dir and not all(standard_options):
        parser.error("--assist-dir requires standard Authenticode options")

    resolved = current(ROOT)
    version = args.version or resolved["version"]
    build = int(args.build) if args.build is not None else resolved["build"]
    arches = ("x64", "arm64") if args.arch == "all" else (args.arch,)
    try:
        standard = AuthenticodeSigning(*standard_options, release=True) if all(standard_options) else None
        installers, checksum_file = build_installers(
            root=ROOT,
            dist_dir=args.dist_dir.resolve(),
            version=version,
            build=build,
            arches=arches,
            iscc_path=args.iscc,
            signing=standard,
            assist_dir=args.assist_dir,
        )
        for path in [*installers, checksum_file]:
            print(path)
    except (KeyError, ValueError, OSError, zipfile.BadZipFile, subprocess.CalledProcessError) as error:
        parser.exit(1, f"Windows installer packaging failed: {error}\n")


if __name__ == "__main__":
    main()
