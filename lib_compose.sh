#!/bin/bash
# The parts of the stack that depend on how a deployment is shaped, written as
# a compose file beside the deployment's data and added after
# docker-compose.yml, which holds only what every deployment shares.
#
# Generated rather than kept as a second static file because the shape decides
# which services and secrets exist at all, and compose can add to a service
# from a later file but never take away.

# load_shape <host conf> <env>
#   Reads the services beside the server from the conf setup-conf.sh wrote,
#   into SERVICES and SERVICE_<name>_IMAGE / _COMMAND / _START /
#   _HEALTH / _REPLICAS / _GPU / _MOUNTS / _PORT / _ENV, and what <env>
#   mounts: MOUNTS (<host>:<container>[:ro]) and MOUNT_UPLOADS / MOUNT_STATIC /
#   MOUNT_DB (the reserved folders, when moved off the data folder).
#   Sourced in a subshell, so nothing else in the conf reaches the caller.
load_shape() {
    local out
    unset MOUNTS MOUNT_UPLOADS MOUNT_STATIC MOUNT_DB
    out="$(bash -c '
        source "$1" >/dev/null || exit 1
        e="$2"
        v="${e}_MOUNTS"
        if [ -n "$(eval "echo \${$v+x}")" ]; then v="${v}[@]"; MOUNTS=("${!v}"); declare -p MOUNTS; fi
        for l in UPLOADS STATIC DB; do
            v="${e}_MOUNT_$l"; [ -n "${!v:-}" ] && printf "declare MOUNT_%s=%q\n" "$l" "${!v}"
        done
        if [ -n "${SERVICES+x}" ]; then
            declare -p SERVICES
            for n in "${SERVICES[@]}"; do
                b="SERVICE_${n//-/_}"
                declare -p "${b}_START" "${b}_REPLICAS" "${b}_ENV" || exit 1
                for f in IMAGE COMMAND HEALTH GPU MOUNTS PORT; do
                    [ -n "$(eval "echo \${${b}_$f+x}")" ] && declare -p "${b}_$f"
                done
            done
        fi
        exit 0' _ "$1" "${2:?load_shape needs the environment}")" || { echo "ERROR: could not read the services from $1" >&2; return 1; }
    eval "${out//declare /declare -g }"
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
#   Reads DATABASE_KIND (postgres|sqlite|external), HAVE_BOOTSTRAP_PASSWORD
#   (true|false): whether the deployment has a bootstrap password,
#   UV_EXTRAS: the uv extras the image installs, if any, HOST_VENV (1 when
#   the venv is kept on the host, use_host_venv), what load_shape read
#   (SERVICES, MOUNTS), CONTAINER_NAME_PATTERN (the services' container names, %s the
#   service) and PROJECT_NAME, COMPOSE_PROJECT_NAME and SCRIPTS_DIR (where
#   docker-compose.yml is).
#
#   A gpu service reserves the GPU and is labelled server_hosting.gpu, which
#   deploy.sh checks so that a host runs one at a time.
#
#   postgres: the database service, the server waiting on it, and the
#   postgres password. Written so that, merged with docker-compose.yml, it is
#   exactly the stack this tooling always brought up (tests/render_check.sh).
#   sqlite, external: no database service; the server is given its database's
#   URL (a file under /data/db, or a database on the network), and its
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
        echo "    environment:"
        echo "      DATA_DIR: /data"
        if [ "$kind" = postgres ]; then
            cat <<'YAML'
      # The PostgreSQL container's database and user; the URL and the
      # password arrive as secrets.
      POSTGRES_USER: ${POSTGRES_USER}
      POSTGRES_DB: ${POSTGRES_DB}
YAML
        fi
        for e in "$@"; do echo "      $e"; done
        # The data folder, whole, at /data; a reserved folder moved off it
        # (mount.uploads, .static, .db) over its place.
        local vols=('${DATA_DIR}:/data') m
        [ -n "${MOUNT_UPLOADS:-}" ] && vols+=("$MOUNT_UPLOADS:/data/uploads")
        [ -n "${MOUNT_STATIC:-}" ] && vols+=("$MOUNT_STATIC:/data/static")
        [ -n "${MOUNT_DB:-}" ] && [ "$kind" = sqlite ] && vols+=("$MOUNT_DB:/data/db")
        [ -n "${MOUNTS+x}" ] && for m in "${MOUNTS[@]}"; do vols+=("$m"); done
        if [ ${#vols[@]} -gt 0 ]; then
            echo "    volumes:"
            for m in "${vols[@]}"; do echo "      - $m"; done
        fi
    }

    {
        echo "# Generated by deploy.sh for this deployment; rewritten on every deploy."
        echo "services:"
        if [ "$kind" = postgres ]; then
            # The database's files: <data folder>/db, or mount.db's host path.
            local pgdata='${DATA_DIR}/db'
            [ -n "${MOUNT_DB:-}" ] && pgdata="$MOUNT_DB"
            sed "s|@PGDATA@|$pgdata|" <<'YAML'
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
      - @PGDATA@:/var/lib/postgresql/data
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
        if [ -n "${UV_EXTRAS:-}${HOST_VENV:-}" ]; then
            echo "    build:"
            echo "      args:"
            [ -n "${UV_EXTRAS:-}" ] && echo "        UV_EXTRAS: \"$UV_EXTRAS\""
            [ -n "${HOST_VENV:-}" ] && echo "        HOST_VENV: \"$HOST_VENV\""
        fi
        local server_env=()
        shared "${server_env[@]}"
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
            local st_var="${b}_START" h_var="${b}_HEALTH" gpu_var="${b}_GPU" port_var="${b}_PORT"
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
                [ "${!rep_var}" = 1 ] && echo "    container_name: $(printf "${CONTAINER_NAME_PATTERN:?}" "$n")"
            else
                echo "    extends:"
                echo "      file: ${SCRIPTS_DIR:?}/docker-compose.yml"
                echo "      service: server"
                echo "    image: $image"
                echo "    pull_policy: never"
                echo "    build: !reset null"
                if [ "${!rep_var}" = 1 ]; then
                    echo "    container_name: $(printf "${CONTAINER_NAME_PATTERN:?}" "$n")"
                else
                    echo "    container_name: !reset null"
                fi
                [ -n "${!port_var:-}" ] || echo "    ports: !reset []"
            fi
            # A service with a port: published on its host port for this
            # environment (SERVICE_PORTS, name=port ...), on every interface,
            # for there is nothing in front of it.
            if [ -n "${!port_var:-}" ]; then
                local hp="" sp
                for sp in ${SERVICE_PORTS:-}; do [ "${sp%%=*}" = "$n" ] && hp="${sp#*=}"; done
                [ -n "$hp" ] || { echo "ERROR: service $n has a port but no host port for this environment" >&2; return 1; }
                echo "    ports: !override"
                echo "      - \"$hp:${!port_var}\""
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
                unset -n penv
        done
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
