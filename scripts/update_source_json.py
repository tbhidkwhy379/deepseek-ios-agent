#!/usr/bin/env python3
import json
import os
import sys
from datetime import date

version = os.environ.get("VERSION") or (sys.argv[1] if len(sys.argv) > 1 else "")
if not version:
    raise SystemExit("VERSION is required")

path = "source.json"
with open(path, encoding="utf-8") as fh:
    data = json.load(fh)

app = data["apps"][0]
version_entry = {
    "version": version,
    "date": date.today().isoformat(),
    "localizedDescription": "Version " + version + ". In-app updater and wait download install commands. Renamed legacy agent references to DeepSeek Agent. Hardened workspace reset and path protection. Core and bridge files now survive workspace reset.",
    "downloadURL": f"https://github.com/tbhidkwhy379/deepseek-ios-agent/releases/download/v{version}/DeepSeekAgent-{version}.ipa",
    "size": 0,
}

if app["versions"] and app["versions"][0].get("version") == version:
    app["versions"][0] = version_entry
else:
    app["versions"].insert(0, version_entry)

with open(path, "w", encoding="utf-8") as fh:
    json.dump(data, fh, indent=2)
    fh.write("\n")
PY