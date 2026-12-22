#!/usr/bin/env python3
"""Écrit dans un dossier la liste que l'app lit : index.json (avec l'empreinte de chaque script) et les scripts.

    python3 outils/extensions.py <dossier>
"""
import hashlib, json, pathlib, shutil, sys

source = pathlib.Path(__file__).resolve().parent.parent / "extensions"
target = pathlib.Path(sys.argv[1])
target.mkdir(parents=True, exist_ok=True)
entries = json.loads((source / "extensions.json").read_text())
for entry in entries:
    script = source / entry["script"]
    entry["sha256"] = hashlib.sha256(script.read_bytes()).hexdigest()
    shutil.copy(script, target)
shutil.copy(source / "README.md", target)
index = {"format": 1, "name": "Extensions de Sillon", "extensions": entries}
(target / "index.json").write_text(json.dumps(index, ensure_ascii=False, indent=2) + "\n")
