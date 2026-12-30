#!/usr/bin/env python3
"""Generate the checked-in Swift and Rust bindings for the desktop wire registry."""
import argparse
import json
import re
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
REGISTRY = ROOT / "protocol/registry.json"


def numbered(items, maximum):
    ids = [item["id"] for item in items]
    if len(ids) != len(set(ids)) or any(type(number) is not int or not 1 <= number <= maximum for number in ids):
        raise ValueError("duplicate or out-of-range wire number")
    for language in ("swift", "rust"):
        names = [item[language] for item in items if item[language] is not None]
        if len(names) != len(set(names)) or any(not re.fullmatch(r"[A-Za-z][A-Za-z0-9]*", name) for name in names):
            raise ValueError(f"duplicate or invalid {language} wire name")
    return sorted(items, key=lambda item: item["id"])


def swift_enum(name, declaration, items):
    return f"public enum {name}: {declaration} {{\n" + "".join(
        f'    case {item["swift"]} = {item["id"]}\n' for item in items
    ) + "}"


def rust_enum(name, representation, traits, items):
    return f"#[derive({traits})]\n#[repr({representation})]\npub enum {name} {{\n" + "".join(
        f'    {item["rust"]} = {item["id"]},\n' for item in items
    ) + "}"


def bindings(registry):
    messages = numbered(registry["messages"], 255)
    capabilities = numbered(registry["capabilities"], 65535)
    offer_limit = next(item["max_payload_bytes"] for item in messages if item["swift"] == "capabilityOffer")
    if len(capabilities) * 2 > offer_limit:
        raise ValueError("capability registry no longer fits in an offer")
    rust_messages = [item for item in messages if item["rust"] is not None]
    rust_dispatch = "".join(f'            {item["id"]} => Some(Self::{item["rust"]}),\n' for item in rust_messages)
    python_kinds = "".join(f'    {item["id"]}: "{item["swift"]}",\n' for item in messages)
    return {
        "scripts/analyze-performance.py": "MESSAGE_KINDS = {\n" + python_kinds + "}",
        "Sources/QuietDeskCore/Protocol.swift": swift_enum("MessageKind", "UInt8, Sendable", messages),
        "windows/core/src/wire.rs": rust_enum("MessageKind", "u8", "Clone, Copy, Debug, PartialEq, Eq, Hash", rust_messages)
        + "\n\nimpl MessageKind {\n    pub fn from_number(number: u8) -> Option<Self> {\n        match number {\n"
        + rust_dispatch + "            _ => None,\n        }\n    }\n}",
        "Sources/QuietDeskCore/SessionCapabilities.swift": swift_enum("SessionCapability", "UInt16, CaseIterable, Sendable", capabilities)
        + f"\n\nprivate let maximumCapabilityOfferBytes = {offer_limit}",
        "windows/core/src/capabilities.rs": rust_enum("SessionCapability", "u16", "Clone, Copy, Debug, Eq, Ord, PartialEq, PartialOrd",
                                                  [item for item in capabilities if item["rust"] is not None])
        + f"\n\nconst MAXIMUM_CAPABILITY_OFFER_BYTES: usize = {offer_limit};",
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--write", action="store_true", help="refresh checked-in bindings")
    args = parser.parse_args()
    for relative, contents in bindings(json.loads(REGISTRY.read_text())).items():
        path = ROOT / relative
        old = path.read_text()
        prefix = "#" if path.suffix == ".py" else "//"
        start, end = f"{prefix} BEGIN WIRE REGISTRY", f"{prefix} END WIRE REGISTRY"
        new, count = re.subn(f"{start}.*?{end}", f"{start}\n{contents}\n{end}", old, flags=re.S)
        if count != 1:
            parser.exit(1, f"Missing or repeated registry markers in {relative}\n")
        if args.write:
            path.write_text(new)
        elif new != old:
            parser.exit(1, f"Wire registry drift in {relative}. Run {Path(__file__).name} --write\n")


if __name__ == "__main__":
    try:
        main()
    except ValueError as error:
        raise SystemExit(str(error)) from error
