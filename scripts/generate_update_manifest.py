#!/usr/bin/env python3
"""Generate update_manifest.json for the two-tier updater.

Tier 1 (hot-swappable) files are listed with sha256 and size so the app can
verify and atomically swap them at runtime. Tier 2 (native binary) updates are
triggered by minBinaryVersion in this manifest.
"""
import hashlib
import json
import os
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
version = os.environ.get("VERSION") or (sys.argv[1] if len(sys.argv) > 1 else "1.1.0")

TIER1 = [
    "da_bridge.py",
    "config.js",
    "parser.js",
    "deepseek.js",
    "main.js",
]

# Rootfs bootstrap scripts, if present.
scripts_dir = ROOT / "scripts"
if scripts_dir.is_dir():
    for path in sorted(scripts_dir.glob("*.sh")):
        TIER1.append(f"scripts/{path.name}")

# Any HTML/CSS/JS UI assets at the repository root.
for pattern in ("*.html", "*.css"):
    for path in sorted(ROOT.glob(pattern)):
        TIER1.append(path.name)

# De-duplicate while keeping order.
seen = set()
unique = []
for item in TIER1:
    if item not in seen:
        seen.add(item)
        unique.append(item)
TIER1 = unique

RESTART_REQUIRED = {
    "da_bridge.py",
}


def sha256_file(path):
    digest = hashlib.sha256()
    with open(path, "rb") as fh:
        for chunk in iter(lambda: fh.read(65536), b""):
            digest.update(chunk)
    return digest.hexdigest()


files = []
for rel in TIER1:
    path = ROOT / rel
    if not path.is_file():
        continue
    files.append({
        "id": Path(rel).stem.replace(".", "_"),
        "remotePath": rel,
        "localRelPath": rel,
        "sha256": sha256_file(path),
        "size": path.stat().st_size,
        "restartRequired": rel in RESTART_REQUIRED or rel.endswith(".sh"),
    })

manifest = {
    "appVersion": version,
    "manifestVersion": 1,
    "minBinaryVersion": version,
    "files": files,
}

out = ROOT / "update_manifest.json"
with open(out, "w", encoding="utf-8") as fh:
    json.dump(manifest, fh, indent=2)
    fh.write("\n")
print(f"Wrote {out} with {len(files)} Tier 1 entries for v{version}")