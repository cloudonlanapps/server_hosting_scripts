#!/bin/bash
set -e

# Run from the script's own directory so docker-compose.yml resolves.
cd "$(dirname "$0")"

# shellcheck source=lib_extra_env.sh
source "./lib_extra_env.sh"
# shellcheck source=lib_compose.sh
source "./lib_compose.sh"
# shellcheck source=lib_git.sh
source "./lib_git.sh"
# shellcheck source=lib_packs.sh
source "./lib_packs.sh"
# shellcheck source=lib_host_venv.sh
source "./lib_host_venv.sh"

# Usage: ./deploy.sh --project NAME --git-url URL --bootstrap-password PASS --postgres-password PASS [options]
#
# Required:
#   --project NAME              Project name (e.g., myproduct). Used to derive all names.
#   --git-url URL               Git repository URL (e.g., https://github.com/org/myproduct_server.git)
#   --bootstrap-password PASS   Password for the bootstrap admin user (can be changed on each run)
#   --postgres-password PASS    Database password (fixed once created, change only with --reset)
#
# Modes:
#   --dev               Development mode (all CORS, port exposed externally)
#   --bind local|all    The server's port on 127.0.0.1 only (a domain, behind
#                       nginx) or on every interface. Default: all with --dev,
#                       local without.
#   (default)           Server mode: localhost-only binding, requires --allowed-websites
#
# Options:
#   --git-branch REF    Branch, tag, or commit SHA to deploy (required in server mode,
#                       optional in dev mode; defaults to main)
#   --port PORT         Host port (default: 8001)
#   --reset             Drop all tables before starting (fresh database)
#   --github-token TOK  GitHub token for cloning private repo
#
# Secrets in the environment (#25): DEPLOY_BOOTSTRAP_PASSWORD,
# DEPLOY_POSTGRES_PASSWORD and DEPLOY_GITHUB_TOKEN stand in for the flags
# above. A command line is readable by every local user
# (ps, /proc/<pid>/cmdline); a process's environment only by its owner and
# root, so deploy-conf.sh passes them this way. A flag, when given, wins.
# DEPLOY_DATABASE_URL is the database a sqlite or external stack is given
# (--database), as the server sees it; a PostgreSQL container's is built here.
#   --stack-name NAME   Required. Names the compose project, the containers
#                       (<NAME>_<service> unless --container-names) and the
#                       folders: <company_id>_<project>_<env>, from deploy-conf.sh.
#   --data-dir DIR      Custom data directory (default: ~/.local/share/<stack name>)
#   --state-dir DIR     The tooling's own files: .deploy.env and the compose
#                       files (default: ~/.local/share/server_hosting/<stack name>_state)
#   --allowed-websites SITES  Domain(s) for CORS, comma-separated (required in server mode);
#                             "none" for no CORS, "*" for any origin (testing only)

show_usage() {
    echo "Usage: ./deploy.sh --project NAME --git-url URL --bootstrap-password PASS --postgres-password PASS [options]"
    echo ""
    echo "Required:"
    echo "  --project NAME              Project name (derives DB, dirs, containers)"
    echo "  --git-url URL               Git repository URL"
    echo "  --bootstrap-password PASS   Password for the bootstrap admin user (can be changed on each run)"
    echo "  --postgres-password PASS    Database password (fixed once created, change only with --reset)"
    echo ""
    echo "Modes:"
    echo "  --dev               Development mode (all CORS, port exposed externally)"
    echo "  --bind local|all    Server port on 127.0.0.1 only, or on every interface"
    echo "                      (default: all with --dev, local without)"
    echo "  (default)           Server mode: localhost-only binding, requires --allowed-websites"
    echo ""
    echo "Options:"
    echo "  --git-branch REF    Branch, tag, or commit SHA to deploy (required in server"
    echo "                      mode, optional in dev mode; defaults to main)"
    echo "  --port PORT         Host port (default: 8001)"
    echo "  --reset             Drop all tables before starting (fresh database)"
    echo "  --github-token TOK  GitHub token for cloning private repo"
    echo "  --stack-name NAME   Required: names the stack, its containers and its folders"
    echo "                      (default: <project>-<branch>)"
    echo "  --db-container-name NAME      Name the postgres container explicitly"
    echo "  --server-container-name NAME  Name the server container explicitly"
    echo "  --container-names PATTERN     Name the services' containers: %s is the service"
    echo "  --data-dir DIR      Custom data directory (default: ~/.local/share/<stack name>)"
    echo "  --state-dir DIR     The tooling's files (default: ~/.local/share/server_hosting/<stack name>_state)"
    echo "  --allowed-websites SITES  Domain(s) for CORS, comma-separated (required in server mode);"
    echo "                            \"none\" for no CORS, \"*\" for any origin (testing only)"
    echo "  --render-only       Print the compose config this deploy would bring up; change nothing"
    echo "  --database KIND     postgres (default: a PostgreSQL container beside the"
    echo "                      server), sqlite (a file under the data folder's db/) or"
    echo "                      external (a database the deploy does not run). For the"
    echo "                      last two the URL is DEPLOY_DATABASE_URL"
    echo "  --extras A,B        uv extras installed in the image"
    echo "  --host-venv DIR     keep the venv on the host, in DIR, instead of in the image"
    echo ""
    echo "Naming convention (given --project myproduct --git-branch release):"
    echo "  DB name & user:      myproduct"
    echo "  Data dir:   ~/.local/share/<stack name>"
    echo "  State dir:  ~/.local/share/server_hosting/<stack name>_state"
    echo "  Containers:          myproduct-release-server, myproduct-release-postgres, etc."
    echo ""
    echo "Examples:"
    echo "  # Server mode — branch=main, default port 8001:"
    echo "  ./deploy.sh --project myproduct --git-url https://github.com/org/myproduct_server.git \\"
    echo "    --bootstrap-password pass123 --postgres-password dbpass123 \\"
    echo "    --git-branch main --allowed-websites beta.example.com"
    echo ""
    echo "  # Server mode — branch=release, port 8000:"
    echo "  ./deploy.sh --project myproduct --git-url https://github.com/org/myproduct_server.git \\"
    echo "    --bootstrap-password pass123 --postgres-password dbpass123 \\"
    echo "    --git-branch release --port 8000 --allowed-websites www.example.com,example.com"
    echo ""
    echo "  # Dev mode — clones repo's default branch:"
    echo "  ./deploy.sh --project myproduct --git-url https://github.com/org/myproduct_server.git \\"
    echo "    --bootstrap-password pass123 --postgres-password dbpass123 --dev"
    echo ""
    echo "  # Dev mode — specific branch for debugging:"
    echo "  ./deploy.sh --project myproduct --git-url https://github.com/org/myproduct_server.git \\"
    echo "    --bootstrap-password pass123 --postgres-password dbpass123 --dev --git-branch fix/login-bug"
    echo ""
    echo "Prerequisites:"
    echo "  - Docker installed and running"
    echo "  - Current user in the 'docker' group (to run docker without sudo)"
    echo "    Check: groups | grep docker"
    echo "    Fix:   sudo usermod -aG docker \$USER && newgrp docker"
    echo ""
    echo "Data is stored in ~/.local/share/ — no sudo required."
    echo "Back up ~/.local/share/<stack name>/ to preserve a deployment's data."
}

PROJECT_NAME=""
STACK_NAME=""
DB_CONTAINER_ARG=""
SERVER_CONTAINER_ARG=""
CONTAINER_NAMES_ARG=""
GIT_URL=""
BOOTSTRAP_PASSWORD="${DEPLOY_BOOTSTRAP_PASSWORD:-}"
POSTGRES_PASSWORD="${DEPLOY_POSTGRES_PASSWORD:-}"
GITHUB_TOKEN="${DEPLOY_GITHUB_TOKEN:-}"
GIVEN_DATABASE_URL="${DEPLOY_DATABASE_URL:-}"
RESET_DB=false
DEV_MODE=false
SERVER_BIND=""
GIT_BRANCH=""
CUSTOM_DATA_DIR=""
CUSTOM_STATE_DIR=""
CUSTOM_PORT=""
ALLOWED_WEBSITES=""
RENDER_ONLY=false
DATABASE_KIND=postgres
UV_EXTRAS=""
HOST_VENV=""
HOST_VENV_ROOT=""
HOST_CONF=""

# Parse arguments
while [ $# -gt 0 ]; do
    case $1 in
        --help|-h)
            show_usage
            exit 0
            ;;
        --stack-name)
            shift
            STACK_NAME="$1"
            ;;
        --stack-name=*)
            STACK_NAME="${1#*=}"
            ;;
        --db-container-name)
            shift
            DB_CONTAINER_ARG="$1"
            ;;
        --db-container-name=*)
            DB_CONTAINER_ARG="${1#*=}"
            ;;
        --server-container-name)
            shift
            SERVER_CONTAINER_ARG="$1"
            ;;
        --server-container-name=*)
            SERVER_CONTAINER_ARG="${1#*=}"
            ;;
        --container-names)
            shift
            CONTAINER_NAMES_ARG="$1"
            ;;
        --container-names=*)
            CONTAINER_NAMES_ARG="${1#*=}"
            ;;
        --project)
            shift
            PROJECT_NAME="$1"
            ;;
        --project=*)
            PROJECT_NAME="${1#*=}"
            ;;
        --git-url)
            shift
            GIT_URL="$1"
            ;;
        --git-url=*)
            GIT_URL="${1#*=}"
            ;;
        --bootstrap-password)
            shift
            BOOTSTRAP_PASSWORD="$1"
            ;;
        --bootstrap-password=*)
            BOOTSTRAP_PASSWORD="${1#*=}"
            ;;
        --postgres-password)
            shift
            POSTGRES_PASSWORD="$1"
            ;;
        --postgres-password=*)
            POSTGRES_PASSWORD="${1#*=}"
            ;;
        --reset)
            RESET_DB=true
            ;;
        # Resolve everything and print the compose config this deploy would
        # bring up, then stop: nothing is built, started or stopped. The
        # render check (tests/render_check.sh) compares it across changes.
        --render-only)
            RENDER_ONLY=true
            ;;
        --database)
            shift
            DATABASE_KIND="$1"
            ;;
        --database=*)
            DATABASE_KIND="${1#*=}"
            ;;
        --extras)
            shift
            UV_EXTRAS="$1"
            ;;
        # use_host_venv: the venv on the host, under DIR (lib_host_venv.sh).
        --host-venv)
            shift
            HOST_VENV_ROOT="$1"
            HOST_VENV=1
            ;;
        # The host conf setup-conf.sh wrote: what the server runs and the
        # services beside it are read from it (lib_compose.sh load_shape).
        # The environment the host conf is read for (prod, beta or dev).
        --env)
            shift
            HOST_ENV="$1"
            ;;
        --host-conf)
            shift
            HOST_CONF="$1"
            ;;
        --github-token)
            shift
            GITHUB_TOKEN="$1"
            ;;
        --github-token=*)
            GITHUB_TOKEN="${1#*=}"
            ;;
        --dev)
            DEV_MODE=true
            ;;
        # local: 127.0.0.1 only (nginx serves the domain); all: every
        # interface. Default: all with --dev, local without (#80).
        --bind)
            shift
            SERVER_BIND="$1"
            ;;
        --bind=*)
            SERVER_BIND="${1#*=}"
            ;;
        --git-branch)
            shift
            GIT_BRANCH="$1"
            ;;
        --git-branch=*)
            GIT_BRANCH="${1#*=}"
            ;;
        --data-dir)
            shift
            CUSTOM_DATA_DIR="$1"
            ;;
        --state-dir)
            shift
            CUSTOM_STATE_DIR="$1"
            ;;
        --state-dir=*)
            CUSTOM_STATE_DIR="${1#*=}"
            ;;
        --data-dir=*)
            CUSTOM_DATA_DIR="${1#*=}"
            ;;
        --port)
            shift
            CUSTOM_PORT="$1"
            ;;
        --port=*)
            CUSTOM_PORT="${1#*=}"
            ;;
        --allowed-websites)
            shift
            ALLOWED_WEBSITES="$1"
            ;;
        --allowed-websites=*)
            ALLOWED_WEBSITES="${1#*=}"
            ;;
        *)
            echo "ERROR: Unknown option: $1"
            show_usage
            exit 1
            ;;
    esac
    shift
done

# The workers, dependencies and mounts: from the host conf.
WORKERS=(); WORKER_IDS=(); DEPS=()
if [ -n "$HOST_CONF" ]; then
    [ -n "${HOST_ENV:-}" ] || { echo "ERROR: --host-conf needs --env"; exit 1; }
    load_shape "$HOST_CONF" "$HOST_ENV" || exit 1
fi
# The dependencies the deploy runs, from their compose files.
COMPOSE_DEPS=()
for _d in ${DEPS[@]+"${DEPS[@]}"}; do
    _c="DEP_${_d//-/_}_COMPOSE"; [ -n "${!_c:-}" ] && COMPOSE_DEPS+=("$_d")
done

# The values are read; nothing this script starts needs a second copy.
unset DEPLOY_BOOTSTRAP_PASSWORD DEPLOY_POSTGRES_PASSWORD DEPLOY_GITHUB_TOKEN DEPLOY_DATABASE_URL

# Check prerequisites. A render needs only the compose CLI, not the daemon.
if ! command -v docker &> /dev/null; then
    echo "ERROR: Docker is not installed. Install Docker first."
    exit 1
fi
if [ "$RENDER_ONLY" = false ] && ! docker info &> /dev/null; then
    echo "ERROR: Cannot connect to Docker. Is the Docker daemon running?"
    echo "  If your user is not in the 'docker' group, run:"
    echo "    sudo usermod -aG docker \$USER && newgrp docker"
    exit 1
fi
# Before anything is built or stopped: a build without BuildKit fails halfway.
# shellcheck source=lib_docker.sh
source "./lib_docker.sh"
if [ "$RENDER_ONLY" = false ]; then require_buildkit || exit 1; fi

case "$DATABASE_KIND" in
    postgres) ;;
    sqlite|external)
        [ -n "$GIVEN_DATABASE_URL" ] || { echo "ERROR: --database $DATABASE_KIND needs the database's URL in DEPLOY_DATABASE_URL"; exit 1; } ;;
    *) echo "ERROR: --database must be postgres, sqlite or external, not '$DATABASE_KIND'"; exit 1 ;;
esac

# Validate required arguments. A PostgreSQL container needs its password; the
# bootstrap password is the server's own business, given when the config names
# one.
if [ -z "$PROJECT_NAME" ] || [ -z "$GIT_URL" ]; then
    echo "ERROR: --project and --git-url are required"
    show_usage
    exit 1
fi
if [ "$DATABASE_KIND" = postgres ] && [ -z "$POSTGRES_PASSWORD" ]; then
    echo "ERROR: a PostgreSQL container needs its password (--postgres-password or DEPLOY_POSTGRES_PASSWORD)"
    exit 1
fi

if [ -z "$SERVER_BIND" ]; then
    if [ "$DEV_MODE" = true ]; then SERVER_BIND=all; else SERVER_BIND=local; fi
fi
case "$SERVER_BIND" in local|all) ;; *) echo "ERROR: --bind takes local or all, got '$SERVER_BIND'"; exit 1 ;; esac

# Server mode requires --git-branch and --allowed-websites.
if [ "$DEV_MODE" = false ]; then
    if [ -z "$GIT_BRANCH" ]; then
        echo "ERROR: --git-branch is required in server mode (e.g., --git-branch main, --git-branch release)"
        echo "  Use --dev for development mode (clones repo's default branch)"
        exit 1
    fi
    if [ -z "$ALLOWED_WEBSITES" ]; then
        echo "ERROR: --allowed-websites is required in server mode"
        echo "  e.g., --allowed-websites beta.example.com or --allowed-websites www.example.com,example.com"
        exit 1
    fi
fi


# Validate password lengths, of the ones given.
if [ -n "$BOOTSTRAP_PASSWORD" ] && [ ${#BOOTSTRAP_PASSWORD} -lt 6 ]; then
    echo "ERROR: Bootstrap password must be at least 6 characters"
    exit 1
fi
if [ "$DATABASE_KIND" = postgres ] && [ ${#POSTGRES_PASSWORD} -lt 6 ]; then
    echo "ERROR: Postgres password must be at least 6 characters"
    exit 1
fi

# The stack's name: <company_id>_<project>_<env>, from deploy-conf.sh. It
# names the compose project, the containers and the folders. The names made
# from the git branch are gone (#82).
if [ -z "$STACK_NAME" ]; then
    echo "ERROR: --stack-name is required (deploy-conf.sh gives <company_id>_<project>_<env>)"
    exit 1
fi
DATA_BASE="${HOME}/.local/share"
DEFAULT_PORT=8001
DEFAULT_DATA_DIR="${DATA_BASE}/${STACK_NAME}"
DEFAULT_STATE_DIR="${DATA_BASE}/server_hosting/${STACK_NAME}_state"
COMPOSE_PROJECT_NAME="$STACK_NAME"
REPO_BRANCH="$GIT_BRANCH"
if [ "$DEV_MODE" = true ]; then
    ENVIRONMENT="development"
    echo "==> Deploying to DEVELOPMENT mode (branch: ${GIT_BRANCH:-repo default})"
else
    ENVIRONMENT="production"
    echo "==> Deploying branch: $GIT_BRANCH"
fi
DB_CONTAINER_NAME="${STACK_NAME}_postgres"
SERVER_CONTAINER_NAME="${STACK_NAME}_server"
# Explicit names win: the stack name cannot express where the component sits
# relative to the environment, and the established convention puts it in the
# middle — <prefix>_<project>_postgres_<env>, not <prefix>_<project>_<env>_postgres.
[ -n "$DB_CONTAINER_ARG" ] && DB_CONTAINER_NAME="$DB_CONTAINER_ARG"
[ -n "$SERVER_CONTAINER_ARG" ] && SERVER_CONTAINER_NAME="$SERVER_CONTAINER_ARG"
# The services' containers, named like the server's: %s is the service. A
# container's name is how other deployments on the shared network reach it.
CONTAINER_NAME_PATTERN="${CONTAINER_NAMES_ARG:-${STACK_NAME}_%s}"
case "$CONTAINER_NAME_PATTERN" in
    *%s*%s*|*%[!s]*) echo "ERROR: --container-names takes one %s and no other %: $CONTAINER_NAME_PATTERN"; exit 1 ;;
    *%s*) ;;
    *) echo "ERROR: --container-names needs a %s for the service: $CONTAINER_NAME_PATTERN"; exit 1 ;;
esac
export DB_CONTAINER_NAME SERVER_CONTAINER_NAME CONTAINER_NAME_PATTERN

# Build CORS origins from --allowed-websites
if [ "$DEV_MODE" = true ]; then
    CORS_ALLOWED_ORIGINS="*"
else
    # Convert comma-separated domains to https:// prefixed origins. None (a
    # prebuilt image), or "none" (a service only other services call), gives
    # no origin, not "https://".
    CORS_ALLOWED_ORIGINS=""
    if [ "$ALLOWED_WEBSITES" = '*' ]; then
        # websites = * (#77): any origin, for testing without a domain.
        CORS_ALLOWED_ORIGINS="*"
        echo "==> WARNING: websites = *: any website may call this API (CORS *)."
    fi
    [ "$ALLOWED_WEBSITES" != '*' ] && [ -n "$ALLOWED_WEBSITES" ] && [ "$ALLOWED_WEBSITES" != none ] && CORS_ALLOWED_ORIGINS=$(echo "$ALLOWED_WEBSITES" | tr ',' '\n' | sed 's/^[[:space:]]*//' | sed 's/[[:space:]]*$//' | sed 's|^|https://|' | tr '\n' ',' | sed 's/,$//')
fi

# Apply custom overrides
PORT="${CUSTOM_PORT:-$DEFAULT_PORT}"
DATA_DIR="${CUSTOM_DATA_DIR:-$DEFAULT_DATA_DIR}"
STATE_DIR="${CUSTOM_STATE_DIR:-$DEFAULT_STATE_DIR}"

# Configuration derived from project name
POSTGRES_DB="$PROJECT_NAME"
POSTGRES_USER="$PROJECT_NAME"

echo "==> Project: $PROJECT_NAME"
echo "    Git URL: $GIT_URL"
echo "    Branch: ${REPO_BRANCH:-repo default}"
echo "    Port: $PORT"
echo "    Data directory: $DATA_DIR"
echo "    State directory: $STATE_DIR"
echo "    CORS origins: $CORS_ALLOWED_ORIGINS"
echo "    Compose project: $COMPOSE_PROJECT_NAME"

echo "==> Creating data directories..."
mkdir -p "$DATA_DIR/db"
mkdir -p "$DATA_DIR/uploads"
mkdir -p "$DATA_DIR/static"
mkdir -p "$STATE_DIR" && chmod 700 "$STATE_DIR"

# Save deployment config (non-secret settings only)
DEPLOY_CONFIG="$STATE_DIR/.deploy.env"
echo "==> Saving deployment config to $DEPLOY_CONFIG..."
cat > "$DEPLOY_CONFIG" << EOF
PROJECT_NAME=$PROJECT_NAME
GIT_URL=$GIT_URL
DEV_MODE=$DEV_MODE
SERVER_BIND=$SERVER_BIND
GIT_BRANCH=$GIT_BRANCH
PORT=$PORT
DATA_DIR=$DATA_DIR
STATE_DIR=$STATE_DIR
COMPOSE_PROJECT_NAME=$COMPOSE_PROJECT_NAME
STACK_NAME=$STACK_NAME
DB_CONTAINER_NAME=$DB_CONTAINER_NAME
SERVER_CONTAINER_NAME=$SERVER_CONTAINER_NAME
CONTAINER_NAME_PATTERN=$CONTAINER_NAME_PATTERN
ENVIRONMENT=$ENVIRONMENT
REPO_BRANCH=$REPO_BRANCH
ALLOWED_WEBSITES=$ALLOWED_WEBSITES
DATABASE_KIND=$DATABASE_KIND
EOF
chmod 600 "$DEPLOY_CONFIG"
# A deploy from before the state folder kept these in the data folder. They
# are rewritten in the state folder now, so the old copies go.
if [ "$RENDER_ONLY" != true ] && [ "$STATE_DIR" != "$DATA_DIR" ]; then
    for _f in .deploy.env docker-compose.core.yml docker-compose.core.deps.yml \
              docker-compose.override.yml docker-compose.packs.yml docker-compose.host_venv.yml; do
        [ -e "$DATA_DIR/$_f" ] && rm -f "$DATA_DIR/$_f" && echo "    removed the old $DATA_DIR/$_f"
    done
fi

echo "==> Setting up environment..."

# Determine port binding (#80): by domain, not by mode.
if [ "$SERVER_BIND" = all ]; then
    SERVER_PORT="${PORT}:8000"
    echo "    Server exposed on port $PORT, every interface"
else
    SERVER_PORT="127.0.0.1:${PORT}:8000"
    echo "    Server bound to localhost:$PORT (use nginx to proxy)"
fi

# Export environment variables for docker-compose
export PROJECT_NAME
export GIT_URL
export POSTGRES_DB
export POSTGRES_USER
export POSTGRES_PASSWORD
export BOOTSTRAP_PASSWORD
# Assembled here rather than interpolated in the compose file: the password is
# a mounted secret now, so it is no longer available to compose as a variable.
# The whole URL is mounted as one secret, which the application reads straight
# from the secrets dir with no code change.
DATABASE_URL="${GIVEN_DATABASE_URL:-$(database_url_for "$DATABASE_KIND")}"
export DATABASE_URL
export DATA_DIR
export SERVER_PORT
export RESET_DB
export GITHUB_TOKEN
export COMPOSE_PROJECT_NAME
export CORS_ALLOWED_ORIGINS
export ENVIRONMENT
export REPO_BRANCH

# The database, the secrets, the workers and the dependencies come from the
# generated core file (lib_compose.sh); the app's settings from the env
# override (lib_extra_env.sh).
SCRIPTS_DIR="$(pwd)"
export SCRIPTS_DIR PROJECT_NAME
HAS_GPU=false
for _w in ${WORKERS[@]+"${WORKERS[@]}"}; do
    _g="WORKER_${_w//-/_}_GPU"; [ "${!_g:-}" = true ] && HAS_GPU=true
done
# A mount whose host directory is missing would be created empty by docker,
# and the server would start on nothing. Say so instead. (Not for a render,
# which may run anywhere.)
if [ "$RENDER_ONLY" = false ]; then
    _all_mounts=()
    [ -n "${MOUNTS+x}" ] && _all_mounts+=("${MOUNTS[@]}")
    for _m in "${MOUNT_UPLOADS:-}" "${MOUNT_STATIC:-}" "${MOUNT_DB:-}"; do
        [ -n "$_m" ] && _all_mounts+=("$_m:reserved")
    done
    for _m in "${_all_mounts[@]}"; do
        [ -e "${_m%%:*}" ] || { echo "ERROR: mount ${_m}: no ${_m%%:*} on this host"; exit 1; }
    done
fi
HAVE_BOOTSTRAP_PASSWORD=false; [ -n "$BOOTSTRAP_PASSWORD" ] && HAVE_BOOTSTRAP_PASSWORD=true
export DATABASE_KIND HAVE_BOOTSTRAP_PASSWORD UV_EXTRAS HOST_VENV
CORE_FILE="$STATE_DIR/docker-compose.core.yml"
write_core_override "$CORE_FILE"
COMPOSE_FILES=(-f docker-compose.yml -f "$CORE_FILE")
[ -n "$DEPS_FILE" ] && COMPOSE_FILES+=(-f "$DEPS_FILE")
OVERRIDE_FILE="$STATE_DIR/docker-compose.override.yml"
write_env_override "$OVERRIDE_FILE"
[ -f "$OVERRIDE_FILE" ] && COMPOSE_FILES+=(-f "$OVERRIDE_FILE")

if [ "$RENDER_ONLY" = true ]; then
    BASE_IMAGE="$(./refresh-base.sh --print-tag)"
    export BASE_IMAGE
    echo "==> Render only: the compose config this deploy would bring up"
    docker compose -p "$COMPOSE_PROJECT_NAME" "${COMPOSE_FILES[@]}" config
    exit 0
fi

# base0 (Dockerfile.base) is built once per host and kept. A deploy builds it
# when this host has none for this Dockerfile.base, and otherwise offers to
# rebuild it, taking security updates. No terminal means no question: base0 is
# reused. This runs before the stack is stopped, so a slow or failed base0
# build leaves the running server alone. UBUNTU_MIRROR and
# UBUNTU_SECURITY_MIRROR, if set, pick the mirrors for a build.
BASE_STATUS=0
BASE_IMAGE="$(./refresh-base.sh --print-tag)"
BASE_BUILT="$(./refresh-base.sh --check)" || BASE_STATUS=$?
case "$BASE_STATUS" in
    0)
        echo "==> base0 $BASE_IMAGE, built $BASE_BUILT"
        if { true >/dev/tty; } 2>/dev/null; then
            printf 'Rebuild base0 now, taking security updates? [y/N]: ' > /dev/tty
            read -r _go < /dev/tty || true
            case "${_go:-N}" in [yY]*) ./refresh-base.sh ;; *) echo "    Reusing it." ;; esac
        fi
        ;;
    1)
        echo "==> No base0 $BASE_IMAGE on this host yet; building it."
        ./refresh-base.sh
        ;;
    *)
        echo "ERROR: could not check for base0 $BASE_IMAGE" >&2
        exit 1
        ;;
esac
export BASE_IMAGE

# Before anything is built or stopped: no other deployment holds this host's
# GPU.
if [ "$HAS_GPU" = true ]; then check_gpu_free "$COMPOSE_PROJECT_NAME" || exit 1; fi

# A deploy takes the stack down, rebuilds the image and brings it back, so on a
# live environment it is an outage. Say so and ask, when there is something
# running and someone to ask. No terminal means no prompt, so CI is unaffected.
RUNNING="$(docker compose -p "$COMPOSE_PROJECT_NAME" "${COMPOSE_FILES[@]}" ps --status running -q 2>/dev/null | wc -l)"
if [ "${RUNNING:-0}" -gt 0 ] && { true >/dev/tty; } 2>/dev/null; then
    echo
    echo "$COMPOSE_PROJECT_NAME is running:"
    docker compose -p "$COMPOSE_PROJECT_NAME" "${COMPOSE_FILES[@]}" ps --status running \
        --format '    {{.Name}}  {{.Status}}' 2>/dev/null || true
    echo
    echo "Deploying rebuilds the image, then stops it and starts it again."
    if [ "$RESET_DB" = true ]; then
        echo "--reset will ALSO delete the database at $DATA_DIR/db."
    fi
    printf 'Continue? [y/N]: ' > /dev/tty
    read -r _go < /dev/tty || true
    case "${_go:-N}" in [yY]*) ;; *) echo "Aborted."; exit 1 ;; esac
fi

# Build while the old stack still runs: a build that fails (a slow PyPI, a
# broken clone) leaves it up, and the outage is only the restart.
# No --no-cache: it would also empty uv's cache mount. DEPLOY_ID is the commit
# the branch names now, resolved here: the build's cache key, so a new commit
# is fetched and built, and the same one is reused as it is. base0's layers
# are this host's own image and are never rebuilt here.
DEPLOY_ID="$(resolve_commit "$GIT_URL" "${REPO_BRANCH:-main}" "$GITHUB_TOKEN")" || {
    echo "ERROR: could not resolve '${REPO_BRANCH:-main}' to a commit; nothing was changed." >&2
    exit 1
}
export DEPLOY_ID
echo "==> Building the image on $BASE_IMAGE, at ${DEPLOY_ID}..."
docker compose -p "$COMPOSE_PROJECT_NAME" "${COMPOSE_FILES[@]}" build
# The services on a published image, pulled while the old stack still runs,
# for the same reason.
if [ ${#COMPOSE_DEPS[@]} -gt 0 ]; then
    echo "==> Pulling ${COMPOSE_DEPS[*]}..."
    docker compose -p "$COMPOSE_PROJECT_NAME" "${COMPOSE_FILES[@]}" pull --ignore-buildable "${COMPOSE_DEPS[@]}"
fi

# The shared packs the new image lists (/app/.packs), made now if this host
# has not got them, while the old stack still runs: a pack that fails leaves it
# up. Then the server and the services on its image mount them read-only.
read_packs "${COMPOSE_PROJECT_NAME}-server" || exit 1
PACKS_FILE="$STATE_DIR/docker-compose.packs.yml"
if [ -n "$PACK_LINES" ]; then
    move_with_link "$OLD_PACKS_DIR" "$PACKS_DIR" || exit 1
    echo "==> Shared packs: $(grep -c . <<< "$PACK_LINES") in $PACKS_DIR"
    ensure_packs "$BASE_IMAGE" || { echo "ERROR: a pack failed; the running stack is left as it is." >&2; exit 1; }
    write_packs_override "$PACKS_FILE" server ${WORKER_IDS[@]+"${WORKER_IDS[@]}"}
    COMPOSE_FILES+=(-f "$PACKS_FILE")
else
    rm -f "$PACKS_FILE"
fi

# use_host_venv: the venv this image needs, on the host, built now if it is not
# there yet, still while the old stack runs. Then the server and the services
# on its image mount it read-only.
HOST_VENV_FILE="$STATE_DIR/docker-compose.host_venv.yml"
if [ -n "$HOST_VENV" ]; then
    host_venv_key "${COMPOSE_PROJECT_NAME}-server" "$BASE_IMAGE" "$UV_EXTRAS" || exit 1
    ensure_host_venv "$HOST_VENV_ROOT" "${COMPOSE_PROJECT_NAME}-server" \
        || { echo "ERROR: the host venv failed; the running stack is left as it is." >&2; exit 1; }
    write_host_venv_override "$HOST_VENV_FILE" "$HOST_VENV_ROOT" server ${WORKER_IDS[@]+"${WORKER_IDS[@]}"}
    COMPOSE_FILES+=(-f "$HOST_VENV_FILE")
else
    rm -f "$HOST_VENV_FILE"
fi

echo "==> Stopping existing containers for $COMPOSE_PROJECT_NAME..."
# --remove-orphans also stops what an earlier deploy of a different shape left:
# a database or a service this one no longer has.
docker compose -p "$COMPOSE_PROJECT_NAME" "${COMPOSE_FILES[@]}" down --remove-orphans 2>/dev/null || true

if [ "$RESET_DB" = true ]; then
    echo "==> Removing database data (--reset)..."
    rm -rf "$DATA_DIR/db"/*
    rm -rf "$DATA_DIR/db"/.* 2>/dev/null || true
    echo "    Database data cleared from $DATA_DIR/db"
fi

echo "==> Starting containers..."
docker compose -p "$COMPOSE_PROJECT_NAME" "${COMPOSE_FILES[@]}" up -d

# Function to wait for containers to become healthy
wait_for_healthy() {
    local timeout=${1:-120}
    local interval=${2:-3}
    local start_time=$(date +%s)
    local elapsed=0

    local db_container="$DB_CONTAINER_NAME"
    # A sqlite stack has no database container to wait for.
    local want_db=true
    [ "$DATABASE_KIND" = postgres ] || want_db=false
    local server_container="$SERVER_CONTAINER_NAME"

    echo "==> Waiting for services to become healthy (timeout: ${timeout}s)..."

    while [ $elapsed -lt $timeout ]; do
        local db_health=$(docker inspect --format='{{.State.Health.Status}}' "$db_container" 2>/dev/null || echo "unknown")
        local server_health=$(docker inspect --format='{{.State.Health.Status}}' "$server_container" 2>/dev/null || echo "unknown")
        local server_running=$(docker inspect --format='{{.State.Running}}' "$server_container" 2>/dev/null || echo "false")

        if [ "$server_running" = "false" ]; then
            echo ""
            echo "ERROR: Server container is not running"
            docker compose -p "$COMPOSE_PROJECT_NAME" logs --tail=20 server
            return 1
        fi

        if [ "$server_health" = "unhealthy" ]; then
            echo ""
            echo "ERROR: Server container is unhealthy"
            docker compose -p "$COMPOSE_PROJECT_NAME" logs --tail=20 server
            return 1
        fi

        printf "\r  [%3ds] db: %-10s | server: %-10s" "$elapsed" "$db_health" "$server_health"

        [ "$want_db" = true ] || db_health="none"
        if { [ "$want_db" = false ] || [ "$db_health" = "healthy" ]; } && [ "$server_health" = "healthy" ]; then
            local end_time=$(date +%s)
            local total_time=$((end_time - start_time))
            echo ""
            echo "==> All services healthy! (took ${total_time}s)"
            return 0
        fi

        sleep $interval
        elapsed=$(( $(date +%s) - start_time ))
    done

    echo ""
    echo "ERROR: Timeout waiting for services to become healthy"
    echo "Current status:"
    docker compose -p "$COMPOSE_PROJECT_NAME" ps
    echo ""
    echo "Server logs:"
    docker compose -p "$COMPOSE_PROJECT_NAME" logs --tail=50 server
    return 1
}

# Wait for containers to become healthy
if ! wait_for_healthy 120 3; then
    exit 1
fi

# The workers start once the server is healthy. Give them a moment, then say
# whether each is running, and show the log of any that is not. A dependency
# the deploy runs is checked the same way.
if [ $(( ${#WORKER_IDS[@]} + ${#COMPOSE_DEPS[@]} )) -gt 0 ]; then
    sleep 5
    PROC_FAILED=0
    for _p in ${WORKER_IDS[@]+"${WORKER_IDS[@]}"} ${COMPOSE_DEPS[@]+"${COMPOSE_DEPS[@]}"}; do
        _up="$(docker compose -p "$COMPOSE_PROJECT_NAME" "${COMPOSE_FILES[@]}" ps --status running -q "$_p" | wc -l)"
        if [ "$_up" -eq 1 ]; then
            echo "==> $_p: running"
        else
            echo "ERROR: $_p is not running"
            docker compose -p "$COMPOSE_PROJECT_NAME" "${COMPOSE_FILES[@]}" logs --tail=20 "$_p"
            PROC_FAILED=1
        fi
    done
    [ "$PROC_FAILED" = 0 ] || exit 1
fi

echo ""
echo "==> Deployment complete!"
echo ""
echo "Branch: $REPO_BRANCH | Port: $PORT"
echo "Services:"
docker compose -p "$COMPOSE_PROJECT_NAME" ps
echo ""
if [ "$SERVER_BIND" = all ]; then
    echo "Server accessible at: http://localhost:$PORT"
    echo "Health check: curl http://localhost:$PORT/health"
else
    echo "Server bound to localhost:$PORT (use nginx to proxy)"
    echo "Next step: sudo ./setup-nginx.sh --domain <server_domain> --port $PORT"
fi
echo ""
echo "Data directories:"
echo "  Database: $DATA_DIR/db"
echo "  Uploads:  $DATA_DIR/uploads"
echo "  Static:   $DATA_DIR/static"
