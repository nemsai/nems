#!/usr/bin/env python3
"""Converts herdr's agent detection manifests (TOML) into the JSON bundle NemsAgents loads.

herdr (https://github.com/herdrdev/herdr) is licensed under Apache-2.0; its manifests are
redistributed unchanged in content. Usage:

    ./Scripts/import-herdr-manifests.py /path/to/herdr
"""
import json
import pathlib
import sys
import tomllib

herdr = pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else "/tmp/herdr")
source = herdr / "src/detect/manifests"
target = pathlib.Path(__file__).resolve().parent.parent / "Sources/NemsAgents/Resources"

manifests = []
for path in sorted(source.glob("*.toml")):
    with path.open("rb") as handle:
        manifests.append(tomllib.load(handle))

target.mkdir(parents=True, exist_ok=True)
(target / "AgentManifests.json").write_text(json.dumps({"source": "herdr", "manifests": manifests}, ensure_ascii=False, indent=1))
(target / "HERDR-LICENSE.txt").write_text((herdr / "LICENSE").read_text())
print(f"Imported {len(manifests)} manifests into {target}")
