#!/usr/bin/env python3
import json
import os
import sys
from datetime import date
from pathlib import Path

version = os.environ.get("VERSION") or (sys.argv[1] if len(sys.argv) > 1 else "")
if not version:
    raise SystemExit("VERSION is required")

path = "source.json"
with open(path, encoding="utf-8") as fh:
    data = json.load(fh)

app = data["apps"][0]

# Prefer an explicit size override; otherwise measure the built IPA if present.
size = 0
env_size = os.environ.get("IPA_SIZE")
if env_size:
    try:
        size = int(env_size)
    except ValueError:
        size = 0
else:
    ipa_name = f"DeepSeekAgent-{version}.ipa"
    for candidate in (Path(ipa_name), Path("DeepSeekAgent.ipa"), Path("build") / ipa_name, Path("output") / ipa_name, Path("build") / "DeepSeekAgent.ipa"):
        if candidate.is_file():
            size = candidate.stat().st_size
            break

version_entry = {
    "version": version,
    "date": date.today().isoformat(),
    "localizedDescription": "Version " + version + ". In-app updater and wait download install commands. Renamed legacy agent references to DeepSeek Agent. Hardened workspace reset and path protection. Core and bridge files now survive workspace reset.",
    "downloadURL": f"https://github.com/tbhidkwhy379/deepseek-ios-agent/releases/download/v{version}/DeepSeekAgent-{version}.ipa",
    "size": size,
}

if app["versions"] and app["versions"][0].get("version") == version:
    app["versions"][0] = version_entry
else:
    app["versions"].insert(0, version_entry)

with open(path, "w", encoding="utf-8") as fh:
    json.dump(data, fh, indent=2)
    fh.write("\n")
