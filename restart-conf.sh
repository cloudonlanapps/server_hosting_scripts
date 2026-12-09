#!/bin/bash
set -e

# Usage: ./restart-conf.sh <conf-file> <env>
#
# Restarts one environment with the image it has, re-reading the host conf:
# settings and secrets change, the code does not. Wrapper around restart.sh,
# which reuses the state the last deploy saved.

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

if [ $# -ne 2 ]; then
    echo "Usage: $0 <conf-file> <env>"
    exit 1
fi
CONF_FILE="$1"
ENV="$2"

# shellcheck source=lib_hostconf.sh
source "$SCRIPT_DIR/lib_hostconf.sh"
load_host_conf "$CONF_FILE" "$ENV" || exit 1
read_host_secrets || exit 1

# shellcheck source=lib_extra_env.sh
source "$SCRIPT_DIR/lib_extra_env.sh"
resolve_extra_env "${ENV}_EXTRA_ENV"   # exports the values, sets the name lists

echo "==> Restarting ${PROJECT} [${ENV}]"

ARGS=(--project "$PROJECT")
[ ${#EXTRA_PLAIN_NAMES[@]} -gt 0 ] && ARGS+=(--extra-env-names "${EXTRA_PLAIN_NAMES[*]}")
[ ${#EXTRA_SECRET_NAMES[@]} -gt 0 ] && ARGS+=(--extra-secret-env-names "${EXTRA_SECRET_NAMES[*]}")
ARGS+=(--env "$ENV" --host-conf "$(cd "$(dirname "$CONF_FILE")" && pwd)/$(basename "$CONF_FILE")")
[ "$ENV" = "dev" ] && ARGS+=(--dev)
[ -n "$GIT_BRANCH" ] && ARGS+=(--git-branch "$GIT_BRANCH")
[ -n "$STACK_NAME" ] && ARGS+=(--stack-name "$STACK_NAME")

exec "$SCRIPT_DIR/restart.sh" "${ARGS[@]}"
