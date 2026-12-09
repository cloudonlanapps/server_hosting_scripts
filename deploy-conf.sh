#!/bin/bash
set -e

# Usage: ./deploy-conf.sh <conf-file> <env> [--render-only]
#
# Deploys one environment from the host conf setup-conf.sh wrote. Reads the
# secrets the conf names from `pass` and hands everything to deploy.sh: the
# secrets in its environment, never on its command line (#25).
#
# --render-only is passed through to deploy.sh: print the compose config, change
# nothing. The secrets are still read, so a render also checks the store.

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

RENDER_ONLY_ARG=()
if [ $# -eq 3 ] && [ "$3" = "--render-only" ]; then
    RENDER_ONLY_ARG=(--render-only)
elif [ $# -ne 2 ]; then
    echo "Usage: $0 <conf-file> <env> [--render-only]"
    exit 1
fi

CONF_FILE="$1"
ENV="$2"

# shellcheck source=lib_hostconf.sh
source "$SCRIPT_DIR/lib_hostconf.sh"
load_host_conf "$CONF_FILE" "$ENV" || exit 1

if [ -z "$GIT_BRANCH" ]; then
    echo "ERROR: $CONF_FILE must define ${ENV}_GIT_BRANCH"
    exit 1
fi
# A deployed environment must track a branch, never a commit. Pinning beta or
# prod to a SHA produces a stack nobody can move forward. Only dev may name a
# commit, for reproducing a specific build.
if [ "$ENV" != "dev" ] && printf '%s' "$GIT_BRANCH" | grep -qiE '^[0-9a-f]{7,40}$'; then
    echo "ERROR: ${ENV}_GIT_BRANCH looks like a commit SHA: $GIT_BRANCH"
    echo "       '$ENV' must track a branch. Only dev may be pinned to a commit."
    exit 1
fi

# The secrets the conf names, every one a pass entry.
read_host_secrets || exit 1

echo "==> Deploying ${PROJECT} [${ENV}] (branch: ${GIT_BRANCH}, port: ${PORT})"

# The app's settings for the server and each kind of worker, with their
# secrets read from pass into this process's environment.
# shellcheck source=lib_compose.sh
source "$SCRIPT_DIR/lib_compose.sh"
# shellcheck source=lib_packs.sh
source "$SCRIPT_DIR/lib_packs.sh"   # move_with_link
# shellcheck source=lib_extra_env.sh
source "$SCRIPT_DIR/lib_extra_env.sh"
load_shape "$CONF_FILE" "$ENV" || exit 1
build_env_spec "$ENV" || exit 1

[ -n "$GIT_TOKEN" ] && export DEPLOY_GITHUB_TOKEN="$GIT_TOKEN"

ARGS=(--project "$PROJECT" --git-url "$GIT_URL")
ARGS+=(--database "$DATABASE_KIND")
ARGS+=(--env "$ENV" --host-conf "$(cd "$(dirname "$CONF_FILE")" && pwd)/$(basename "$CONF_FILE")")
[ -n "$UV_EXTRAS" ] && ARGS+=(--extras "$UV_EXTRAS")
# use_host_venv: this environment's venv on the host, in a folder per company
# and project that every environment of it shares (#71). It moved from
# ~/.local/share/<company_id>_<project>; a symlink stays at the old place for
# tooling pinned before the move.
if [ "$USE_HOST_VENV" = true ]; then
    _venv_root="$HOME/.local/share/server_hosting/${STACK_PREFIX}_${PROJECT}_venvs"
    _old_root="$HOME/.local/share/${STACK_PREFIX}_${PROJECT}"
    # Only a folder a deploy made and marked as its venv root.
    if [ -f "$_old_root/.server_hosting_host_venv" ]; then
        move_with_link "$_old_root" "$_venv_root" || exit 1
    fi
    ARGS+=(--host-venv "$_venv_root")
fi
[ "$ENV" = "dev" ] && ARGS+=(--dev)
# The server's port (#80): with a domain nginx serves it, so it is bound to
# 127.0.0.1. Without one, the port itself is the address, on every interface.
ARGS+=(--bind "${BIND:?$CONF_FILE has no ${ENV}_BIND: re-run the setup}")
ARGS+=(--git-branch "$GIT_BRANCH" --port "$PORT")
[ -n "$ALLOWED_WEBSITES" ] && ARGS+=(--allowed-websites "$ALLOWED_WEBSITES")
ARGS+=(--stack-name "$STACK_NAME")
[ -n "${STACK_PREFIX:-}" ] && ARGS+=(--db-container-name "${STACK_PREFIX}_${PROJECT}_postgres_${ENV}")
[ -n "${STACK_PREFIX:-}" ] && ARGS+=(--server-container-name "${STACK_PREFIX}_${PROJECT}_server_${ENV}")
[ -n "${STACK_PREFIX:-}" ] && ARGS+=(--container-names "${STACK_PREFIX}_${PROJECT}_%s_${ENV}")
[ ${#RENDER_ONLY_ARG[@]} -gt 0 ] && ARGS+=("${RENDER_ONLY_ARG[@]}")

exec "$SCRIPT_DIR/deploy.sh" "${ARGS[@]}"
