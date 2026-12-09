"""Remove every emSign root from the app's certifi bundle.

Run with the app's own Python (/app/.venv/bin/python) after `uv sync`.
certifi follows Mozilla, which still trusts emSign Root CA - G1; the hosts
distrust every emSign root (eMudhra CA incident, October 2026), and so does
the image. Exits non-zero if the bundle cannot be read, if an emSign root is
left, or if the trimmed bundle no longer loads.
"""

import os
import re
import ssl
import sys
import tempfile

try:
    import certifi
except ModuleNotFoundError:
    # A server that does not use certifi checks TLS against the system store,
    # which base0 already purged. Nothing to patch.
    print("certifi is not installed; nothing to patch")
    sys.exit(0)

path = certifi.where()
with open(path, encoding="ascii") as f:
    bundle = f.read()

# One entry: its "# ..." header lines, then the PEM block.
entry = re.compile(
    r"((?:#[^\n]*\n)+)(-----BEGIN CERTIFICATE-----\n.*?\n-----END CERTIFICATE-----\n)",
    re.S,
)
entries = entry.findall(bundle)
if not entries or len(entries) != bundle.count("-----BEGIN CERTIFICATE-----"):
    sys.exit(f"ERROR: could not parse {path}")

dropped = [h for h, _ in entries if "emsign" in h.lower()]
kept = "\n".join(h + pem for h, pem in entries if "emsign" not in h.lower())
# A new file that replaces the old one, never a rewrite in place: in a venv
# hard-linked from a uv cache, the old file is the cache's too, and every other
# venv's (#71).
fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path), prefix=".cacert.", suffix=".pem")
with os.fdopen(fd, "w", encoding="ascii") as f:
    f.write(kept)
os.chmod(tmp, 0o644)
os.replace(tmp, path)

with open(path, encoding="ascii") as f:
    if "emsign" in f.read().lower():
        sys.exit("ERROR: an emSign root is still in the certifi bundle")
ssl.create_default_context(cafile=path)

for header in dropped:
    label = re.search(r'# Label: "([^"]*)"', header)
    print("removed", label.group(1) if label else header.splitlines()[0])
print(f"certifi {certifi.__version__}: {len(entries) - len(dropped)} roots, no emSign")
