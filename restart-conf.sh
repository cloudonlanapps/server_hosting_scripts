#!/bin/bash
set -e

# Usage: ./restart-conf.sh <conf-file> <env>
#
# Wrapper around restart.sh. Reads secrets from 'pass' and the project name
# / env mapping from a host conf file (same format as deploy-conf.sh).
# restart.sh itself reuses the saved .deploy.env, so branch is the only
# per-env setting needed here (and only in non-dev mode).
#
# Conf must define PROJECT and ENVS=(...). For each non-dev env, also define
# <env>_GIT_BRANCH. Pass paths come from the conf; PASS_PREFIX is the older form.

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

if [ $# -ne 2 ]; then
    echo "Usage: $0 <conf-file> <env>"
    exit 1
fi

CONF_FILE="$1"
ENV="$2"

if [ ! -f "$CONF_FILE" ]; then
    echo "ERROR: Conf file not found: $CONF_FILE"
    exit 1
fi

# shellcheck disable=SC1090
source "$CONF_FILE"

if [ -z "$PROJECT" ]; then
    echo "ERROR: $CONF_FILE must define PROJECT"
    exit 1
fi

if [ -z "${ENVS+x}" ] || [ ${#ENVS[@]} -eq 0 ]; then
    echo "ERROR: $CONF_FILE must define ENVS=(...) with at least one entry"
    exit 1
fi

ENV_OK=false
for e in "${ENVS[@]}"; do
    [ "$e" = "$ENV" ] && ENV_OK=true && break
done
if [ "$ENV_OK" = false ]; then
    echo "ERROR: Unknown env '$ENV'. Allowed: ${ENVS[*]}"
    exit 1
fi

GIT_BRANCH_VAR="${ENV}_GIT_BRANCH"
GIT_BRANCH="${!GIT_BRANCH_VAR}"

if [ "$ENV" != "dev" ] && [ -z "$GIT_BRANCH" ]; then
    echo "ERROR: $CONF_FILE must define $GIT_BRANCH_VAR"
    exit 1
fi

# Where each secret lives in `pass`. The conf names every path outright, so a
# store can be laid out however its owner likes. PASS_PREFIX is the older form,
# kept so a conf written before this still deploys.
_pp() {  # _pp <conf-var> <legacy-suffix>
    local v="${!1:-}"
    if [ -n "$v" ]; then printf '%s' "$v"
    else printf '%s/%s' "${PASS_PREFIX:-$PROJECT}" "$2"; fi
}
# As in deploy-conf.sh: a sqlite deployment has no database password and
# names the other two only if its server uses them.
DATABASE_KIND="${DATABASE_KIND:-postgres}"
if [ "$DATABASE_KIND" = postgres ]; then
    BOOTSTRAP_PASSWORD_PASS="$(_pp "${ENV}_BOOTSTRAP_PASSWORD_PASS" "${ENV}/bootstrap-password")"
    POSTGRES_PASSWORD_PASS="$(_pp "${ENV}_POSTGRES_PASSWORD_PASS" "${ENV}/postgres-password")"
    SECRET_KEY_PASS="$(_pp "${ENV}_SECRET_KEY_PASS" "${ENV}/secret-key")"
else
    _v="${ENV}_BOOTSTRAP_PASSWORD_PASS"; BOOTSTRAP_PASSWORD_PASS="${!_v:-}"
    POSTGRES_PASSWORD_PASS=""
    _v="${ENV}_SECRET_KEY_PASS"; SECRET_KEY_PASS="${!_v:-}"
fi
# The database the product config names (database_url): its URL as the server
# sees it, or the pass entry holding it.
_v="${ENV}_DATABASE_URL"; DATABASE_URL_VALUE="${!_v:-}"
_v="${ENV}_DATABASE_URL_PASS"; DATABASE_URL_PASS="${!_v:-}"

if ! command -v pass &> /dev/null; then
    echo "ERROR: 'pass' (password manager) is not installed."
    exit 1
fi

KEYS=()
for _k in "$BOOTSTRAP_PASSWORD_PASS" "$POSTGRES_PASSWORD_PASS" "$SECRET_KEY_PASS" "$DATABASE_URL_PASS"; do
    [ -n "$_k" ] && KEYS+=("$_k")
done

MISSING=()
for key in "${KEYS[@]}"; do
    if ! pass show "$key" &> /dev/null; then
        MISSING+=("$key")
    fi
done

if [ ${#MISSING[@]} -gt 0 ]; then
    echo "ERROR: Missing secrets in pass store:"
    for key in "${MISSING[@]}"; do
        echo "  - $key"
    done
    exit 1
fi

BOOTSTRAP_PASSWORD=""; POSTGRES_PASSWORD=""; SECRET_KEY=""
[ -n "$BOOTSTRAP_PASSWORD_PASS" ] && BOOTSTRAP_PASSWORD=$(pass show "$BOOTSTRAP_PASSWORD_PASS")
[ -n "$POSTGRES_PASSWORD_PASS" ] && POSTGRES_PASSWORD=$(pass show "$POSTGRES_PASSWORD_PASS")
[ -n "$SECRET_KEY_PASS" ] && SECRET_KEY=$(pass show "$SECRET_KEY_PASS")
[ -n "$DATABASE_URL_PASS" ] && DATABASE_URL_VALUE=$(pass show "$DATABASE_URL_PASS")

# Re-resolve the optional generic extra-env (same as deploy-conf.sh) so the
# values are in this process env and survive the restart; only names forwarded.
# shellcheck source=lib_extra_env.sh
source "$SCRIPT_DIR/lib_extra_env.sh"
resolve_extra_env "${ENV}_EXTRA_ENV"   # sets EXTRA_NAMES, exports the values

echo "==> Restarting ${PROJECT} [${ENV}]"


# STACK_PREFIX (conf) names the stack after its environment instead of its git
# branch: <prefix>_<project>_<env>, e.g. p52_product_ihm_beta. Without it the
# scripts keep their historical <project>-<branch> naming, so an existing
# deployment is never renamed out from under itself.
STACK_NAME=""
[ -n "${STACK_PREFIX:-}" ] && STACK_NAME="${STACK_PREFIX}_${PROJECT}_${ENV}"
[ -z "$STACK_NAME" ] && [ -n "${IMAGE_PREBUILT:-}" ] && STACK_NAME="${PROJECT}_${ENV}"

# Secrets go to restart.sh in its environment, never on its command line (#25).
[ -n "$BOOTSTRAP_PASSWORD" ] && export DEPLOY_BOOTSTRAP_PASSWORD="$BOOTSTRAP_PASSWORD"
[ -n "$POSTGRES_PASSWORD" ] && export DEPLOY_POSTGRES_PASSWORD="$POSTGRES_PASSWORD"
[ -n "$SECRET_KEY" ] && export DEPLOY_SECRET_KEY="$SECRET_KEY"
[ -n "$DATABASE_URL_VALUE" ] && export DEPLOY_DATABASE_URL="$DATABASE_URL_VALUE"

ARGS=(
    --project "$PROJECT"
)

# Split by origin: literals are forwarded as environment variables, values that
# came from `pass` are mounted as secret files. resolve_extra_env made the same
# distinction already, to validate the store.
[ ${#EXTRA_PLAIN_NAMES[@]} -gt 0 ] && ARGS+=(--extra-env-names "${EXTRA_PLAIN_NAMES[*]}")
[ ${#EXTRA_SECRET_NAMES[@]} -gt 0 ] && ARGS+=(--extra-secret-env-names "${EXTRA_SECRET_NAMES[*]}")
ARGS+=(--host-conf "$(cd "$(dirname "$CONF_FILE")" && pwd)/$(basename "$CONF_FILE")")
# The directory every deployment on this host shares, as native_deploy has one
# per machine: a service used by every environment (one compute per host)
# publishes there once.
[ -n "${SHARED_MODE:-}" ] && ARGS+=(--shared-dir "$HOME/.local/share/server_hosting_shared")
# The network every deployment on this host shares, one per host for the same
# reason as the directory.
[ -n "${SERVER_NETWORK:-}" ] && ARGS+=(--shared-network "server_hosting")
[ "$ENV" = "dev" ] && ARGS+=(--dev)
[ -n "$GIT_BRANCH" ] && ARGS+=(--git-branch "$GIT_BRANCH")
[ -n "$STACK_NAME" ] && ARGS+=(--stack-name "$STACK_NAME")

exec "$SCRIPT_DIR/restart.sh" "${ARGS[@]}"
