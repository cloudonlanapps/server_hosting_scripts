#!/bin/bash
set -e

# Usage: ./deploy-conf.sh <conf-file> <env> [--render-only]
#
# Wrapper around deploy.sh that reads secrets from the 'pass' password manager
# and per-environment settings from a host-specific conf file.
#
# Conf file (sourced as bash) must define:
#   PROJECT              Project name (passed to deploy.sh --project)
#   GIT_URL              Git repository URL
#   ENVS                 Bash array of allowed env names, e.g. ENVS=(prod beta dev)
#   <env>_GIT_BRANCH     Branch to deploy (required for non-dev envs; optional for dev)
#   <env>_PORT           Host port (required for non-dev envs; optional for dev, deploy.sh defaults to 8001)
#   <env>_ALLOWED_WEBSITES   CORS domains, comma-separated (required for non-dev envs; optional for dev, defaults to CORS=*)
#   <env>_USE_HOST_VENV  "true" keeps the venv on the host instead of in the image
#
# The env name "dev" is treated specially: --dev is passed to deploy.sh and
# all per-env settings become optional.
#
# Optional:
#   <env>_BOOTSTRAP_PASSWORD_PASS / _POSTGRES_PASSWORD_PASS / _SECRET_KEY_PASS
#   <env>_GITHUB_TOKEN_PASS   Full pass paths, per environment — a dev host may
#                        clone with a different token than production does.
#                        PASS_PREFIX is the older form, still honoured when
#                        these are absent.
#
# Required pass entries (paths come from the conf):
#   <prefix>/github-token
#   the bootstrap password, the postgres password and the JWT secret key

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

# --render-only is passed through to deploy.sh: print the compose config, change
# nothing. The secrets are still read, so a render also checks the store.
RENDER_ONLY_ARG=()
if [ $# -eq 3 ] && [ "$3" = "--render-only" ]; then
    RENDER_ONLY_ARG=(--render-only)
elif [ $# -ne 2 ]; then
    echo "Usage: $0 <conf-file> <env> [--render-only]"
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

# A conf written before #71 may still name a template or apt packages, which
# no deploy reads now. Building without them would drop the server's tools
# without a word, so stop and say how to rewrite the conf.
if [ -n "${IMAGE_TEMPLATE:-}${IMAGE_APT:-}" ]; then
    echo "ERROR: $CONF_FILE names IMAGE_TEMPLATE or IMAGE_APT, which are no longer read."
    echo "       Remove [image] from the product config and move its packages to the"
    echo "       server repo's sys_tools.lock, then re-run setup-conf.sh."
    exit 1
fi

# Validate conf
for var in PROJECT GIT_URL; do
    if [ -z "${!var}" ]; then
        echo "ERROR: $CONF_FILE must define $var"
        exit 1
    fi
done

if [ -z "${ENVS+x}" ] || [ ${#ENVS[@]} -eq 0 ]; then
    echo "ERROR: $CONF_FILE must define ENVS=(...) with at least one entry"
    exit 1
fi

# Check ENV is allowed
ENV_OK=false
for e in "${ENVS[@]}"; do
    [ "$e" = "$ENV" ] && ENV_OK=true && break
done
if [ "$ENV_OK" = false ]; then
    echo "ERROR: Unknown env '$ENV'. Allowed: ${ENVS[*]}"
    exit 1
fi

# Resolve per-env settings via indirect expansion
GIT_BRANCH_VAR="${ENV}_GIT_BRANCH"
PORT_VAR="${ENV}_PORT"
ALLOWED_WEBSITES_VAR="${ENV}_ALLOWED_WEBSITES"

GIT_BRANCH="${!GIT_BRANCH_VAR}"
PORT="${!PORT_VAR}"
ALLOWED_WEBSITES="${!ALLOWED_WEBSITES_VAR}"

# A deployed environment must track a branch, never a commit. Pinning beta or
# prod to a SHA produces a stack nobody can move forward: the next promotion
# has nothing to fast-forward, and the deployed code stops corresponding to any
# branch a reader can inspect. Only dev may name a commit, for reproducing a
# specific build.
if [ "$ENV" != "dev" ] && printf '%s' "$GIT_BRANCH" | grep -qiE '^[0-9a-f]{7,40}$'; then
    echo "ERROR: ${GIT_BRANCH_VAR} looks like a commit SHA: $GIT_BRANCH"
    echo "       '$ENV' must track a branch (e.g. release, beta_release)."
    echo "       Only dev may be pinned to a commit."
    exit 1
fi

# In dev mode all per-env settings are optional (deploy.sh defaults port to
# 8001 and CORS to "*"). In server mode, branch / port / allowed_websites
# are all required.
if [ "$ENV" != "dev" ]; then
    for pair in "${GIT_BRANCH_VAR}:${GIT_BRANCH}" "${PORT_VAR}:${PORT}" "${ALLOWED_WEBSITES_VAR}:${ALLOWED_WEBSITES}"; do
        name="${pair%%:*}"
        val="${pair#*:}"
        if [ -z "$val" ]; then
            echo "ERROR: $CONF_FILE must define $name"
            exit 1
        fi
    done
fi

# Where each secret lives in `pass`. The conf names every path outright, so a
# store can be laid out however its owner likes. PASS_PREFIX is the older form,
# kept so a conf written before this still deploys.
_pp() {  # _pp <conf-var> <legacy-suffix>
    local v="${!1:-}"
    if [ -n "$v" ]; then printf '%s' "$v"
    else printf '%s/%s' "${PASS_PREFIX:-$PROJECT}" "$2"; fi
}
# A sqlite deployment (DATABASE_KIND, written by setup-conf.sh) has no
# database password, and names the other two only if its server uses them.
# Nothing is derived from PASS_PREFIX for it: that older form predates it.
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
# The GitHub token is needed only to clone a private repository. A conf the
# installer wrote (it carries CONF_SCHEMA_VERSION) names it per environment or
# not at all: no name means the repository is public and the build clones it
# anonymously. An older hand-written conf keeps the PASS_PREFIX fallback.
_gh_var="${ENV}_GITHUB_TOKEN_PASS"
if [ -n "${!_gh_var:-}" ]; then
    GITHUB_TOKEN_PASS="${!_gh_var}"
elif [ -z "${CONF_SCHEMA_VERSION:-}" ]; then
    GITHUB_TOKEN_PASS="$(_pp "$_gh_var" github-token)"
else
    GITHUB_TOKEN_PASS=""
fi

# Check pass is installed
if ! command -v pass &> /dev/null; then
    echo "ERROR: 'pass' (password manager) is not installed."
    echo "  macOS:  brew install pass gnupg pinentry-mac"
    echo "  Linux:  sudo apt install pass gnupg"
    exit 1
fi

# Required pass keys
SHARED_KEYS=()
[ -n "$GITHUB_TOKEN_PASS" ] && SHARED_KEYS+=("$GITHUB_TOKEN_PASS")
ENV_KEYS=()
for _k in "$BOOTSTRAP_PASSWORD_PASS" "$POSTGRES_PASSWORD_PASS" "$SECRET_KEY_PASS" "$DATABASE_URL_PASS"; do
    [ -n "$_k" ] && ENV_KEYS+=("$_k")
done
ALL_KEYS=("${SHARED_KEYS[@]}" "${ENV_KEYS[@]}")

# Pre-check all keys exist
MISSING=()
for key in "${ALL_KEYS[@]}"; do
    if ! pass show "$key" &> /dev/null; then
        MISSING+=("$key")
    fi
done

if [ ${#MISSING[@]} -gt 0 ]; then
    echo "ERROR: Missing secrets in pass store:"
    for key in "${MISSING[@]}"; do
        echo "  - $key"
    done
    echo ""
    echo "Add them with:"
    for key in "${MISSING[@]}"; do
        echo "  pass insert $key"
    done
    exit 1
fi

# Retrieve secrets
GITHUB_TOKEN=""
[ -n "$GITHUB_TOKEN_PASS" ] && GITHUB_TOKEN=$(pass show "$GITHUB_TOKEN_PASS")
BOOTSTRAP_PASSWORD=""; POSTGRES_PASSWORD=""; SECRET_KEY=""
[ -n "$BOOTSTRAP_PASSWORD_PASS" ] && BOOTSTRAP_PASSWORD=$(pass show "$BOOTSTRAP_PASSWORD_PASS")
[ -n "$POSTGRES_PASSWORD_PASS" ] && POSTGRES_PASSWORD=$(pass show "$POSTGRES_PASSWORD_PASS")
[ -n "$SECRET_KEY_PASS" ] && SECRET_KEY=$(pass show "$SECRET_KEY_PASS")
[ -n "$DATABASE_URL_PASS" ] && DATABASE_URL_VALUE=$(pass show "$DATABASE_URL_PASS")

# Optional generic extra-env passthrough: the conf may define
#   <env>_EXTRA_ENV=( "NAME=literal" "NAME=@pass/key" ... )
# Values are exported into this process env (in memory, like the secrets above)
# and only the NAMES are forwarded to deploy.sh. This tooling stays
# domain-agnostic — it never inspects what these variables are for.
# shellcheck source=lib_extra_env.sh
source "$SCRIPT_DIR/lib_extra_env.sh"
resolve_extra_env "${ENV}_EXTRA_ENV"   # sets EXTRA_NAMES, exports the values

echo "==> Deploying ${PROJECT} [${ENV}] (branch: ${GIT_BRANCH:-repo default}, port: ${PORT:-default})"


# STACK_PREFIX (conf) names the stack after its environment instead of its git
# branch: <prefix>_<project>_<env>, e.g. p52_product_ihm_beta. Without it the
# scripts keep their historical <project>-<branch> naming, so an existing
# deployment is never renamed out from under itself.
STACK_NAME=""
[ -n "${STACK_PREFIX:-}" ] && STACK_NAME="${STACK_PREFIX}_${PROJECT}_${ENV}"

# Secrets go to deploy.sh in its environment, never on its command line, which
# every local user can read (#25).
[ -n "$BOOTSTRAP_PASSWORD" ] && export DEPLOY_BOOTSTRAP_PASSWORD="$BOOTSTRAP_PASSWORD"
[ -n "$POSTGRES_PASSWORD" ] && export DEPLOY_POSTGRES_PASSWORD="$POSTGRES_PASSWORD"
[ -n "$SECRET_KEY" ] && export DEPLOY_SECRET_KEY="$SECRET_KEY"
[ -n "$DATABASE_URL_VALUE" ] && export DEPLOY_DATABASE_URL="$DATABASE_URL_VALUE"
[ -n "$GITHUB_TOKEN" ] && export DEPLOY_GITHUB_TOKEN="$GITHUB_TOKEN"

ARGS=(
    --project "$PROJECT"
    --git-url "$GIT_URL"
)

# Split by origin: literals are forwarded as environment variables, values that
# came from `pass` are mounted as secret files. resolve_extra_env made the same
# distinction already, to validate the store.
[ ${#EXTRA_PLAIN_NAMES[@]} -gt 0 ] && ARGS+=(--extra-env-names "${EXTRA_PLAIN_NAMES[*]}")
[ ${#EXTRA_SECRET_NAMES[@]} -gt 0 ] && ARGS+=(--extra-secret-env-names "${EXTRA_SECRET_NAMES[*]}")
[ "$DATABASE_KIND" != postgres ] && ARGS+=(--database "$DATABASE_KIND")
ARGS+=(--host-conf "$(cd "$(dirname "$CONF_FILE")" && pwd)/$(basename "$CONF_FILE")")
[ -n "${SERVER_EXTRAS:-}" ] && ARGS+=(--extras "$SERVER_EXTRAS")
# use_host_venv: this environment's venv on the host, in a folder per company
# and project that every environment of it shares (#71).
_hv="${ENV}_USE_HOST_VENV"
[ "${!_hv:-}" = true ] && ARGS+=(--host-venv "$HOME/.local/share/${STACK_PREFIX:+${STACK_PREFIX}_}$PROJECT")
# The directory every deployment on this host shares, as native_deploy has one
# per machine: a deployment publishes a file there, under a path of its own,
# for the others to read.
[ -n "${SHARED_MODE:-}" ] && ARGS+=(--shared-dir "$HOME/.local/share/server_hosting_shared")
# The network every deployment on this host shares, where each deployment's
# containers are reached by name.
[ -n "${SERVER_NETWORK:-}" ] && ARGS+=(--shared-network "server_hosting")
[ "$ENV" = "dev" ] && ARGS+=(--dev)
# The server's port (#80): with a domain (an https server_base_url) nginx
# serves it, so it is bound to 127.0.0.1. Without one, the port itself is the
# address, on every interface. The same in every environment.
_dom="${ENV}_API_DOMAIN"
if [ -n "${!_dom:-}" ]; then ARGS+=(--bind local); else ARGS+=(--bind all); fi
[ -n "$GIT_BRANCH" ] && ARGS+=(--git-branch "$GIT_BRANCH")
[ -n "$PORT" ] && ARGS+=(--port "$PORT")
[ -n "$ALLOWED_WEBSITES" ] && ARGS+=(--allowed-websites "$ALLOWED_WEBSITES")
[ -n "$STACK_NAME" ] && ARGS+=(--stack-name "$STACK_NAME")
[ -n "${STACK_PREFIX:-}" ] && ARGS+=(--db-container-name "${STACK_PREFIX}_${PROJECT}_postgres_${ENV}")
[ -n "${STACK_PREFIX:-}" ] && ARGS+=(--server-container-name "${STACK_PREFIX}_${PROJECT}_server_${ENV}")
[ -n "${STACK_PREFIX:-}" ] && ARGS+=(--container-names "${STACK_PREFIX}_${PROJECT}_%s_${ENV}")
[ -n "${PACKAGE:-}" ] && ARGS+=(--package-name "$PACKAGE")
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
