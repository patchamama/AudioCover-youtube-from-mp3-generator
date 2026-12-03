"""Regenerate tests/web_manifest.json after a DELIBERATE change to the web edition's features.

    python3 tests/update_web_manifest.py
"""
import json
import test_web_inventory as t

t.MANIFEST.write_text(json.dumps(t.NAMES, indent=1) + "\n")
print({k: len(v) for k, v in t.NAMES.items()})
