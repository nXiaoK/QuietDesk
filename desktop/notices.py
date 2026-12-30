"""Collect runtime dependency notices for the offline desktop distribution."""
from collections import defaultdict
import json
from pathlib import Path
import subprocess
import sys

DESKTOP = Path(__file__).resolve().parent


def runtime_packages(target):
    raw = subprocess.check_output(
        ["cargo", "metadata", "--format-version", "1", "--locked", "--filter-platform", target],
        cwd=DESKTOP.parent / "windows",
    )
    metadata = json.loads(raw)
    packages = {p["id"]: p for p in metadata["packages"]}
    graph = {n["id"]: n["deps"] for n in metadata["resolve"]["nodes"]}
    pending = [next(key for key, p in packages.items() if p["name"] == "quietdesk-workspace")]
    visited = set()
    while pending:
        key = pending.pop()
        if key in visited:
            continue
        visited.add(key)
        for dependency in graph[key]:
            if any(d["kind"] is None for d in dependency["dep_kinds"]):
                pending.append(dependency["pkg"])
        if (packages[key]["source"] or "").startswith("registry+"):
            yield packages[key]


def notices(target):
    yield (DESKTOP / "dist/workspace-licenses.md").read_text(encoding="utf-8")
    yield "## shadcn/ui\n\n" + (DESKTOP / "SHADCN-LICENSE.md").read_text(encoding="utf-8")
    yield "# Rust components"
    licenses = defaultdict(list)
    for package in sorted(runtime_packages(target), key=lambda p: (p["name"], p["version"])):
        name, version = package["name"], package["version"]
        source = f"https://crates.io/crates/{name}/{version}"
        label = f"{name} {version}"
        yield f"{label} · {package['license'] or 'see source'} · {source}"
        root = Path(package["manifest_path"]).parent
        for file in sorted(root.iterdir()):
            if file.is_symlink() or not file.is_file():
                continue
            if file.name.lower().startswith(("license", "licence", "copying", "notice", "copyright")):
                content = file.read_text(encoding="utf-8", errors="replace").strip()
                if content:
                    licenses[content].append(label)
    for content, names in licenses.items():
        yield "## " + ", ".join(names) + "\n\n" + content


if __name__ == "__main__":
    print("\n\n".join(notices(sys.argv[1])))
