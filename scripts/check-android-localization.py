#!/usr/bin/env python3
"""Check Android language coverage and reject hardcoded Chinese Java strings."""
from pathlib import Path
import re
import sys
from xml.etree import ElementTree

MAIN = Path(__file__).resolve().parents[1] / "android/app/src/main"
HAN = re.compile(r"[\u3400-\u4dbf\u4e00-\u9fff\uf900-\ufaff\U00020000-\U000323af]")
TOKEN = re.compile(r"""//[^\r\n]*|/\*.*?\*/|'(?:\\.|[^'\\])*'|""" +
                   r'"""(?:\\.|(?!""").)*"""|"(?:\\.|[^"\\])*"', re.S)
FORMAT = re.compile(r"%(?:%|(?:\d+\$)?[-#+ 0,(<]*\d*(?:\.\d+)?(?:[tT])?[a-zA-Z])")


def resources(folder, errors):
    strings = {}
    for file in sorted((MAIN / "res" / folder).glob("*.xml")):
        for element in ElementTree.parse(file).getroot():
            if element.tag == "item" and element.get("type") == "string":
                errors.append(f"{file}: use a named <string> instead of an alias")
            if element.tag != "string":
                continue
            key = element.attrib["name"]
            if key in strings:
                errors.append(f"{file}: duplicate {key}")
            value = "".join(element.itertext())
            if folder == "values-en" and HAN.search(value):
                errors.append(f"{file}: untranslated {key}")
            strings[key] = value
    return strings


def placeholders(value):
    tokens = FORMAT.findall(value)
    # Indexed arguments may be reordered by translators. Implicit ones may not.
    return sorted(t for t in tokens if "$" in t), [t for t in tokens if "$" not in t]


def main():
    errors = []
    default = resources("values", errors)
    for folder in ("values-zh", "values-en"):
        other = resources(folder, errors)
        for key in sorted(default.keys() ^ other.keys()):
            errors.append(f"{folder}: {'missing' if key in default else 'unexpected'} {key}")
        for key in sorted(default.keys() & other.keys()):
            if folder == "values-zh" and default[key] != other[key]:
                errors.append(f"{folder}: Chinese mirror differs for {key}")
            if placeholders(default[key]) != placeholders(other[key]):
                errors.append(f"{folder}: format arguments differ for {key}")
    files = sorted((MAIN / "java").rglob("*.java"))
    for file in files:
        source = re.sub(r"\\u+([0-9a-fA-F]{4})", lambda m: chr(int(m[1], 16)),
                        file.read_text(encoding="utf-8"))
        for token in TOKEN.finditer(source):
            if token[0].startswith('"') and HAN.search(token[0]):
                line = source.count("\n", 0, token.start()) + 1
                errors.append(f"{file.relative_to(MAIN)}:{line}: hardcoded Chinese string")
    if errors:
        print("\n".join(errors), file=sys.stderr)
        return 1
    print(f"Android: {len(default)} strings per locale, Chinese mirror and formats match. "
          f"No hardcoded Chinese strings in {len(files)} Java files.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
