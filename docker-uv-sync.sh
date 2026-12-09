#!/bin/bash
# docker-uv-sync.sh [uv sync options] — the image's `uv sync`, run twice by the
# Dockerfile: once for the dependencies alone, once for the project.
#
# UV_EXTRAS (comma-separated) adds --extra for each. UV_OFFLINE set (any
# value) installs from this host's uv cache alone, never asking PyPI: for a
# day PyPI is unreachable and the cache already holds every package uv.lock
# names.
#
# Shared packs (#71): on the first run, packs.py lists the packages whose
# wheel is 100 MB or more in /app/.packs. Every run leaves them out
# (--no-install-package): without the flags uv quietly installs them into the
# venv again. _packs.pth in site-packages puts /srv/packs/<id> on sys.path for
# each, where the deploy mounts them.
#
# HOST_VENV set (use_host_venv, #71): the image gets no venv. Only /app/.packs
# is written; the deploy builds the venv on the host (host-venv-build.sh).
# UV_PROJECT_ENVIRONMENT, when set, is the venv to sync instead of /app/.venv.
set -euo pipefail

PACKS_PY=/usr/local/lib/server_hosting/packs.py
PACKS_FILE=/app/.packs

ARGS=(--frozen --no-dev)
for e in $(echo "${UV_EXTRAS:-}" | tr ',' ' '); do ARGS+=(--extra "$e"); done
[ ${#ARGS[@]} -eq 2 ] || echo "==> uv extras: ${ARGS[*]:2}"
if [ -n "${UV_OFFLINE:-}" ]; then
    echo "==> uv sync offline, from this host's cache"
    ARGS+=(--offline)
else
    unset UV_OFFLINE
fi

# The packs, once, before anything is installed: what uv would install, for
# this Python and platform, matched against uv.lock's wheels.
if [ ! -f "$PACKS_FILE" ]; then
    uv sync "${ARGS[@]}" --no-install-project --dry-run > /tmp/uv-dry-run 2>&1 \
        || { cat /tmp/uv-dry-run; echo "ERROR: uv sync --dry-run failed"; exit 1; }
    python3 -I "$PACKS_PY" /app/uv.lock < /tmp/uv-dry-run > "$PACKS_FILE.new"
    mv "$PACKS_FILE.new" "$PACKS_FILE"
    rm -f /tmp/uv-dry-run
fi
while read -r id name _rest; do
    [ -n "$id" ] || continue
    echo "==> pack $id: left out of the venv, at /srv/packs/$id"
    ARGS+=(--no-install-package "$name")
done < "$PACKS_FILE"

if [ -n "${HOST_VENV:-}" ]; then
    echo "==> use_host_venv: no venv in the image; the deploy builds it on the host"
    exit 0
fi

uv sync "${ARGS[@]}" "$@"

# The packs on sys.path. Written after every sync, so it always matches
# /app/.packs; absent when there are none.
SITE="$("${UV_PROJECT_ENVIRONMENT:-/app/.venv}/bin/python" -c 'import sysconfig; print(sysconfig.get_paths()["purelib"])')"
if [ -s "$PACKS_FILE" ]; then
    cut -d' ' -f1 "$PACKS_FILE" | sed 's|^|/srv/packs/|' > "$SITE/_packs.pth"
else
    rm -f "$SITE/_packs.pth"
fi
