#!/bin/bash
# The parts of the stack that depend on how a deployment is shaped, written as
# a compose file beside the deployment's data and added after
# docker-compose.yml, which holds only what every deployment shares.
#
# Generated rather than kept as a second static file because the shape decides
# which services and secrets exist at all, and compose can add to a service
# from a later file but never take away.

# load_shape <host conf>
#   Reads what the server runs and the services beside it from the conf
#   setup-conf.sh wrote, into SERVER_APP / SERVER_MIGRATE / SERVER_BOOTSTRAP /
#   SERVER_SETUP, SERVICES and SERVICE_<name>_IMAGE / _COMMAND / _START /
#   _HEALTH / _REPLICAS / _GPU / _MOUNTS / _ENV, and what is mounted: MOUNTS
#   and SHARED_MODE.
#   Sourced in a subshell, so nothing else in the conf reaches the caller.
load_shape() {
    local out
    out="$(bash -c '
        source "$1" >/dev/null || exit 1
        for v in SERVER_APP SERVER_MIGRATE SERVER_BOOTSTRAP SERVER_SETUP SHARED_MODE MOUNTS SERVER_NETWORK; do
            [ -n "${!v+x}" ] && declare -p "$v"
        done
        if [ -n "${SERVICES+x}" ]; then
            declare -p SERVICES
            for n in "${SERVICES[@]}"; do
                b="SERVICE_${n//-/_}"
                declare -p "${b}_START" "${b}_REPLICAS" "${b}_ENV" || exit 1
                for f in IMAGE COMMAND HEALTH GPU MOUNTS; do
                    [ -n "$(eval "echo \${${b}_$f+x}")" ] && declare -p "${b}_$f"
                done
            done
        fi
        exit 0' _ "$1")" || { echo "ERROR: could not read the services from $1" >&2; return 1; }
    eval "${out//declare /declare -g }"
}

# network_aliases <project> — the server's names on the shared network: the
# project's name, and with '-' for '_' too, for clients stricter than DNS.
network_aliases() {
    local a="$1"
    printf '%s' "$a"
    [ "${a//_/-}" != "$a" ] && printf ' %s' "${a//_/-}"
    return 0
}

# ensure_network <name> — create the shared network unless it exists.
ensure_network() {
    local err
    if err="$(docker network inspect "$1" 2>&1 >/dev/null)"; then return 0; fi
    case "$err" in
        *"not found"*|*"No such network"*)
            echo "==> Creating the shared network $1"
            docker network create "$1" >/dev/null ;;
        *) echo "ERROR: docker network inspect $1: $err" >&2; return 1 ;;
    esac
}

# check_alias_free <project> <compose project> — fail if a server of another
# stack already answers to <project> on the shared network: two would share
# the name, and docker would hand callers either.
check_alias_free() {
    local others
    others="$(docker ps --filter "label=server_hosting.alias=$1" \
        --format '{{.Label "com.docker.compose.project"}} {{.Names}}')" || {
        echo "ERROR: could not list the running containers" >&2; return 1; }
    others="$(printf '%s\n' "$others" | awk -v p="$2" 'NF && $1 != p { print "    " $2 " (" $1 ")" }')"
    [ -z "$others" ] && return 0
    echo "ERROR: another deployment already answers to '$1' on the shared network:" >&2
    echo "$others" >&2
    echo "       The network is one per host, so a service on it is deployed once" >&2
    echo "       (in one environment). Stop that one first." >&2
    return 1
}

# check_gpu_free <compose project> — fail if a container of another project,
# labelled server_hosting.gpu, is running: a host runs one GPU service.
check_gpu_free() {
    local others
    others="$(docker ps --filter label=server_hosting.gpu=true \
        --format '{{.Label "com.docker.compose.project"}} {{.Names}}')" || {
        echo "ERROR: could not list the running containers" >&2; return 1; }
    others="$(printf '%s\n' "$others" | awk -v p="$1" 'NF && $1 != p { print "    " $2 " (" $1 ")" }')"
    [ -z "$others" ] && return 0
    echo "ERROR: this deployment has a GPU service, and this host already runs one:" >&2
    echo "$others" >&2
    echo "       A host runs one GPU service. Stop that one first, or turn gpu off here." >&2
    return 1
}

# yaml_list <words...> — a flow list of double-quoted strings.
yaml_list() {
    local out="" w
    for w in "$@"; do
        w="${w//\\/\\\\}"; w="${w//\"/\\\"}"
        out="${out:+$out, }\"$w\""
    done
    printf '[%s]' "$out"
}

# write_core_override <path>
#   Reads DATABASE_KIND (postgres|sqlite), HAVE_SECRET_KEY /
#   HAVE_BOOTSTRAP_PASSWORD (true|false): which secrets this deployment has,
#   UV_EXTRAS: the uv extras the image installs, if any, what load_shape read
#   (SERVER_*, SERVICES, MOUNTS, SHARED_MODE, SERVER_NETWORK), SHARED_DIR
#   (the host's shared directory), SHARED_NETWORK (the host's shared
#   network), NETWORK_ALIASES (the server's names on it) and PROJECT_NAME,
#   COMPOSE_PROJECT_NAME and SCRIPTS_DIR (where docker-compose.yml is).
#
#   A gpu service reserves the GPU and is labelled server_hosting.gpu, which
#   deploy.sh checks so that a host runs one at a time.
#
#   postgres: the database service, the server waiting on it, and the
#   postgres password. Written so that, merged with docker-compose.yml, it is
#   exactly the stack this tooling always brought up (tests/render_check.sh).
#   sqlite, external: no database service; the server is given its database's
#   URL (a file under /data or /shared, or a database on the network), and its
#   data directory is mounted whole at /data and named to it as DATA_DIR.
#
#   A service on the server's image is the server's service from
#   docker-compose.yml (extends), with what this file adds to the server, its
#   own command and settings, and no build, port or container name. A service
#   on a published image gets its own settings and nothing of the server's.
#   start = after: it waits for the server to be healthy, so for the
#   migrations. start = before: the server waits for it (healthy, if it has a
#   health check; running, if not).
write_core_override() {
    local path="$1" kind="${DATABASE_KIND:-postgres}"
    local secrets=()
    [ "${HAVE_SECRET_KEY:-true}" = true ] && secrets+=(secret_key)
    [ "${HAVE_BOOTSTRAP_PASSWORD:-true}" = true ] && secrets+=(bootstrap_password)
    [ "$kind" = postgres ] && secrets+=(postgres_password)
    local svcs=()
    [ -n "${SERVICES+x}" ] && svcs=("${SERVICES[@]}")
    local image="${COMPOSE_PROJECT_NAME}-server"
    local s n b e own_image=false
    for n in "${svcs[@]}"; do
        b="SERVICE_${n//-/_}_IMAGE"; [ -n "${!b:-}" ] || own_image=true
    done

    # What the server and every service on its image share from this file.
    shared() {  # shared <extra env lines...>
        if [ ${#secrets[@]} -gt 0 ]; then
            echo "    secrets:"
            for s in "${secrets[@]}"; do echo "      - $s"; done
        fi
        if [ "$kind" = postgres ]; then
            cat <<'YAML'
    environment:
      # Database connection — non-secret parts only; the URL and the password
      # arrive as secrets.
      POSTGRES_USER: ${POSTGRES_USER}
      POSTGRES_DB: ${POSTGRES_DB}
YAML
        elif [ "$kind" = sqlite ] || [ "$kind" = external ]; then
            echo "    environment:"
            echo "      DATABASE_KIND: $kind"
            echo "      DATA_DIR: /data"
        elif [ $# -gt 0 ]; then
            echo "    environment:"
        fi
        for e in "$@"; do echo "      $e"; done
        local vols=() m
        case "$kind" in sqlite|external) vols+=('${DATA_DIR}:/data') ;; esac
        # Not $([ ro ] && echo :ro): its status, 1 for rw, would stop the
        # deploy under set -e.
        case "${SHARED_MODE:-}" in
            ro) vols+=("${SHARED_DIR:?}:/shared:ro") ;;
            rw) vols+=("${SHARED_DIR:?}:/shared") ;;
        esac
        [ -n "${MOUNTS+x}" ] && for m in "${MOUNTS[@]}"; do vols+=("$m"); done
        if [ ${#vols[@]} -gt 0 ]; then
            echo "    volumes:"
            for m in "${vols[@]}"; do echo "      - $m"; done
        fi
    }

    # The environment's shared network, beside the stack's own (which naming
    # any network replaces unless it is listed too).
    networks() {  # networks <aliases...>
        [ -n "${SERVER_NETWORK:-}" ] || return 0
        echo "    networks:"
        echo "      default: {}"
        if [ $# -gt 0 ]; then
            echo "      shared:"
            echo "        aliases: [$(printf '%s, ' "$@" | sed 's/, $//')]"
        else
            echo "      shared: {}"
        fi
    }

    {
        echo "# Generated by deploy.sh for this deployment; rewritten on every deploy."
        echo "services:"
        if [ "$kind" = postgres ]; then
            cat <<'YAML'
  db:
    image: postgres:16-alpine
    container_name: ${DB_CONTAINER_NAME}
    restart: unless-stopped
    environment:
      POSTGRES_DB: ${POSTGRES_DB}
      POSTGRES_USER: ${POSTGRES_USER}
      # The postgres image reads the password from a file when given _FILE, so
      # it never appears in this container's environment.
      POSTGRES_PASSWORD_FILE: /run/secrets/postgres_password
    secrets:
      - postgres_password
    volumes:
      - ${DATA_DIR}/db:/var/lib/postgresql/data
    # No external port - only accessible within Docker network
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -U ${POSTGRES_USER}"]
      interval: 10s
      timeout: 5s
      retries: 5

YAML
        fi
        echo "  server:"
        # Named, so the services on it can run the image the server builds.
        [ "$own_image" = true ] && echo "    image: $image"
        if [ -n "${UV_EXTRAS:-}" ]; then
            echo "    build:"
            echo "      args:"
            echo "        UV_EXTRAS: \"$UV_EXTRAS\""
        fi
        local server_env=()
        [ -n "${SERVER_APP:-}" ] && server_env+=("APP_MODULE: $(yaml_list "$SERVER_APP" | sed 's/^\[//; s/\]$//')")
        [ -n "${SERVER_MIGRATE:-}" ] && server_env+=("MIGRATE_CMD: $(yaml_list "$SERVER_MIGRATE" | sed 's/^\[//; s/\]$//')")
        [ -n "${SERVER_BOOTSTRAP:-}" ] && server_env+=("BOOTSTRAP_CMD: $(yaml_list "$SERVER_BOOTSTRAP" | sed 's/^\[//; s/\]$//')")
        [ -n "${SERVER_SETUP:-}" ] && server_env+=("SETUP_CMD: $(yaml_list "$SERVER_SETUP" | sed 's/^\[//; s/\]$//')")
        shared "${server_env[@]}"
        # shellcheck disable=SC2086  # the aliases, a list
        if [ "${SERVER_NETWORK:-}" = shared ]; then networks ${NETWORK_ALIASES:-}; else networks; fi
        if [ "${SERVER_NETWORK:-}" = shared ]; then
            echo "    labels:"
            echo "      server_hosting.alias: \"$PROJECT_NAME\""
        fi
        # What the server waits for: its database, and the services that start
        # before it.
        local deps=()
        [ "$kind" = postgres ] && deps+=("db service_healthy")
        for n in "${svcs[@]}"; do
            b="SERVICE_${n//-/_}"
            local st_var="${b}_START" h_var="${b}_HEALTH"
            [ "${!st_var}" = before ] || continue
            if [ -n "${!h_var:-}" ]; then deps+=("$n service_healthy"); else deps+=("$n service_started"); fi
        done
        if [ ${#deps[@]} -gt 0 ]; then
            echo "    depends_on:"
            for e in "${deps[@]}"; do
                echo "      ${e% *}:"
                echo "        condition: ${e#* }"
            done
        fi
        for n in "${svcs[@]}"; do
            b="SERVICE_${n//-/_}"
            local img_var="${b}_IMAGE" cmd_var="${b}_COMMAND" rep_var="${b}_REPLICAS"
            local st_var="${b}_START" h_var="${b}_HEALTH" gpu_var="${b}_GPU"
            local -n penv="${b}_ENV"
            local pe=() kv
            for kv in "${penv[@]}"; do
                pe+=("${kv%%=*}: $(yaml_list "${kv#*=}" | sed 's/^\[//; s/\]$//')")
            done
            echo
            echo "  $n:"
            if [ -n "${!img_var:-}" ]; then
                # A published image, run as it is, with its own settings only.
                echo "    image: ${!img_var}"
                echo "    restart: unless-stopped"
            else
                echo "    extends:"
                echo "      file: ${SCRIPTS_DIR:?}/docker-compose.yml"
                echo "      service: server"
                echo "    image: $image"
                echo "    pull_policy: never"
                echo "    build: !reset null"
                echo "    container_name: !reset null"
                echo "    ports: !reset []"
            fi
            echo "    healthcheck:"
            if [ -n "${!h_var:-}" ]; then
                echo "      test: [\"CMD-SHELL\", $(yaml_list "${!h_var}" | sed 's/^\[//; s/\]$//')]"
                echo "      interval: 10s"
                echo "      timeout: 5s"
                echo "      retries: 5"
                echo "      start_period: 10s"
            else
                echo "      disable: true"
            fi
            # shellcheck disable=SC2086  # the command line, split into words
            [ -n "${!cmd_var:-}" ] && echo "    command: $(yaml_list ${!cmd_var})"
            echo "    deploy:"
            echo "      replicas: ${!rep_var}"
            if [ "${!gpu_var:-}" = true ]; then
                echo "      resources:"
                echo "        reservations:"
                echo "          devices:"
                echo "            - driver: nvidia"
                echo "              count: 1"
                echo "              capabilities: [gpu]"
                echo "    labels:"
                echo "      server_hosting.gpu: \"true\""
            fi
            if [ "${!st_var}" = after ]; then
                echo "    depends_on:"
                echo "      server:"
                echo "        condition: service_healthy"
            fi
            if [ -n "${!img_var:-}" ]; then
                if [ ${#pe[@]} -gt 0 ]; then
                    echo "    environment:"
                    for e in "${pe[@]}"; do echo "      $e"; done
                fi
                local mnt_var="${b}_MOUNTS[@]" m
                if [ -n "$(eval "echo \${${b}_MOUNTS+x}")" ]; then
                    echo "    volumes:"
                    for m in "${!mnt_var}"; do echo "      - $m"; done
                fi
            else
                shared "${pe[@]}"
            fi
            networks
            unset -n penv
        done
        if [ -n "${SERVER_NETWORK:-}" ]; then
            echo "networks:"
            echo "  shared:"
            echo "    name: ${SHARED_NETWORK:?}"
            echo "    external: true"
        fi
        if [ ${#secrets[@]} -gt 0 ]; then
            echo "secrets:"
            for s in "${secrets[@]}"; do
                echo "  $s:"
                echo "    environment: $(echo "$s" | tr '[:lower:]' '[:upper:]')"
            done
        fi
    } > "$path"
    chmod 600 "$path"
}

# database_url_for <kind> — the URL the server is given, mounted as a secret,
# for the stacks that build their own: postgres reads POSTGRES_USER /
# POSTGRES_PASSWORD / POSTGRES_DB. sqlite and external stacks are given theirs
# (DEPLOY_DATABASE_URL, from the product config's database_url).
database_url_for() {
    case "$1" in
        postgres) printf 'postgresql+asyncpg://%s:%s@db:5432/%s' "$POSTGRES_USER" "$POSTGRES_PASSWORD" "$POSTGRES_DB" ;;
        none)     printf '' ;;
        *) echo "ERROR: unknown database kind: $1" >&2; return 1 ;;
    esac
}
