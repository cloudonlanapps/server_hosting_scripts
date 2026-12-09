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

# shellcheck source=lib_extra_env.sh
source "$SCRIPT_DIR/lib_extra_env.sh"
resolve_extra_env "${ENV}_EXTRA_ENV"   # exports the values, sets the name lists

[ -n "$GIT_TOKEN" ] && export DEPLOY_GITHUB_TOKEN="$GIT_TOKEN"

ARGS=(--project "$PROJECT" --git-url "$GIT_URL")
[ ${#EXTRA_PLAIN_NAMES[@]} -gt 0 ] && ARGS+=(--extra-env-names "${EXTRA_PLAIN_NAMES[*]}")
[ ${#EXTRA_SECRET_NAMES[@]} -gt 0 ] && ARGS+=(--extra-secret-env-names "${EXTRA_SECRET_NAMES[*]}")
ARGS+=(--database "$DATABASE_KIND")
ARGS+=(--env "$ENV" --host-conf "$(cd "$(dirname "$CONF_FILE")" && pwd)/$(basename "$CONF_FILE")")
[ -n "$UV_EXTRAS" ] && ARGS+=(--extras "$UV_EXTRAS")
# use_host_venv: this environment's venv on the host, in a folder per company
# and project that every environment of it shares (#71).
[ "$USE_HOST_VENV" = true ] && ARGS+=(--host-venv "$HOME/.local/share/${STACK_PREFIX:+${STACK_PREFIX}_}$PROJECT")
[ "$ENV" = "dev" ] && ARGS+=(--dev)
# The server's port (#80): with a domain nginx serves it, so it is bound to
# 127.0.0.1. Without one, the port itself is the address, on every interface.
if [ -n "$API_DOMAIN" ]; then ARGS+=(--bind local); else ARGS+=(--bind all); fi
ARGS+=(--git-branch "$GIT_BRANCH" --port "$PORT")
[ -n "$ALLOWED_WEBSITES" ] && ARGS+=(--allowed-websites "$ALLOWED_WEBSITES")
[ -n "$STACK_NAME" ] && ARGS+=(--stack-name "$STACK_NAME")
[ -n "${STACK_PREFIX:-}" ] && ARGS+=(--db-container-name "${STACK_PREFIX}_${PROJECT}_postgres_${ENV}")
[ -n "${STACK_PREFIX:-}" ] && ARGS+=(--server-container-name "${STACK_PREFIX}_${PROJECT}_server_${ENV}")
[ -n "${STACK_PREFIX:-}" ] && ARGS+=(--container-names "${STACK_PREFIX}_${PROJECT}_%s_${ENV}")
# The host port of each service that publishes one, in this environment.
SERVICE_PORTS=""
for _s in ${SERVICES[@]+"${SERVICES[@]}"}; do
    _cp="SERVICE_${_s//-/_}_PORT"; [ -n "${!_cp:-}" ] || continue
    _hp="${ENV}_PORT_${_s//-/_}"
    [ -n "${!_hp:-}" ] || { echo "ERROR: $CONF_FILE must define $_hp (service $_s publishes a port)"; exit 1; }
    SERVICE_PORTS="${SERVICE_PORTS:+$SERVICE_PORTS }$_s=${!_hp}"
done
[ -n "$SERVICE_PORTS" ] && ARGS+=(--service-ports "$SERVICE_PORTS")
[ ${#RENDER_ONLY_ARG[@]} -gt 0 ] && ARGS+=("${RENDER_ONLY_ARG[@]}")

exec "$SCRIPT_DIR/deploy.sh" "${ARGS[@]}"
