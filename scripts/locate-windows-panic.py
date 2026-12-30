"""Resolve a Windows Rust panic marker locally using the matching source archive."""
import argparse
import json
from pathlib import Path
import sys


def fnv(data, initial=2166136261):
    for byte in data:
        initial = (initial ^ byte) * 16777619 & 0xFFFFFFFF
    return initial


def candidates(root, marker):
    # Matches site_id in windows/app/src/win/crash_report.rs. Keep all matches
    # because a 32-bit marker can collide. Early previews used only the basename.
    for folder in ("windows/app/src", "windows/core/src"):
        for path in sorted((root / folder).rglob("*.rs")):
            if path.is_symlink() or not path.is_file() or not path.resolve().is_relative_to(root):
                continue
            seed = fnv(path.relative_to(root / "windows").as_posix().encode("utf-8"))
            legacy = fnv(path.name.encode("utf-8"))
            with path.open("rb") as source:
                for index, _ in enumerate(source, 1):
                    line = index.to_bytes(4, "little")
                    if fnv(line, seed) == marker or fnv(line, legacy) == marker:
                        yield f"{path.relative_to(root).as_posix()}:{index}"


def report_marker(path, root):
    # Read only a bounded local file. Ignore performance data, paths and every
    # other value outside the four fields below, including any claimed source.
    with path.open("rb") as file:
        data = file.read(1024 * 1024 + 1)
    if len(data) > 1024 * 1024:
        raise ValueError("oversized report")
    item = json.loads(data)["latestIncident"]
    if item["kind"] != "panic" or type(item["site"]) is not int or type(item["build"]) is not int:
        raise ValueError("no panic marker")
    metadata = json.loads((root / "version.json").read_bytes())
    if (item["version"], item["build"]) != (metadata["version"], metadata["build"]):
        raise ValueError("version mismatch")
    return item["site"]


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--site", help="decimal site from a counter, or hexadecimal with a 0x prefix")
    mode.add_argument("--report", type=Path, help="locally exported Windows report for this version and build")
    parser.add_argument("--source", type=Path, default=Path(__file__).resolve().parents[1], help="matching extracted source root")
    args = parser.parse_args(argv)
    try:
        root = args.source.resolve()
        marker = int(args.site, 0) if args.site is not None else report_marker(args.report, root)
        if not 0 < marker <= 0xFFFFFFFF or not (root / "windows/app/src").is_dir():
            raise ValueError("invalid marker or root")
        locations = list(candidates(root, marker))
    except (ValueError, OSError, RuntimeError, KeyError, TypeError):
        parser.error("Check the marker, report format and matching source version and build.")
    if not locations:
        print("No match in the application sources. Check the exact build or its dependencies.", file=sys.stderr)
        return 1
    print(f"Candidate locations ({len(locations)}). Verify the exact revision and incident stage.", file=sys.stderr)
    for location in locations:
        print(location)
    return 0


if __name__ == "__main__":
    sys.exit(main())
