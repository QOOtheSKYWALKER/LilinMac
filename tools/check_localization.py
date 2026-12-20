#!/usr/bin/env python3
"""Localization completeness check (v0.5.0).

Verifies, without building the app:
  - every Resources/<lang>.lproj has the same key set as en.lproj
    (Localizable.strings and InfoPlist.strings), no duplicate keys
  - placeholders (%1$d, %2$@, ...) match en in count and type
  - every L("...") key used in the Swift sources exists in en
  - Info.plist CFBundleLocalizations declares exactly the
    Resources/<lang>.lproj languages (without the declaration,
    System Settings' per-app language list does not offer them)
  - no Japanese string literal remains in the Swift sources
    (comments and the speaker-name device check are exempt)

Usage: python3 tools/check_localization.py
Exit code 0 = all checks passed.
"""
import pathlib
import plistlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
ENTRY = re.compile(r'^"((?:[^"\\]|\\.)*)"\s*=\s*"((?:[^"\\]|\\.)*)";\s*$')
PLACEHOLDER = re.compile(r'%(?:(\d+)\$)?([@difuUxXoeEfFgGaAcCsSp%])')
JAPANESE = re.compile(r'[぀-ヿ一-鿿]')
# Device-detection strings are not UI text; do not localize them.
EXEMPT_LITERALS = {"スピーカー"}

errors = []


def parse_strings(path):
    entries = {}
    in_comment = False
    for lineno, raw in enumerate(
            path.read_text(encoding="utf-8").splitlines(), 1):
        line = raw.strip()
        if in_comment:
            if "*/" in line:
                in_comment = False
                line = line.split("*/", 1)[1].strip()
            else:
                continue
        if line.startswith("/*"):
            if "*/" not in line[2:]:
                in_comment = True
                continue
            line = line.split("*/", 1)[1].strip()
        if not line:
            continue
        m = ENTRY.match(line)
        if not m:
            errors.append(f"{path}:{lineno}: unparsable line: {line!r}")
            continue
        key, value = m.group(1), m.group(2)
        if key in entries:
            errors.append(f"{path}:{lineno}: duplicate key {key!r}")
        entries[key] = value
    return entries


def placeholders(value):
    return sorted((int(n or 0), t) for n, t in PLACEHOLDER.findall(value)
                  if t != "%")


lprojs = sorted((ROOT / "Resources").glob("*.lproj"))
if not any(p.name == "en.lproj" for p in lprojs):
    errors.append("Resources/en.lproj is missing (fallback language)")

# CFBundleLocalizations must declare exactly the shipped .lproj
# languages: the .lproj folders alone did not make System
# Settings offer a per-app language choice (v0.5.0, first build).
try:
    with open(ROOT / "Info.plist", "rb") as f:
        declared = plistlib.load(f).get("CFBundleLocalizations")
except Exception as e:
    declared = None
    errors.append(f"Info.plist could not be read: {e}")
shipped = sorted(p.name[:-len(".lproj")] for p in lprojs)
if declared is None:
    errors.append(
        "Info.plist has no CFBundleLocalizations; declare "
        f"{shipped} so the per-app language setting offers them")
elif sorted(declared) != shipped:
    errors.append(
        f"Info.plist CFBundleLocalizations {sorted(declared)} "
        f"does not match shipped .lproj languages {shipped}")

for table in ("Localizable.strings", "InfoPlist.strings"):
    parsed = {}
    for lproj in lprojs:
        path = lproj / table
        if not path.exists():
            errors.append(f"{path} is missing")
            continue
        parsed[lproj.name] = parse_strings(path)
    base = parsed.get("en.lproj", {})
    for name, entries in parsed.items():
        if name == "en.lproj":
            continue
        for key in sorted(set(base) - set(entries)):
            errors.append(f"{name}/{table}: missing key {key!r}")
        for key in sorted(set(entries) - set(base)):
            errors.append(f"{name}/{table}: extra key {key!r}")
        for key in sorted(set(base) & set(entries)):
            if placeholders(base[key]) != placeholders(entries[key]):
                errors.append(
                    f"{name}/{table}: placeholder mismatch for {key!r}: "
                    f"en={placeholders(base[key])} "
                    f"{name}={placeholders(entries[key])}")

en_keys = set()
en_localizable = ROOT / "Resources/en.lproj/Localizable.strings"
if en_localizable.exists():
    en_keys = set(parse_strings(en_localizable))

used_keys = set()
for swift in sorted((ROOT / "Sources/LilinMac").glob("*.swift")):
    for lineno, line in enumerate(
            swift.read_text(encoding="utf-8").splitlines(), 1):
        code = line.split("//")[0]
        used_keys.update(re.findall(r'L\("([^"]+)"\)', code))
        for literal in re.findall(r'"((?:[^"\\]|\\.)*)"', code):
            if JAPANESE.search(literal) and literal not in EXEMPT_LITERALS:
                errors.append(
                    f"{swift.name}:{lineno}: Japanese literal remains: "
                    f"{literal!r}")

for key in sorted(used_keys - en_keys):
    errors.append(f"Swift uses L({key!r}) but en.lproj has no such key")
for key in sorted(en_keys - used_keys):
    errors.append(f"en.lproj key {key!r} is not used in Swift")

if errors:
    print("localization check FAILED:")
    for e in errors:
        print(" -", e)
    sys.exit(1)
print(f"localization check: all passed "
      f"({len(en_keys)} keys, {len(lprojs)} languages)")
