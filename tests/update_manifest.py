"""Regenerate tests/feature_manifest.json after a DELIBERATE change to the app's features.

    python3 tests/update_manifest.py

Never run it just to make a failing test pass: a missing name usually means a feature was lost.
"""
import json
from inventory import MANIFEST, SCRIPT, extract

names = extract(SCRIPT.read_text())
MANIFEST.write_text(json.dumps(names, indent=1, ensure_ascii=False) + '\n')
print({kind: len(items) for kind, items in names.items()})
