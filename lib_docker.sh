#!/bin/bash
# require_buildkit — stop before a build that would fail halfway.
#   The template (Dockerfile.base) uses RUN --mount and the server image a
#   build secret, and both need BuildKit. Docker without the buildx plugin
#   falls back to the legacy builder, which fails at that step with only
#   Docker's own message. DOCKER_BUILDKIT=0 asks for the legacy builder.
require_buildkit() {
    if [ "${DOCKER_BUILDKIT:-}" = 0 ]; then
        echo "ERROR: DOCKER_BUILDKIT=0 selects Docker's legacy builder, which cannot build" >&2
        echo "       these images (they need BuildKit). Unset it and run again." >&2
        return 1
    fi
    local err
    if ! err="$(docker buildx version 2>&1)"; then
        echo "ERROR: Docker's BuildKit builder (the buildx plugin) is not installed:" >&2
        echo "       ${err%%$'\n'*}" >&2
        echo "  The images are built with BuildKit. Install the plugin, then run again:" >&2
        echo "    Ubuntu's docker.io:        sudo apt install docker-buildx" >&2
        echo "    Docker's own docker-ce:    sudo apt install docker-buildx-plugin" >&2
        echo "    Docker Desktop has it already; check: docker buildx version" >&2
        return 1
    fi
}
