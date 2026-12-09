#!/bin/bash
# host-venv-build.sh — build the host venv at $UV_PROJECT_ENVIRONMENT, from
# this image's /app (pyproject.toml, uv.lock, the code, /app/.packs). Run by
# lib_host_venv.sh in a one-off container of the new image, with the host's
# folder mounted at /srv/pyenv and UV_CACHE_DIR in it, so the venv is
# hard-linked from the cache. The project is installed editable.
set -euo pipefail
: "${UV_PROJECT_ENVIRONMENT:?}"
cd /app
docker-uv-sync.sh
"$UV_PROJECT_ENVIRONMENT/bin/python" -I /usr/local/lib/server_hosting/distrust-emsign-certifi.py
