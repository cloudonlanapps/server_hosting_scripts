"""packs.py — the shared packs of a uv.lock: the packages whose wheel is 100 MB
or more, for the platform this runs on.

    uv sync --frozen --no-dev [--extra …] --no-install-project --dry-run 2>&1 \
        | python3 packs.py uv.lock

reads what uv would install (its "+ name==version" lines) on stdin, finds each
package's wheel for this Python and platform in uv.lock, and prints one line
per pack:

    <id> <name> <version> <wheel URL> sha256:<hex>

where <id> is <name>-<version>-<first 12 hex of the wheel's sha256>, e.g.
torch-2.15.0-6d8c86f4e33a. The same wheel gives the same id for any company,
project or environment on the host. Nothing is printed when there are none.

It is the one list for the image build (uv sync --no-install-package, the
_packs.pth file and /app/.packs) and for the deploy, which reads /app/.packs
and creates each pack the host does not have yet.

Exits 1 when the input is not what it expects, so a build never leaves a big
package in the venv, or out of it, by mistake.
"""

from __future__ import annotations

import os
import platform
import re
import sys
import tomllib

MIN_SIZE = 100_000_000  # bytes, as uv.lock gives a wheel's size

# manylinux's old names, and the glibc version each stands for.
LEGACY_MANYLINUX = {"manylinux1": (2, 5), "manylinux2010": (2, 12), "manylinux2014": (2, 17)}


def normalise(name: str) -> str:
    return re.sub(r"[-_.]+", "-", name).lower()


def glibc() -> tuple[int, int]:
    lib, version = platform.libc_ver()
    if lib != "glibc" or not version:
        sys.exit("ERROR: packs.py: this system has no glibc")
    major, minor = version.split(".")[:2]
    return int(major), int(minor)


def wheel_rank(filename: str, py: tuple[int, int], arch: str, libc: tuple[int, int]) -> tuple[int, ...] | None:
    """How well a wheel fits this Python and platform, higher is better, or None."""
    parts = filename[: -len(".whl")].split("-")
    if len(parts) not in (5, 6):
        return None
    pys, abis, plats = (p.split(".") for p in parts[-3:])
    cp = f"cp{py[0]}{py[1]}"

    # cp312 first, then abi3 for the newest cp3x it names, then pure Python.
    abi_rank = (-1, 0)
    for abi in abis:
        if abi == cp and cp in pys:
            abi_rank = max(abi_rank, (3, 0))
        elif abi == "abi3":
            minors = [int(p[3:]) for p in pys if re.fullmatch(rf"cp{py[0]}\d+", p) and int(p[3:]) <= py[1]]
            if minors:
                abi_rank = max(abi_rank, (2, max(minors)))
        elif abi == "none" and ({f"py{py[0]}", f"py{py[0]}{py[1]}", cp} & set(pys)):
            abi_rank = max(abi_rank, (1, 0))
    if abi_rank[0] < 0:
        return None

    plat_rank: tuple[int, int] | None = None
    for plat in plats:
        if plat == "any":
            fit = (0, 0)
        elif plat == f"linux_{arch}":
            fit = (0, 1)
        else:
            m = re.fullmatch(rf"manylinux_(\d+)_(\d+)_{arch}", plat)
            if m:
                fit = (int(m.group(1)), int(m.group(2)))
            else:
                legacy = plat[: -len(arch) - 1] if plat.endswith(f"_{arch}") else ""
                if legacy not in LEGACY_MANYLINUX:
                    continue
                fit = LEGACY_MANYLINUX[legacy]
            if fit > libc:
                continue
        plat_rank = fit if plat_rank is None else max(plat_rank, fit)
    if plat_rank is None:
        return None
    return (*abi_rank, *plat_rank)


def main() -> None:
    if len(sys.argv) != 2:
        sys.exit("usage: uv sync … --dry-run 2>&1 | python3 packs.py uv.lock")
    with open(sys.argv[1], "rb") as f:
        lock = tomllib.load(f)

    dry_run = sys.stdin.read()
    installs = re.findall(r"^ \+ ([A-Za-z0-9._-]+)==(\S+)", dry_run, re.M)
    if not installs and "Would install" not in dry_run and "Would make no changes" not in dry_run:
        sys.exit("ERROR: packs.py: no 'uv sync --dry-run' output on stdin:\n" + dry_run[:2000])

    by_key = {(normalise(p["name"]), p.get("version", "")): p for p in lock.get("package", [])}
    py = sys.version_info[:2]
    arch = platform.machine()
    libc = glibc()

    for name, version in installs:
        package = by_key.get((normalise(name), version))
        if package is None:
            sys.exit(f"ERROR: packs.py: uv would install {name}=={version}, which uv.lock does not list")
        ranked = []
        for wheel in package.get("wheels", []):
            filename = wheel["url"].rsplit("/", 1)[-1].split("#", 1)[0]
            rank = wheel_rank(filename, py, arch, libc)
            if rank is not None:
                ranked.append((rank, wheel))
        if not ranked:
            continue  # built from source, or no wheel for this platform: never a pack
        ranked.sort(key=lambda r: r[0], reverse=True)
        best = [w for r, w in ranked if r == ranked[0][0]]
        if any(w.get("size") is None for w in best):
            sys.exit(f"ERROR: packs.py: uv.lock gives no size for {name}=={version}'s wheel")
        if all(w["size"] < MIN_SIZE for w in best):
            continue
        if len(best) > 1:
            # Which one uv picks is not known here, so neither is the pack.
            sys.exit(f"ERROR: packs.py: {name}=={version} has two wheels of 100 MB or more that fit equally well")
        wheel = best[0]
        algo, _, digest = wheel.get("hash", "").partition(":")
        if algo != "sha256" or not re.fullmatch(r"[0-9a-f]{64}", digest):
            sys.exit(f"ERROR: packs.py: no sha256 for {name}=={version}'s wheel in uv.lock")
        pack_id = f"{normalise(name)}-{version}-{digest[:12]}"
        if not re.fullmatch(r"[a-z0-9][a-z0-9.+_-]*", pack_id):
            sys.exit(f"ERROR: packs.py: {pack_id!r} is not a usable folder name")
        print(pack_id, normalise(name), version, wheel["url"], f"sha256:{digest}")


if __name__ == "__main__":
    os.environ.setdefault("PYTHONIOENCODING", "utf-8")
    main()
