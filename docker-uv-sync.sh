#!/bin/sh
# docker-uv-sync.sh [uv sync options] — the image's `uv sync`, run twice by the
# Dockerfile: once for the dependencies alone, once for the project.
#
# UV_EXTRAS (comma-separated) adds --extra for each. UV_OFFLINE set (any
# value) installs from this host's uv cache alone, never asking PyPI: for a
# day PyPI is unreachable and the cache already holds every package uv.lock
# names.
set -e
EXTRA_ARGS=""
for e in $(echo "${UV_EXTRAS:-}" | tr ',' ' '); do EXTRA_ARGS="$EXTRA_ARGS --extra $e"; done
[ -z "$EXTRA_ARGS" ] || echo "==> uv extras:$EXTRA_ARGS"
if [ -n "${UV_OFFLINE:-}" ]; then
    echo "==> uv sync offline, from this host's cache"
    # shellcheck disable=SC2086
    exec uv sync --frozen --no-dev $EXTRA_ARGS --offline "$@"
fi
# shellcheck disable=SC2086
exec env -u UV_OFFLINE uv sync --frozen --no-dev $EXTRA_ARGS "$@"
