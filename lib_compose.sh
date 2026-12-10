#!/bin/bash
# The parts of the stack that depend on how a deployment is shaped, written as
# a compose file in the deployment's state folder and added after
# docker-compose.yml, which holds only what every deployment shares.
#
# Generated rather than kept as a second static file because the shape decides
# which services and secrets exist at all, and compose can add to a service
# from a later file but never take away.

# load_shape <host conf> <env>
#   Reads from the conf setup-conf.sh wrote, for <env>:
#     MOUNTS            <host>:<container>[:ro], the mount.<label> mounts
#     MOUNT_UPLOADS / MOUNT_STATIC / MOUNT_DB
#                       a reserved folder moved off the data folder
#     WORKERS           the [worker.<name>] kinds, with WORKER_<name>_IDS,
#                       _COMMAND and _GPU
#     WORKER_IDS        every worker id, one container each
#     DEPS              the dep.<name> names, with DEP_<name>_ENV, and
#                       DEP_<name>_URL or DEP_<name>_COMPOSE for <env>, and
#                       DEP_<name>_PORT, the host port it is published on
#   <name> in a variable has "-" as "_". Sourced in a subshell, so nothing
#   else in the conf reaches the caller.
load_shape() {
    local out
    unset MOUNTS MOUNT_UPLOADS MOUNT_STATIC MOUNT_DB
    WORKERS=(); WORKER_IDS=(); DEPS=()
    out="$(bash -c '
        source "$1" >/dev/null || exit 1
        e="$2"
        isset() { [ -n "$(eval "echo \${$1+x}")" ]; }
        if isset "${e}_MOUNTS"; then v="${e}_MOUNTS[@]"; MOUNTS=("${!v}"); declare -p MOUNTS; fi
        for l in UPLOADS STATIC DB; do
            v="${e}_MOUNT_$l"; [ -n "${!v:-}" ] && printf "declare MOUNT_%s=%q\n" "$l" "${!v}"
        done
        if isset WORKERS; then
            declare -p WORKERS
            for n in "${WORKERS[@]}"; do
                b="WORKER_${n//-/_}"
                declare -p "${b}_IDS" "${b}_COMMAND" || exit 1
                isset "${b}_GPU" && declare -p "${b}_GPU"
            done
        fi
        if isset DEPS; then
            declare -p DEPS
            for n in "${DEPS[@]}"; do
                b="DEP_${n//-/_}"
                declare -p "${b}_ENV" || exit 1
                v="${e}_${b}_URL";     [ -n "${!v:-}" ] && printf "declare %s_URL=%q\n" "$b" "${!v}"
                v="${e}_${b}_COMPOSE"; [ -n "${!v:-}" ] && printf "declare %s_COMPOSE=%q\n" "$b" "${!v}"
                v="${e}_${b}_PORT";    [ -n "${!v:-}" ] && printf "declare %s_PORT=%q\n" "$b" "${!v}"
            done
        fi
        exit 0' _ "$1" "${2:?load_shape needs the environment}")" || { echo "ERROR: could not read the shape from $1" >&2; return 1; }
    eval "${out//declare /declare -g }"
    local n v
    for n in ${WORKERS[@]+"${WORKERS[@]}"}; do
        v="WORKER_${n//-/_}_IDS[@]"; WORKER_IDS+=("${!v}")
    done
    return 0
}

# check_gpu_free <compose project> — fail if a container of another project,
# labelled server_hosting.gpu, is running: a host runs one GPU worker.
check_gpu_free() {
    local others
    others="$(docker ps --filter label=server_hosting.gpu=true \
        --format '{{.Label "com.docker.compose.project"}} {{.Names}}')" || {
        echo "ERROR: could not list the running containers" >&2; return 1; }
    others="$(printf '%s\n' "$others" | awk -v p="$1" 'NF && $1 != p { print "    " $2 " (" $1 ")" }')"
    [ -z "$others" ] && return 0
    echo "ERROR: this deployment has a GPU worker, and this host already runs one:" >&2
    echo "$others" >&2
    echo "       A host runs one GPU worker. Stop that one first." >&2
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

# dep_check <name> <compose file> <host port or empty>
#   The file has exactly one service, <name>, and publishes no port itself:
#   dep.<name>.port does (#88). With a host port, the service names the one
#   port it listens on with expose:. Prints "healthy" or "started" (what the
#   server waits for: healthy when the service has a healthcheck), then the
#   port it listens on, or nothing without a host port.
dep_check() {
    local n="$1" f="$2" hp="${3:-}" svcs cfg exposed
    if ! svcs="$(docker compose -f "$f" config --services 2>&1)"; then
        echo "ERROR: dep.$n.compose: docker compose cannot read $f:" >&2
        printf '%s\n' "$svcs" | sed 's/^/    /' >&2
        return 1
    fi
    if [ "$svcs" != "$n" ]; then
        echo "ERROR: dep.$n.compose: $f must have exactly one service, named $n; it has:" >&2
        printf '%s\n' "$svcs" | sed 's/^/    /' >&2
        return 1
    fi
    # The canonical form: the one service's keys at four spaces, list items
    # at six.
    cfg="$(docker compose -f "$f" config)" || return 1
    if grep -q '^    ports:' <<< "$cfg"; then
        echo "ERROR: dep.$n.compose: $f publishes a port (ports:). Remove it: the config's" >&2
        echo "       [env.<env>] dep.$n.port publishes it, and expose: names the port it listens on." >&2
        return 1
    fi
    exposed="$(awk '/^    [a-z_]+:/ { on = ($1 == "expose:"); next }
                    on && /^      - / { v = $2; gsub(/"/, "", v); printf "%s%s", sep, v; sep = " " }' <<< "$cfg")"
    if grep -q '^    healthcheck:' <<< "$cfg"; then echo healthy; else echo started; fi
    [ -n "$hp" ] || return 0
    case "$exposed" in
        ''|*' '*)
            echo "ERROR: dep.$n.port is set, so $f must name the one port $n listens on" >&2
            echo "       with expose: (for example expose: [\"1883\"]); it has: ${exposed:-none}" >&2
            return 1 ;;
    esac
    echo "${exposed%%/*}"
}

# write_core_override <path>
#   Reads DATABASE_KIND (postgres|sqlite|external), HAVE_BOOTSTRAP_PASSWORD
#   (true|false), UV_EXTRAS, HOST_VENV (1 for use_host_venv), what load_shape
#   read, CONTAINER_NAME_PATTERN (the containers' names, %s the service),
#   COMPOSE_PROJECT_NAME and SCRIPTS_DIR (where docker-compose.yml is).
#
#   postgres: a PostgreSQL container, the server waiting for it, and its
#   password. sqlite, external: no database service; the server is given its
#   database's URL as a secret.
#
#   Every container of the server's image gets the data folder whole at /data
#   (DATA_DIR=/data), the reserved folders moved off it, and the mounts.
#
#   A worker is the server's service from docker-compose.yml (extends), with
#   what this file adds to the server, its own command, WORKER_ID and
#   SERVER_URL, and no build, port or health check. It starts once the server
#   is healthy. A GPU worker reserves the GPU and is labelled
#   server_hosting.gpu, which deploy.sh checks so a host runs one at a time.
#
#   A dependency with a compose file is included as it is, so its relative
#   paths stay its own, on this environment's network and in its compose
#   project. Only its container's name is set, in DEPS_FILE (set here, empty
#   with none), which goes right after this file. The server waits for it:
#   healthy if it has a healthcheck, started if not.
write_core_override() {
    local path="$1" kind="${DATABASE_KIND:-postgres}"
    local secrets=()
    [ "${HAVE_BOOTSTRAP_PASSWORD:-true}" = true ] && secrets+=(bootstrap_password)
    [ "$kind" = postgres ] && secrets+=(postgres_password)
    local image="${COMPOSE_PROJECT_NAME}-server"
    local s n b e i id cond
    local includes=() dep_names=() dep_conds=() dep_ports=() p checked
    for n in ${DEPS[@]+"${DEPS[@]}"}; do
        b="DEP_${n//-/_}_COMPOSE"
        [ -n "${!b:-}" ] || continue
        p="DEP_${n//-/_}_PORT"; p="${!p:-}"
        checked="$(dep_check "$n" "${!b}" "$p")" || return 1
        cond="$(sed -n 1p <<< "$checked")"
        # <host port>:<the port it listens on>, or empty: not published.
        [ -n "$p" ] && p="$p:$(sed -n 2p <<< "$checked")"
        includes+=("${!b}"); dep_names+=("$n"); dep_conds+=("$cond"); dep_ports+=("$p")
    done

    # What the server and every worker share from this file.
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
        echo "    volumes:"
        for m in "${vols[@]}"; do echo "      - $m"; done
    }

    {
        echo "# Generated by deploy.sh for this deployment; rewritten on every deploy."
        if [ ${#includes[@]} -gt 0 ]; then
            echo "include:"
            for s in "${includes[@]}"; do echo "  - path: $s"; done
        fi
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
        # Named, so the workers can run the image the server builds.
        [ ${#WORKER_IDS[@]} -gt 0 ] && echo "    image: $image"
        if [ -n "${UV_EXTRAS:-}${HOST_VENV:-}" ]; then
            echo "    build:"
            echo "      args:"
            [ -n "${UV_EXTRAS:-}" ] && echo "        UV_EXTRAS: \"$UV_EXTRAS\""
            [ -n "${HOST_VENV:-}" ] && echo "        HOST_VENV: \"$HOST_VENV\""
        fi
        shared
        # What the server waits for: its database, and the dependencies the
        # deploy runs.
        local deps=() i
        [ "$kind" = postgres ] && deps+=("db service_healthy")
        for i in "${!dep_names[@]}"; do deps+=("${dep_names[$i]} service_${dep_conds[$i]}"); done
        if [ ${#deps[@]} -gt 0 ]; then
            echo "    depends_on:"
            for e in "${deps[@]}"; do
                echo "      ${e% *}:"
                echo "        condition: ${e#* }"
            done
        fi
        for n in ${WORKERS[@]+"${WORKERS[@]}"}; do
            b="WORKER_${n//-/_}"
            local ids_var="${b}_IDS[@]" cmd_var="${b}_COMMAND" gpu_var="${b}_GPU"
            for id in "${!ids_var}"; do
                echo
                echo "  $id:"
                echo "    extends:"
                echo "      file: ${SCRIPTS_DIR:?}/docker-compose.yml"
                echo "      service: server"
                echo "    image: $image"
                echo "    pull_policy: never"
                echo "    build: !reset null"
                echo "    container_name: $(printf "${CONTAINER_NAME_PATTERN:?}" "$id")"
                echo "    ports: !reset []"
                echo "    healthcheck:"
                echo "      disable: true"
                # shellcheck disable=SC2086  # the command line, split into words
                echo "    command: $(yaml_list ${!cmd_var})"
                if [ "${!gpu_var:-}" = true ]; then
                    echo "    deploy:"
                    echo "      resources:"
                    echo "        reservations:"
                    echo "          devices:"
                    echo "            - driver: nvidia"
                    echo "              count: 1"
                    echo "              capabilities: [gpu]"
                    echo "    labels:"
                    echo "      server_hosting.gpu: \"true\""
                fi
                echo "    depends_on:"
                echo "      server:"
                echo "        condition: service_healthy"
                shared "WORKER_ID: \"$id\"" "SERVER_URL: http://server:8000"
            done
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

    # The included dependencies' container names. In a file of their own,
    # after this one: compose refuses to change an included service in the
    # file that includes it.
    DEPS_FILE="${path%.yml}.deps.yml"
    if [ ${#dep_names[@]} -gt 0 ]; then
        {
            echo "# Generated by deploy.sh: the dependencies' container names, and the"
            echo "# host ports from dep.<name>.port."
            echo "services:"
            for i in "${!dep_names[@]}"; do
                n="${dep_names[$i]}"
                echo "  $n:"
                echo "    container_name: $(printf "${CONTAINER_NAME_PATTERN:?}" "$n")"
                if [ -n "${dep_ports[$i]}" ]; then
                    echo "    ports:"
                    echo "      - \"${dep_ports[$i]}\""
                fi
            done
        } > "$DEPS_FILE"
    else
        rm -f "$DEPS_FILE"; DEPS_FILE=""
    fi
}

# database_url_for <kind> — the URL a PostgreSQL container's server is given,
# mounted as a secret: postgres reads POSTGRES_USER / POSTGRES_PASSWORD /
# POSTGRES_DB. sqlite and external stacks are given theirs
# (DEPLOY_DATABASE_URL, from the product config's db_url).
database_url_for() {
    case "$1" in
        postgres) printf 'postgresql+asyncpg://%s:%s@db:5432/%s' "$POSTGRES_USER" "$POSTGRES_PASSWORD" "$POSTGRES_DB" ;;
        none)     printf '' ;;
        *) echo "ERROR: unknown database kind: $1" >&2; return 1 ;;
    esac
}
