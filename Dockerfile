# syntax=docker/dockerfile:1
#
# The deploy's image: base0 (Dockerfile.base, built by refresh-base.sh), the
# server's system tools (its repo's sys_tools.lock) and the server's code.
#
# deploy.sh passes BASE_IMAGE, base0's tag, and builds base0 first if this
# host does not have it.
#
# Built in steps that change at different rates, so a deploy rebuilds only
# what moved. Each step copies only the files it needs from the checkout, so
# Docker reuses it while they are unchanged:
#   base0
#   sys_tools.lock                 rebuilt when sys_tools.lock changes
#   pyproject.toml + uv.lock       rebuilt when either changes
#   the code and the project       rebuilt when the commit changes
#   the certifi fix, entrypoint
# uv.lock changes more often than sys_tools, so the uv step comes after the
# apt step. A redeploy of the same commit is a cache hit throughout.
ARG BASE_IMAGE

# ── The source, at one commit ───────────────────────────────────────────────
FROM ${BASE_IMAGE} AS src

# DEPLOY_ID is the commit being deployed, which deploy.sh resolves from the
# branch or tag before building: the cache key for this stage, so the same
# commit is never fetched twice and a new one always is. (It was once a
# timestamp that rebuilt everything on every deploy.) Without it, REPO_BRANCH
# is fetched as it stands.
ARG DEPLOY_ID=
ARG REPO_BRANCH=
ARG GIT_URL

# For private repos the token arrives as a BuildKit secret mounted at
# /run/secrets/gh_token, not as a build arg. A build arg is substituted into
# the RUN instruction itself, so the token ends up in BuildKit's output and in
# `docker history` for the resulting image — readable by anyone who can pull
# it. The secret is a tmpfs file that exists only for this RUN and enters no
# layer, and it reaches git through an askpass helper, never a URL: so it is
# in no command line and never written to /app/.git/config.
#
# The ref may be a branch, a tag, or a full or short commit id. A shallow fetch
# of it works for all but a short id, which falls back to a full fetch.
RUN --mount=type=secret,id=gh_token \
    if [ -z "$GIT_URL" ]; then \
        echo "ERROR: GIT_URL build arg is required"; \
        exit 1; \
    fi; \
    REPO_REF="${DEPLOY_ID:-${REPO_BRANCH:-main}}"; \
    export GIT_TERMINAL_PROMPT=0; \
    if [ -s /run/secrets/gh_token ]; then \
        printf '#!/bin/sh\ncase "$1" in Username*) echo git ;; *) head -1 /run/secrets/gh_token ;; esac\n' > /tmp/askpass; \
        chmod 700 /tmp/askpass; \
        export GIT_ASKPASS=/tmp/askpass; \
    fi; \
    echo "==> Fetching ${REPO_REF}${REPO_BRANCH:+ (${REPO_BRANCH})}"; \
    git init -q /app && git -C /app remote add origin "$GIT_URL"; \
    if git -C /app fetch -q --depth 1 origin "$REPO_REF" 2>/tmp/clone_err; then \
        git -C /app checkout -q --detach FETCH_HEAD; \
    elif git -C /app fetch -q origin 2>>/tmp/clone_err \
            && git -C /app checkout -q --detach "$REPO_REF" 2>>/tmp/clone_err; then \
        :; \
    else \
        echo ""; \
        echo "ERROR: could not fetch '${REPO_REF}' from the repository."; \
        if [ ! -s /run/secrets/gh_token ]; then \
            echo "The repo may be private: name a git_token for this environment."; \
        fi; \
        echo ""; \
        cat /tmp/clone_err; \
        exit 1; \
    fi; \
    echo "==> Deployed commit: $(git -C /app rev-parse HEAD)"; \
    # /app/.git is kept on purpose: the commit recorded there is the only
    # record of what a running container was built from, and it was the sole
    # way to establish what a two-month-old production deployment was actually
    # serving. Nothing in it may carry a credential.
    rm -f /tmp/askpass; \
    if git -C /app config --get-regexp '^remote\..*\.url$' | grep -qE '://[^/@[:space:]]+@'; then \
        echo "ERROR: a credential survives in /app/.git/config"; \
        exit 1; \
    fi \
    # Remove git static folder - will be mounted from host
    && rm -rf /app/static

# The repo's sys_tools.lock, alone, for the next stage to copy: an empty file
# when the repo has none, which installs nothing.
RUN mkdir -p /build \
    && if [ -f /app/sys_tools.lock ]; then \
        cp /app/sys_tools.lock /build/sys_tools.lock; \
    else \
        : > /build/sys_tools.lock; \
    fi

# ── The image ───────────────────────────────────────────────────────────────
FROM ${BASE_IMAGE}

# Every image this tooling builds, for the cleanup command (cleanup.sh): the
# packs an image lists in /app/.packs, and the host venv it needs, are kept
# while the image is on the host.
LABEL server_hosting=1

# The server's system tools: apt packages and AppImages, as its repo's
# sys_tools.lock names them.
COPY install-sys-tools.sh /usr/local/bin/install-sys-tools.sh
COPY --from=src /build/sys_tools.lock /tmp/sys_tools.lock
RUN install-sys-tools.sh /tmp/sys_tools.lock && rm /tmp/sys_tools.lock

WORKDIR /app

# Install dependencies (without dev dependencies).
#
# uv's download cache is a BuildKit cache mount, kept on the host across
# builds (one run with --no-cache gets an empty one), so a deploy downloads
# only the packages this host has not fetched before; uv.lock's hashes check
# every one. The venv gets copies, since the cache is not in the image.
ENV UV_LINK_MODE=copy
ARG UV_OFFLINE=
# The product's uv extras ([server] extras), comma-separated.
ARG UV_EXTRAS=
# Set for use_host_venv: the image gets no venv, and the deploy builds one on
# the host from this image (host-venv-build.sh).
ARG HOST_VENV=
COPY docker-uv-sync.sh host-venv-build.sh /usr/local/bin/
COPY packs.py distrust-emsign-certifi.py /usr/local/lib/server_hosting/

# The dependencies first, from the lock alone: a commit that changes only code
# reuses this layer, and with it every installed package.
#
# The packages whose wheel is 100 MB or more are left out of the venv: they are
# shared packs, listed in /app/.packs, made once per host by the deploy and
# mounted read-only at /srv/packs (see docker-uv-sync.sh and lib_packs.sh). An
# image with packs does not run without them.
COPY --from=src /app/pyproject.toml /app/uv.lock /app/
RUN --mount=type=cache,id=server_hosting_uv,target=/root/.cache/uv \
    docker-uv-sync.sh --no-install-project

# Then the source, and the project itself.
COPY --from=src /app /app
RUN --mount=type=cache,id=server_hosting_uv,target=/root/.cache/uv \
    docker-uv-sync.sh

# The venv is complete once built, and the cache above is not in the image:
# entrypoint.sh's `uv run` must use the venv as it is, not sync it again,
# which would ask PyPI for the build backend on every start.
ENV UV_NO_SYNC=1

# The app checks outbound TLS against certifi, which still trusts emSign
# Root CA - G1 while the hosts and the system store above distrust every
# emSign root. Remove them from the app's bundle too; the script fails the
# build if one is left. A host venv gets the same fix when it is built.
RUN if [ -z "$HOST_VENV" ]; then \
        /app/.venv/bin/python -I /usr/local/lib/server_hosting/distrust-emsign-certifi.py; \
    fi

# Copy entrypoint script
COPY entrypoint.sh /entrypoint.sh
RUN chmod +x /entrypoint.sh

# Expose port
EXPOSE 8000

# What the host venv's key needs besides the files in /app, for cleanup.sh:
# base0's tag and the extras. Last, so it costs no rebuild of the steps above.
ARG BASE_IMAGE
RUN printf 'base0: %s\nextras: %s\n' "$BASE_IMAGE" "$UV_EXTRAS" > /etc/server_hosting_build.txt

# Use entrypoint script for migrations and bootstrap
ENTRYPOINT ["/entrypoint.sh"]
