#!/usr/bin/env python3
"""Sync Localizable.xcstrings with the strings in the last Mac build and fail on any gap.

Reads build/dd-mac (Digues Mac.build) by default: adds new keys, preserves existing keys
unless --prune is passed, and lists every key without a translated value in each app language.
"""

import argparse
import json
import pathlib
import shutil
import subprocess
import sys
import tempfile

ROOT = pathlib.Path(__file__).resolve().parent.parent
CATALOG = ROOT / "Shared/Localizable.xcstrings"
LANGUAGES = "ca es eu gl oc fr it ro pt de nl pl tr id vi hi zh-Hans zh-Hant ja uk ru ko ar fa".split()

parser = argparse.ArgumentParser(description="Sync and validate Shared/Localizable.xcstrings for Digues Mac.")
parser.add_argument(
    "--prune",
    action="store_true",
    help="Remove keys marked stale after syncing with build/dd-mac.",
)
args = parser.parse_args()

stringsdata = [
    str(p)
    for p in (ROOT / "build/dd-mac").rglob("*.stringsdata")
    if "/Digues Mac.build/" in str(p) and "/Debug" in str(p) and "Tests" not in str(p)
]
if not stringsdata:
    sys.exit("Missing .stringsdata: build the Mac app (build/dd-mac) first.")

before_data = json.loads(CATALOG.read_text())
before = before_data["strings"]
order = {key: i for i, key in enumerate(before)}

with tempfile.TemporaryDirectory() as tmp:
    temp_catalog = pathlib.Path(tmp) / CATALOG.name
    shutil.copy2(CATALOG, temp_catalog)
    subprocess.run(["xcrun", "xcstringstool", "sync", str(temp_catalog), "--stringsdata", *stringsdata], check=True)
    catalog = json.loads(temp_catalog.read_text())

strings = catalog["strings"]
added = [k for k in strings if k not in order]
if args.prune:
    removed = [k for k, v in strings.items() if v.get("extractionState") == "stale"]
    for key in removed:
        del strings[key]
else:
    removed = []
    for k, v in list(strings.items()):
        if v.get("extractionState") == "stale" and k in before:
            strings[k] = before[k]

catalog["strings"] = {k: strings[k] for k in sorted(strings, key=lambda k: (order.get(k, len(order)), k))}
if catalog != before_data:
    CATALOG.write_text(json.dumps(catalog, ensure_ascii=False, indent=2, separators=(",", " : ")) + "\n")


def translated(unit):
    return unit is not None and ("stringUnit" not in unit or unit["stringUnit"].get("state") == "translated")


missing = {}
for key, entry in catalog["strings"].items():
    if entry.get("shouldTranslate") is False:
        continue
    gaps = [lang for lang in LANGUAGES if not translated(entry.get("localizations", {}).get(lang))]
    if gaps:
        missing[key] = gaps

for key in added:
    print(f"added: {key!r}")
for key in removed:
    print(f"removed (unused): {key!r}")
for key, gaps in missing.items():
    print(f"untranslated: {key!r} -> {' '.join(gaps)}")
if missing:
    sys.exit(f"{len(missing)} strings lack translations. Translate them into every language above.")
print("All strings are translated.")
