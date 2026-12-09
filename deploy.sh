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
#   --secret-key KEY    JWT signing key, REQUIRED (changing it invalidates existing user sessions)
#   --github-token TOK  GitHub token for cloning private repo
#
# Secrets in the environment (#25): DEPLOY_BOOTSTRAP_PASSWORD,
# DEPLOY_POSTGRES_PASSWORD, DEPLOY_SECRET_KEY and DEPLOY_GITHUB_TOKEN stand in
# for the four flags above. A command line is readable by every local user
# (ps, /proc/<pid>/cmdline); a process's environment only by its owner and
# root, so deploy-conf.sh passes them this way. A flag, when given, wins.
# DEPLOY_DATABASE_URL is the database a sqlite or external stack is given
# (--database), as the server sees it; a postgres stack builds its own.
#   --package-name NAME Python package installed in the server image, if it differs
#                       from --project (default: same as --project)
#   --stack-name NAME   Names the docker stack, its containers and its data dir.
#                       Default: <project>-<branch> (dev: <project>-dev), which
#                       leaks the branch name into paths. Set it to name a stack
#                       after its environment instead, e.g. p52_product_ihm_beta.
#   --data-dir DIR      Custom data directory (default: ~/.local/share/server_<project>_<branch>)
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
    echo "  --secret-key KEY    JWT signing key, REQUIRED (changing it invalidates existing user sessions)"
    echo "  --github-token TOK  GitHub token for cloning private repo"
    echo "  --package-name NAME Python package installed in the server image, if it"
    echo "                      differs from --project (default: same as --project)"
    echo "  --stack-name NAME   Names the stack, its containers and its data dir"
    echo "                      (default: <project>-<branch>)"
    echo "  --db-container-name NAME      Name the postgres container explicitly"
    echo "  --server-container-name NAME  Name the server container explicitly"
    echo "  --container-names PATTERN     Name the services' containers: %s is the service"
    echo "  --data-dir DIR      Custom data directory (default: ~/.local/share/server_<project>_<branch>)"
    echo "  --allowed-websites SITES  Domain(s) for CORS, comma-separated (required in server mode);"
    echo "                            \"none\" for no CORS, \"*\" for any origin (testing only)"
    echo "  --render-only       Print the compose config this deploy would bring up; change nothing"
    echo "  --database KIND     postgres (default: a database container beside the server),"
    echo "                      sqlite (a file in a mounted directory) or external (a"
    echo "                      database on the network). For the last two the URL is"
    echo "                      DEPLOY_DATABASE_URL; no postgres password, and the signing"
    echo "                      key and bootstrap password only if the server uses them"
    echo "  --extras A,B        uv extras installed in the image"
    echo "  --host-venv DIR     keep the venv on the host, in DIR, instead of in the image"
    echo ""
    echo "Naming convention (given --project myproduct --git-branch release):"
    echo "  Server entry point:  myproduct_server.main:app"
    echo "  Bootstrap command:   myproduct_bootstrap"
    echo "  DB name & user:      myproduct"
    echo "  Data dir (server):   ~/.local/share/server_myproduct_release"
    echo "  Data dir (dev):      ~/.local/share/server_dev_myproduct"
    echo "  Data dir (dev+branch): ~/.local/share/server_dev_myproduct_feature"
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
    echo "Back up ~/.local/share/server_<project>_*/ to preserve all deployment data."
}

PROJECT_NAME=""
PACKAGE_NAME=""
STACK_NAME=""
DB_CONTAINER_ARG=""
SERVER_CONTAINER_ARG=""
CONTAINER_NAMES_ARG=""
GIT_URL=""
BOOTSTRAP_PASSWORD="${DEPLOY_BOOTSTRAP_PASSWORD:-}"
POSTGRES_PASSWORD="${DEPLOY_POSTGRES_PASSWORD:-}"
SECRET_KEY="${DEPLOY_SECRET_KEY:-}"
GITHUB_TOKEN="${DEPLOY_GITHUB_TOKEN:-}"
GIVEN_DATABASE_URL="${DEPLOY_DATABASE_URL:-}"
RESET_DB=false
DEV_MODE=false
SERVER_BIND=""
GIT_BRANCH=""
CUSTOM_DATA_DIR=""
CUSTOM_PORT=""
ALLOWED_WEBSITES=""
EXTRA_ENV_NAMES=""
SERVICE_PORTS=""
EXTRA_SECRET_ENV_NAMES=""
RENDER_ONLY=false
DATABASE_KIND=postgres
UV_EXTRAS=""
HOST_VENV=""
HOST_VENV_ROOT=""
HOST_CONF=""
SHARED_DIR=""
SHARED_NETWORK=""

# Parse arguments
while [ $# -gt 0 ]; do
    case $1 in
        --help|-h)
            show_usage
            exit 0
            ;;
        --package-name)
            shift
            PACKAGE_NAME="$1"
            ;;
        --package-name=*)
            PACKAGE_NAME="${1#*=}"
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
        --host-conf)
            shift
            HOST_CONF="$1"
            ;;
        # This environment's shared directory on the host ([server] shared).
        --shared-dir)
            shift
            SHARED_DIR="$1"
            ;;
        # This environment's shared network ([server] network = shared).
        --shared-network)
            shift
            SHARED_NETWORK="$1"
            ;;
        --secret-key)
            shift
            SECRET_KEY="$1"
            ;;
        --secret-key=*)
            SECRET_KEY="${1#*=}"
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
        # name=port ...: the host port of each service that publishes one.
        --service-ports)
            shift
            SERVICE_PORTS="$1"
            ;;
        --extra-env-names)
            shift
            EXTRA_ENV_NAMES="$1"
            ;;
        --extra-env-names=*)
            EXTRA_ENV_NAMES="${1#*=}"
            ;;
        # Names whose values came from `pass`. These are mounted as secret
        # files rather than passed as environment entries.
        --extra-secret-env-names)
            shift
            EXTRA_SECRET_ENV_NAMES="$1"
            ;;
        --extra-secret-env-names=*)
            EXTRA_SECRET_ENV_NAMES="${1#*=}"
            ;;
        *)
            echo "ERROR: Unknown option: $1"
            show_usage
            exit 1
            ;;
    esac
    shift
done

# What the server runs and the services beside it: from the host conf.
SERVICES=()
if [ -n "$HOST_CONF" ]; then
    load_shape "$HOST_CONF" || exit 1
fi
# The services on a published image, pulled before the stack is stopped, and
# the ones on the server's image, which get the server's settings.
PULLED=(); OWN_IMAGE_SERVICES=()
for _s in "${SERVICES[@]}"; do
    _i="SERVICE_${_s//-/_}_IMAGE"
    if [ -n "${!_i:-}" ]; then PULLED+=("$_s"); else OWN_IMAGE_SERVICES+=("$_s"); fi
done

# The values are read; nothing this script starts needs a second copy.
unset DEPLOY_BOOTSTRAP_PASSWORD DEPLOY_POSTGRES_PASSWORD DEPLOY_SECRET_KEY DEPLOY_GITHUB_TOKEN DEPLOY_DATABASE_URL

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

# Validate required arguments. A postgres stack has always needed all four
# secrets; a sqlite one has no database password, and the signing key and the
# bootstrap password belong to servers that sign tokens or seed an admin.
if [ "$DATABASE_KIND" != postgres ]; then
    if [ -z "$PROJECT_NAME" ] || [ -z "$GIT_URL" ]; then
        echo "ERROR: --project and --git-url are required"
        show_usage
        exit 1
    fi
elif [ -z "$PROJECT_NAME" ] || [ -z "$GIT_URL" ] || [ -z "$BOOTSTRAP_PASSWORD" ] || [ -z "$POSTGRES_PASSWORD" ]; then
    echo "ERROR: --project, --git-url, --bootstrap-password (or DEPLOY_BOOTSTRAP_PASSWORD), and --postgres-password (or DEPLOY_POSTGRES_PASSWORD) are required"
    show_usage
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


# Validate password lengths. A sqlite stack checks only the ones it was given.
if [ -n "$BOOTSTRAP_PASSWORD" ] || [ "$DATABASE_KIND" = postgres ]; then
    if [ ${#BOOTSTRAP_PASSWORD} -lt 6 ]; then
        echo "ERROR: Bootstrap password must be at least 6 characters"
        exit 1
    fi
fi

if [ "$DATABASE_KIND" = postgres ] && [ ${#POSTGRES_PASSWORD} -lt 6 ]; then
    echo "ERROR: Postgres password must be at least 6 characters"
    exit 1
fi

# SECRET_KEY must be supplied, never minted here. This used to auto-generate one
# and print it, which put a live signing key into terminal scrollback, tmux
# buffers and any log the deploy was piped into. Generating it silently is no
# better: the value would exist nowhere else, so the next deploy would mint a
# different one and invalidate every session without saying why.
#
# restart.sh has always required it. deploy-conf.sh reads it from `pass`, so the
# conf-driven path is unaffected. A sqlite stack gets one only when its conf
# names one: such a server may sign nothing at all (it checks another
# service's tokens, or none).
if [ -z "$SECRET_KEY" ] && [ "$DATABASE_KIND" = postgres ]; then
    echo "ERROR: --secret-key (or DEPLOY_SECRET_KEY) is required." >&2
    echo "       It signs JWTs, so it must persist across deploys — a fresh key" >&2
    echo "       invalidates every existing session." >&2
    echo "       Generate once and store it, then pass it on every deploy:" >&2
    echo "         openssl rand -hex 32 | pass insert -m <prefix>/<env>/secret-key" >&2
    exit 1
fi

# Data directory base
DATA_BASE="${HOME}/.local/share"

# Set environment-specific defaults
if [ "$DEV_MODE" = true ]; then
    DEFAULT_PORT=8001
    if [ -n "$GIT_BRANCH" ]; then
        DEFAULT_DATA_DIR="${DATA_BASE}/server_dev_${PROJECT_NAME}_${GIT_BRANCH}"
    else
        DEFAULT_DATA_DIR="${DATA_BASE}/server_dev_${PROJECT_NAME}"
    fi
    COMPOSE_PROJECT_NAME="${PROJECT_NAME}-dev"
    ENVIRONMENT="development"
    REPO_BRANCH="$GIT_BRANCH"
    echo "==> Deploying to DEVELOPMENT mode (branch: ${GIT_BRANCH:-repo default})"
else
    DEFAULT_PORT=8001
    DEFAULT_DATA_DIR="${DATA_BASE}/server_${PROJECT_NAME}_${GIT_BRANCH}"
    COMPOSE_PROJECT_NAME="${PROJECT_NAME}-${GIT_BRANCH}"
    ENVIRONMENT="production"
    REPO_BRANCH="$GIT_BRANCH"
    echo "==> Deploying branch: $GIT_BRANCH"
fi

# --stack-name overrides both the data directory and the compose project name.
# The default derives them from the git branch, which is why deployments end up
# at paths like server_myproduct_beta_release: the branch leaks into the name.
# Naming the stack after its environment keeps the two independent.
if [ -n "$STACK_NAME" ]; then
    DEFAULT_DATA_DIR="${DATA_BASE}/${STACK_NAME}"
    COMPOSE_PROJECT_NAME="$STACK_NAME"
    DB_CONTAINER_NAME="${STACK_NAME}_postgres"
    SERVER_CONTAINER_NAME="${STACK_NAME}_server"
else
    DB_CONTAINER_NAME="${COMPOSE_PROJECT_NAME}-postgres"
    SERVER_CONTAINER_NAME="${COMPOSE_PROJECT_NAME}-server"
fi
# Explicit names win: the stack name cannot express where the component sits
# relative to the environment, and the established convention puts it in the
# middle — <prefix>_<project>_postgres_<env>, not <prefix>_<project>_<env>_postgres.
[ -n "$DB_CONTAINER_ARG" ] && DB_CONTAINER_NAME="$DB_CONTAINER_ARG"
[ -n "$SERVER_CONTAINER_ARG" ] && SERVER_CONTAINER_NAME="$SERVER_CONTAINER_ARG"
# The services' containers, named like the server's: %s is the service. A
# container's name is how other deployments on the shared network reach it.
if [ -n "$CONTAINER_NAMES_ARG" ]; then
    CONTAINER_NAME_PATTERN="$CONTAINER_NAMES_ARG"
elif [ -n "$STACK_NAME" ]; then
    CONTAINER_NAME_PATTERN="${STACK_NAME}_%s"
else
    CONTAINER_NAME_PATTERN="${COMPOSE_PROJECT_NAME}-%s"
fi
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

# Configuration derived from project name
POSTGRES_DB="$PROJECT_NAME"
POSTGRES_USER="$PROJECT_NAME"

# PROJECT_NAME names the stack and its database. The Python package installed
# in the server image is a separate thing — entrypoint.sh runs
# ${PACKAGE_NAME}_bootstrap and ${PACKAGE_NAME}_server.main:app — and the two
# only coincide when the deployment happens to be named after the package.
#
# Deliberately NOT defaulted to PROJECT_NAME here. Doing so used to guarantee a
# value, but it also meant the container never saw an empty PACKAGE_NAME and so
# never reached the derivation in entrypoint.sh, which reads the name from the
# application's own pyproject.toml. An empty value is passed through on purpose;
# the container derives it, and fails loudly if it cannot.
echo "==> Project: $PROJECT_NAME"
if [ -n "$PACKAGE_NAME" ]; then echo "    Python package: $PACKAGE_NAME (from the conf)"; fi
echo "    Git URL: $GIT_URL"
echo "    Branch: ${REPO_BRANCH:-repo default}"
echo "    Port: $PORT"
echo "    Data directory: $DATA_DIR"
echo "    CORS origins: $CORS_ALLOWED_ORIGINS"
echo "    Compose project: $COMPOSE_PROJECT_NAME"

echo "==> Creating data directories..."
mkdir -p "$DATA_DIR/db"
mkdir -p "$DATA_DIR/uploads"
mkdir -p "$DATA_DIR/static"

# Save deployment config (non-secret settings only)
DEPLOY_CONFIG="$DATA_DIR/.deploy.env"
echo "==> Saving deployment config to $DEPLOY_CONFIG..."
cat > "$DEPLOY_CONFIG" << EOF
PROJECT_NAME=$PROJECT_NAME
PACKAGE_NAME=$PACKAGE_NAME
GIT_URL=$GIT_URL
DEV_MODE=$DEV_MODE
SERVER_BIND=$SERVER_BIND
GIT_BRANCH=$GIT_BRANCH
PORT=$PORT
DATA_DIR=$DATA_DIR
COMPOSE_PROJECT_NAME=$COMPOSE_PROJECT_NAME
STACK_NAME=$STACK_NAME
DB_CONTAINER_NAME=$DB_CONTAINER_NAME
SERVER_CONTAINER_NAME=$SERVER_CONTAINER_NAME
CONTAINER_NAME_PATTERN=$CONTAINER_NAME_PATTERN
ENVIRONMENT=$ENVIRONMENT
REPO_BRANCH=$REPO_BRANCH
ALLOWED_WEBSITES=$ALLOWED_WEBSITES
DATABASE_KIND=$DATABASE_KIND
SERVICE_PORTS="$SERVICE_PORTS"
EOF
chmod 600 "$DEPLOY_CONFIG"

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
export PACKAGE_NAME
export GIT_URL
export POSTGRES_DB
export POSTGRES_USER
export POSTGRES_PASSWORD
export SECRET_KEY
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

# Generic extra-env passthrough. The values are already in this process env
# (exported by deploy-conf.sh and inherited here); we only emit a names-only
# compose override so compose forwards them into the container. No secret
# value is written to disk.
# The database, the secrets this deployment has, what the server runs and the
# services beside it come from the generated core file (lib_compose.sh).
SCRIPTS_DIR="$(pwd)"
export SCRIPTS_DIR SHARED_DIR SHARED_NETWORK PROJECT_NAME
if [ -n "${SERVER_NETWORK:-}" ] && [ -z "$SHARED_NETWORK" ]; then
    echo "ERROR: [server] network = shared, but no --shared-network was given"; exit 1
fi
HAS_GPU=false
for _p in "${SERVICES[@]}"; do
    _g="SERVICE_${_p//-/_}_GPU"; [ "${!_g:-}" = true ] && HAS_GPU=true
done
if [ -n "${SHARED_MODE:-}" ]; then
    [ -n "$SHARED_DIR" ] || { echo "ERROR: [server] shared is set, but no --shared-dir was given"; exit 1; }
    mkdir -p "$SHARED_DIR"
fi
# A mount whose host directory is missing would be created empty by docker,
# and the server would start on nothing. Say so instead. (Not for a render,
# which may run anywhere.)
if [ "$RENDER_ONLY" = false ]; then
    _all_mounts=()
    [ -n "${MOUNTS+x}" ] && _all_mounts+=("${MOUNTS[@]}")
    for _s in "${SERVICES[@]}"; do
        _mv="SERVICE_${_s//-/_}_MOUNTS"
        if [ -n "$(eval "echo \${${_mv}+x}")" ]; then _mv="${_mv}[@]"; _all_mounts+=("${!_mv}"); fi
    done
    for _m in "${_all_mounts[@]}"; do
        [ -e "${_m%%:*}" ] || { echo "ERROR: mount ${_m}: no ${_m%%:*} on this host"; exit 1; }
    done
fi
HAVE_SECRET_KEY=false; [ -n "$SECRET_KEY" ] && HAVE_SECRET_KEY=true
HAVE_BOOTSTRAP_PASSWORD=false; [ -n "$BOOTSTRAP_PASSWORD" ] && HAVE_BOOTSTRAP_PASSWORD=true
export DATABASE_KIND HAVE_SECRET_KEY HAVE_BOOTSTRAP_PASSWORD UV_EXTRAS HOST_VENV
CORE_FILE="$DATA_DIR/docker-compose.core.yml"
write_core_override "$CORE_FILE"
COMPOSE_FILES=(-f docker-compose.yml -f "$CORE_FILE")
OVERRIDE_FILE="$DATA_DIR/docker-compose.override.yml"
write_extra_env_override "$OVERRIDE_FILE" "$EXTRA_ENV_NAMES" "$EXTRA_SECRET_ENV_NAMES" "server ${OWN_IMAGE_SERVICES[*]}"
if [ -n "$EXTRA_ENV_NAMES$EXTRA_SECRET_ENV_NAMES" ]; then
    [ -n "$EXTRA_ENV_NAMES" ] && echo "==> Extra env passed to container: $EXTRA_ENV_NAMES"
    [ -n "$EXTRA_SECRET_ENV_NAMES" ] && echo "==> Extra secrets mounted in container: $EXTRA_SECRET_ENV_NAMES"
    COMPOSE_FILES+=(-f "$OVERRIDE_FILE")
fi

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

# Before anything is built or stopped: the shared network exists, and no other
# deployment holds this host's GPU.
if [ -n "$SHARED_NETWORK" ]; then ensure_network "$SHARED_NETWORK" || exit 1; fi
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
if [ ${#PULLED[@]} -gt 0 ]; then
    echo "==> Pulling ${PULLED[*]}..."
    docker compose -p "$COMPOSE_PROJECT_NAME" "${COMPOSE_FILES[@]}" pull "${PULLED[@]}"
fi

# The shared packs the new image lists (/app/.packs), made now if this host
# has not got them, while the old stack still runs: a pack that fails leaves it
# up. Then the server and the services on its image mount them read-only.
read_packs "${COMPOSE_PROJECT_NAME}-server" || exit 1
PACKS_FILE="$DATA_DIR/docker-compose.packs.yml"
if [ -n "$PACK_LINES" ]; then
    echo "==> Shared packs: $(grep -c . <<< "$PACK_LINES") in $PACKS_DIR"
    ensure_packs "$BASE_IMAGE" || { echo "ERROR: a pack failed; the running stack is left as it is." >&2; exit 1; }
    write_packs_override "$PACKS_FILE" server ${OWN_IMAGE_SERVICES[@]+"${OWN_IMAGE_SERVICES[@]}"}
    COMPOSE_FILES+=(-f "$PACKS_FILE")
else
    rm -f "$PACKS_FILE"
fi

# use_host_venv: the venv this image needs, on the host, built now if it is not
# there yet, still while the old stack runs. Then the server and the services
# on its image mount it read-only.
HOST_VENV_FILE="$DATA_DIR/docker-compose.host_venv.yml"
if [ -n "$HOST_VENV" ]; then
    host_venv_key "${COMPOSE_PROJECT_NAME}-server" "$BASE_IMAGE" "$UV_EXTRAS" || exit 1
    ensure_host_venv "$HOST_VENV_ROOT" "${COMPOSE_PROJECT_NAME}-server" \
        || { echo "ERROR: the host venv failed; the running stack is left as it is." >&2; exit 1; }
    write_host_venv_override "$HOST_VENV_FILE" "$HOST_VENV_ROOT" server ${OWN_IMAGE_SERVICES[@]+"${OWN_IMAGE_SERVICES[@]}"}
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

# The services: the ones started before the server are up already (it waited
# for them); the ones after start once it is healthy. Give them a moment, then
# say whether each is running as many times as it should, and show the log of
# any that is not.
if [ ${#SERVICES[@]} -gt 0 ]; then
    sleep 5
    PROC_FAILED=0
    for _p in "${SERVICES[@]}"; do
        _want_var="SERVICE_${_p//-/_}_REPLICAS"
        _up="$(docker compose -p "$COMPOSE_PROJECT_NAME" "${COMPOSE_FILES[@]}" ps --status running -q "$_p" | wc -l)"
        if [ "$_up" -eq "${!_want_var}" ]; then
            echo "==> Service $_p: $_up of ${!_want_var} running"
        else
            echo "ERROR: service $_p: $_up of ${!_want_var} running"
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
