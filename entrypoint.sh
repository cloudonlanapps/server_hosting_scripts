#!/bin/bash
set -e

# The server container's start, as docs/user_manual.conf ("The server repo's
# contract") has it:
#
#   wait for the database (PostgreSQL container only)
#   <package>_migrate
#   <package>_bootstrap        no arguments; it reads what it needs as the app does
#   uvicorn <package>.main:app on port 8000
#
# <package> is the name in the server's pyproject.toml with "-" changed to "_".
# A worker is started with its command as arguments, and runs only that.

if [ -z "$PROJECT_NAME" ]; then
    echo "ERROR: PROJECT_NAME environment variable is not set"
    exit 1
fi

# The shared packs this image was built without (/app/.packs), mounted by the
# deploy at /srv/packs. Without one, the import would fail later and less
# clearly.
if [ -s /app/.packs ]; then
    while read -r _id _rest; do
        if [ ! -f "/srv/packs/$_id/.complete" ]; then
            echo "ERROR: shared pack $_id is not at /srv/packs. This image needs the"
            echo "       host's packs mounted there; deploy it with server_hosting_scripts."
            exit 1
        fi
    done < /app/.packs
fi

# The host venv (use_host_venv), mounted by the deploy at /srv/pyenv.
if [ -n "${UV_PROJECT_ENVIRONMENT:-}" ] && [ ! -f "$UV_PROJECT_ENVIRONMENT/.complete" ]; then
    echo "ERROR: the host venv $UV_PROJECT_ENVIRONMENT is missing or incomplete."
    echo "       Deploy this environment again to build it."
    exit 1
fi

# --frozen --no-dev matches how the image was built (uv sync --frozen --no-dev).
# Without them `uv run` re-resolves the project on every start and installs the
# dev group, slow enough on a cold start to fail the deploy's health wait.
run() { uv run --frozen --no-dev "$@"; }

# A worker ([worker.<name>] command): only its command. The server migrates.
if [ $# -gt 0 ]; then
    echo "==> Worker ${WORKER_ID:-}: $*"
    exec uv run --frozen --no-dev "$@"
fi

PACKAGE="$(sed -n 's/^name *= *"\(.*\)"/\1/p' /app/pyproject.toml 2>/dev/null | head -1 | tr '-' '_')"
if [ -z "$PACKAGE" ]; then
    echo "ERROR: no [project] name in /app/pyproject.toml, so no <package> to run."
    exit 1
fi
echo "==> Python package: $PACKAGE"

# Both console scripts are part of the contract. Checked before anything runs,
# so a repo without them fails at once and says why, instead of migrating a
# database for a server that never starts.
for _cmd in "${PACKAGE}_migrate" "${PACKAGE}_bootstrap"; do
    if ! run python -c "import shutil,sys; sys.exit(0 if shutil.which('$_cmd') else 1)" >/dev/null 2>&1; then
        echo "ERROR: no console script '$_cmd' in this image."
        echo "       The server repo must define it in [project.scripts] of pyproject.toml"
        echo "       (docs/user_manual.conf, \"The server repo's contract\")."
        exit 1
    fi
done

# Only a PostgreSQL container is waited for. Any other database is not: if it
# is unreachable, <package>_migrate fails, the start stops, and Docker starts
# the container again.
if [ -n "${POSTGRES_DB:-}" ]; then
    POSTGRES_PASSWORD="$(cat /run/secrets/postgres_password 2>/dev/null || true)"
    if [ -z "$POSTGRES_PASSWORD" ]; then
        echo "ERROR: no /run/secrets/postgres_password for the PostgreSQL container"
        exit 1
    fi
    # base0 has no postgresql-client: a postgres server names it in its repo's
    # sys_tools.lock.
    if ! command -v pg_isready >/dev/null || ! command -v psql >/dev/null; then
        echo "ERROR: this image has no pg_isready or psql. Add postgresql-client to"
        echo "       sys_tools in the server repo's sys_tools.lock."
        exit 1
    fi
    echo "==> Waiting for PostgreSQL to be ready..."
    until pg_isready -h db -U "$POSTGRES_USER" -d "$POSTGRES_DB" > /dev/null 2>&1; do
        echo "    Waiting for database..."
        sleep 2
    done
    until PGPASSWORD="$POSTGRES_PASSWORD" psql -h db -U "$POSTGRES_USER" -d "$POSTGRES_DB" -c "SELECT 1" > /dev/null 2>&1; do
        echo "    Database accepting connections, waiting for readiness..."
        sleep 1
    done
    unset POSTGRES_PASSWORD
    echo "    PostgreSQL is ready."
fi

echo "==> ${PACKAGE}_migrate"
run "${PACKAGE}_migrate"

echo "==> ${PACKAGE}_bootstrap"
run "${PACKAGE}_bootstrap"

echo "==> Starting server: ${PACKAGE}.main:app"
exec uv run --frozen --no-dev uvicorn "${PACKAGE}.main:app" --host 0.0.0.0 --port 8000
