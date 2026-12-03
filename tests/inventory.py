"""Shared helpers: extract the names a script defines (Python helper, viewer JS/HTML, bash)."""
import re
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[1] / 'audiocover.sh'
MANIFEST = Path(__file__).resolve().parent / 'feature_manifest.json'


def sections(source):
    py = source.split("cat <<'PYEOF'\n", 1)[1].split('\nPYEOF', 1)[0]
    html = source.split("cat <<'HTMLEOF'\n", 1)[1].split('\nHTMLEOF', 1)[0]
    return py, html


def extract(source):
    py, html = sections(source)
    script = re.findall(r'<script>(.*?)</script>', html, re.S)[-1]
    return {
        'python': sorted(set(re.findall(r'^\s*(?:async\s+)?def (\w+)', py, re.M) + re.findall(r'^class (\w+)', py, re.M))),
        'javascript': sorted(set(re.findall(r'^\s*(?:async\s+)?function (\w+)', script, re.M))),
        'bash': sorted(set(re.findall(r'^(\w+)\(\) \{', source, re.M))),
        'html_ids': sorted(set(re.findall(r'id="([\w-]+)"', html))),
        'api_routes': sorted(set(re.findall(r'"(/api/[\w/-]+)"', py))),
    }
