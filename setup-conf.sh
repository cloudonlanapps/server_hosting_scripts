#!/usr/bin/env bash
#
# setup-conf.sh — generate and maintain a deployment's host conf.
#
# Generic: this file names no product and holds no defaults. It knows the SHAPE
# of a conf — which variables must exist, which are per-environment — because
# that is this repo's contract with a server repo. It knows none of their
# values and never invents one. Every default comes from the product defaults
# file passed in with --defaults; a required value missing from there is a hard
# error naming the variable, not an empty string and not a guess.
#
# That split is the point. A default living in this repo would be a product
# decision made in a product-agnostic place, and the first time it was wrong for
# a second product nobody would notice.
#
# Usage:
#   setup-conf.sh --defaults FILE --dir DIR [--upgrade] [--yes]
#
#   --defaults FILE  the product defaults file (required)
#   --dir DIR        the deployment directory (required)
#   --upgrade        reconfigure now regardless of version
#   --yes            take every default; ask nothing (scripted installs)
#
# Modes, chosen by comparing the conf's stamped version against the server's:
#
#   no conf yet          -> install: ask, then write.
#   same major.minor     -> nothing to do. The conf already has every setting
#                           this server version knows about; refresh the code
#                           with `just deploy <env>`.
#   major/minor differs  -> upgrade: ask again, defaulting to the current
#                           answers, and ask about settings added since.
#
# The conf is owned outright by this script and rewritten wholesale on every
# run that writes. Nothing in it is meant to be hand-edited. What survives an
# upgrade is not the file but the ANSWERS: the existing conf is sourced first,
# so each value becomes the default for the prompt that regenerates it.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

DEFAULTS_FILE=""
DIR=""
FORCE_UPGRADE=0
ASSUME_YES=0

while [ $# -gt 0 ]; do
    case "$1" in
        --defaults)   shift; DEFAULTS_FILE="${1:-}" ;;
        --defaults=*) DEFAULTS_FILE="${1#*=}" ;;
        --dir)        shift; DIR="${1:-}" ;;
        --dir=*)      DIR="${1#*=}" ;;
        --upgrade)    FORCE_UPGRADE=1 ;;
        --yes|-y)     ASSUME_YES=1 ;;
        -h|--help)    sed -n '3,40p' "$0"; exit 0 ;;
        *) echo "ERROR: unknown option: $1" >&2; exit 2 ;;
    esac
    shift || true
done

[ -n "$DEFAULTS_FILE" ] || { echo "ERROR: --defaults is required" >&2; exit 2; }
[ -f "$DEFAULTS_FILE" ] || { echo "ERROR: no such defaults file: $DEFAULTS_FILE" >&2; exit 2; }
[ -n "$DIR" ] || { echo "ERROR: --dir is required" >&2; exit 2; }

mkdir -p "$DIR"
DIR="$(cd "$DIR" && pwd)"

# The deployment directory holds what this tooling puts there and nothing else.
# Anything more means --dir names some other directory, and writing a conf and
# a justfile into it would mix a deployment into someone's files.
_unexpected=()
for _e in "$DIR"/* "$DIR"/.[!.]*; do
    [ -e "$_e" ] || continue
    case "$(basename "$_e")" in
        host_*_server.conf|justfile|backup|server_hosting_scripts) ;;
        *) _unexpected+=("$(basename "$_e")") ;;
    esac
done
if [ ${#_unexpected[@]} -gt 0 ]; then
    echo "ERROR: $DIR is not a deployment directory. It holds:" >&2
    printf '         %s\n' "${_unexpected[@]}" >&2
    echo "       Move or remove them, or give another --dir." >&2
    exit 1
fi

# ── The environments ────────────────────────────────────────────────────────
# Fixed here, not chosen by a product. These names carry tooling semantics:
# `dev` is the only environment allowed to track a commit rather than a branch,
# and the only one exposed beyond localhost (deploy-conf.sh enforces both). A
# product that invented its own set would silently lose that handling, so a
# product picks VALUES for these environments, never the set itself.
KNOWN_ENVS=(prod beta dev)

# The product config standard this tooling implements, docs/user_manual.conf.
CONF_FORMAT=0.1.0

# What each environment is called when a person is asked about it. Prompts only:
# the conf, the container names and every script keep the short forms.
declare -A ENV_LABEL=([prod]=PRODUCTION [beta]=BETA [dev]=DEVELOPMENT)

env_labels() {  # env_labels "prod dev" -> "PRODUCTION DEVELOPMENT"
    local out=() e
    for e in $1; do out+=("${ENV_LABEL[$e]:-$e}"); done
    printf '%s' "${out[*]}"
}

# Exact match on the long name, case and all. Not a nicety withheld: typing
# PRODUCTION in full is the moment to notice you did not mean to, and accepting
# "prod" or "Dev" would let the most consequential answer in the run be given by
# reflex.
env_from_label() {
    local e
    for e in "${KNOWN_ENVS[@]}"; do
        [ "$1" = "${ENV_LABEL[$e]}" ] && { printf '%s' "$e"; return 0; }
    done
    return 1
}

# What a fresh host serves when it has no conf yet. A new install is somebody's
# dev box far more often than it is a production one, and defaulting to prod
# would make the wrong accident easy.
DEFAULT_ENVS="dev"

# ── The product config ──────────────────────────────────────────────────────
# Plain INI, parsed here. It is data, not code: a product cannot run anything,
# shadow a function, or set a variable this script relies on — which a sourced
# bash file could all do by accident.
#
# Sections:
#   [product]           identity
#   [tooling]           which server_hosting_scripts build, and the version ref
#   [env.<name>]        branch / port / websites for one environment, and
#                       port.<service> for a service that publishes one
#   [server_env]        env passthrough for every environment
#   [server_env.<name>] env passthrough for one environment only
#   [server]            how the server runs: database_url = where its
#                       database is (per environment in [env.<name>]),
#                       extras = uv extras to install, app / migrate /
#                       bootstrap / setup = what the server container runs
#   [service.<name>]    a service beside the server: the server's image or
#                       a published one, started before the server (which
#                       waits for it) or after it
#   [mounts]            host directories mounted into the server and its
#                       processes: <label> = <host path>:<container path>[:ro]
#
# The server's system tools are not here: they are the server repo's
# sys_tools.lock, installed on base0 by the image build.
#
# A leading @ means "read from pass" — which the deploy tooling already treats
# as the signal to mount the value as a secret file rather than an environment
# variable. Paths are absolute: nothing here assumes how a pass store is laid
# out.
declare -A PC          # "section.key" -> value
declare -A PC_KEYS     # "section"     -> space-separated keys, in file order
PC_SECTIONS=()         # every section, in file order, keys or not

parse_product_conf() {
    local file="$1" section="" line key value _t
    while IFS= read -r line || [ -n "$line" ]; do
        line="${line%$'\r'}"
        # Leading whitespace is not meaningful, and a value may legitimately
        # start with '#' — a colour, for one — so a line is only a comment when
        # the FIRST non-blank character is '#' or ';'.
        _t="${line#"${line%%[![:space:]]*}"}"
        case "$_t" in
            ''|'#'*|';'*) continue ;;
            '['*']')
                section="${_t#[}"; section="${section%]}"
                case " ${PC_SECTIONS[*]} " in *" $section "*) ;; *) PC_SECTIONS+=("$section") ;; esac
                continue ;;
        esac
        line="$_t"
        [ -n "$section" ] || { echo "ERROR: $file: '$line' appears before any [section]" >&2; exit 1; }
        case "$line" in
            *=*) ;;
            *) echo "ERROR: $file: no '=' in line: $line" >&2; exit 1 ;;
        esac
        key="${line%%=*}"; value="${line#*=}"
        # trim surrounding whitespace from both halves
        key="${key#"${key%%[![:space:]]*}"}"; key="${key%"${key##*[![:space:]]}"}"
        value="${value#"${value%%[![:space:]]*}"}"; value="${value%"${value##*[![:space:]]}"}"
        PC["$section.$key"]="$value"
        PC_KEYS["$section"]="${PC_KEYS["$section"]:-}${PC_KEYS["$section"]:+ }$key"
    done < "$file"
}

# env_ref <env> — what that environment deploys. dev says `ref`, the rest `branch`.
env_ref() {
    if [ "$1" = dev ]; then pc "env.$1" ref; else pc "env.$1" branch; fi
}

env_name() { printf '%s' "$1" | tr '[:lower:]' '[:upper:]'; }

# The bare pass path behind an @value, for the secrets this tooling reads
# itself rather than passing to the server.
pass_of() { printf '%s' "${1#@}"; }

# pc <section> <key> [default] — a missing key with no default is fatal, by name.
pc() {
    local k="$1.$2"
    if [ -n "${PC[$k]+x}" ]; then printf '%s' "${PC[$k]}"; return 0; fi
    if [ $# -ge 3 ]; then printf '%s' "$3"; return 0; fi
    echo "ERROR: $DEFAULTS_FILE does not set [$1] $2" >&2
    # Inside $( ), `exit` ends only the subshell; without this the caller would
    # carry on and write the empty value it just failed to produce.
    kill -TERM $$ 2>/dev/null
    exit 1
}

die() { echo "ERROR: $DEFAULTS_FILE: $1" >&2; shift; local l; for l in "$@"; do echo "       $l" >&2; done; exit 1; }

parse_product_conf "$DEFAULTS_FILE"

# [server] was merged into [product] (docs/user_manual.conf 0.1.0). Each of its
# keys is named with where it went, so moving a config is a matter of reading.
if [ -n "${PC_KEYS[server]+x}" ] || case " ${PC_SECTIONS[*]} " in *" server "*) true ;; *) false ;; esac; then
    for _k in ${PC_KEYS[server]:-}; do
        case "$_k" in
            app|migrate|bootstrap|setup)
                die "[server] $_k is no longer read. The server container runs" \
                    "<package>_migrate, <package>_bootstrap and <package>.main:app, from the" \
                    "server repo (docs/user_manual.conf, \"The server repo's contract\")." ;;
            database_url) die "[server] database_url is no longer read. Set [product] db_type = sqlite or" \
                    "postgres, and db_url in [env.<env>] if the default does not fit." ;;
            extras) die "[server] extras is now [product] uv_extras." ;;
            shared|network) die "[server] $_k is no longer read. A deployment has its own network" \
                    "and no shared folder: a server fetches what it needs from another one" \
                    "(its <package>_bootstrap) or is given its address in [server_env]." ;;
            max_upload_mb) die "[server] max_upload_mb is no longer read. The upload limit is the app's" \
                    "setting, in [server_env], and nginx's, in the file [product] nginx names." ;;
            *) die "[server] $_k is not a known setting. [server] is merged into [product]." ;;
        esac
    done
    die "[server] is merged into [product]: remove the section."
fi

case " ${PC_SECTIONS[*]} " in *" mounts "*)
    die "[mounts] is no longer read. Each mount is mount.<label> = <host path>:<container path>[:ro]" \
        "in [product], and the same label in [env.<env>] replaces it for that environment." ;;
esac

# A section this file does not know is an error, not something to skip: a typo
# in a section name ([server-env], [env.production]) would otherwise drop every
# setting under it without a word, and the server would start on its defaults.
known_section() {
    case "$1" in
        product|tooling|nginx|email_service|server_env) return 0 ;;
        service.*)
            # A service name is a compose service name and part of a shell
            # variable name in the conf: lowercase, digits and '-'.
            case "${1#service.}" in ''|server|db|*[!a-z0-9-]*) return 1 ;; esac
            return 0 ;;
        env.*|email_service.*|server_env.*)
            local e
            for e in "${KNOWN_ENVS[@]}"; do [ "${1#*.}" = "$e" ] && return 0; done
            return 1 ;;
    esac
    return 1
}
# [image] chose the template and added apt packages. A server's system tools
# are now its repo's sys_tools.lock (#71), on one base0 for every product.
for _s in "${PC_SECTIONS[@]}"; do
    [ "$_s" = image ] || continue
    echo "ERROR: $DEFAULTS_FILE: [image] is no longer read. Remove it: a server's" >&2
    echo "       system tools are the server repo's sys_tools.lock (sys_tools = apt" >&2
    echo "       packages, appimage.<command> = <https URL> sha256:<hex>)." >&2
    exit 1
done
for _s in "${PC_SECTIONS[@]}"; do
    known_section "$_s" || {
        echo "ERROR: $DEFAULTS_FILE: unknown section [$_s]" >&2
        echo "       Known: [product] [tooling] [nginx] [env.<env>] [email_service] [email_service.<env>]" >&2
        echo "              [server_env] [server_env.<env>], where <env> is one of: ${KNOWN_ENVS[*]}" >&2
        echo "              [service.<name>], <name> in lowercase, digits and '-', not server or db" >&2
        exit 1; }
done

# [product] holds what the product is, and nothing for the app: a setting for
# the app goes in [server_env], which is passed to it.
PRODUCT_KEYS=" company_id project git_url git_token db_type uv_extras "
for _k in ${PC_KEYS[product]:-}; do
    case "$PRODUCT_KEYS" in *" $_k "*) continue ;; esac
    case "$_k" in mount.*) continue ;; esac
    case "$_k" in
        name) die "[product] name is no longer read. Remove it: the" \
                  "product's name is the PRODUCT_NAME file in the server repo." ;;
    esac
    die "[product] $_k is not a product setting. A setting for the app goes in [server_env]."
done

# [nginx] is for nginx alone: each key becomes NGINX_<KEY> in the host conf,
# where setup-nginx.sh and audit-security.sh read it over security.conf. None
# of it reaches the server.
NGINX_KEYS=" auth_path api_path rate_api api_burst public_write_path rate_public_write public_write_burst "
for k in ${PC_KEYS[nginx]:-}; do
    case "$NGINX_KEYS" in
        *" $k "*) ;;
        *) echo "ERROR: $DEFAULTS_FILE: [nginx] $k is not a known nginx setting (${NGINX_KEYS# })" >&2; exit 1 ;;
    esac
done

# conf_safe <where> <value> — a value written into the conf between double
# quotes, which a quote, a $ or a backquote would break out of.
conf_safe() {
    case "$2" in *'"'*|*'$'*|*'`'*|*'\'*)
        echo "ERROR: $DEFAULTS_FILE: $1 may not contain \", \$, \` or \\: $2" >&2; exit 1 ;;
    esac
}

# Placeholders in a service's settings, as native_deploy has them, filled with
# what they are inside the container: <data> the data directory, <server_url>
# the server as the services beside it reach it.
container_value() {
    local v="$1"
    v="${v//<data>/\/data}"; v="${v//<server_url>/http:\/\/server:8000}"
    printf '%s' "$v"
}

# svc_port_var <env> <service> — the host conf variable of that host port.
svc_port_var() { printf '%s_PORT_%s' "$1" "${2//-/_}"; }

# env_value <env> <value> — container_value, and <port.<service>> filled with
# that service's host port in <env>. A placeholder naming no service with a
# port is an error, not a literal left for the server to choke on.
env_value() {
    local e="$1" v; v="$(container_value "$2")"
    local n pv
    for n in "${PORTED_SERVICES[@]}"; do
        pv="$(svc_port_var "$e" "$n")"; v="${v//<port.$n>/${!pv}}"
    done
    printf '%s' "$v"
}

# db_type: the database's type, for every environment. db_url in
# [env.<env>] names that environment's database when the default does not fit:
#   sqlite    left out: sqlite:///<data>/db/sqlite_db.db. Given: a file under
#             <data>/db/ only, so it lives with the data.
#   postgres  left out: a PostgreSQL container for the environment, with its
#             postgres_password. Given: a pass entry holding the full URL, or
#             a postgresql:// URL without a password, and no container.
# The kind decided here, per environment: sqlite, postgres (a container) or
# external (a database the deploy does not run).
DB_TYPE="$(pc product db_type)"
case "$DB_TYPE" in sqlite|postgres) ;; *) die "[product] db_type must be sqlite or postgres, got '$DB_TYPE'" ;; esac
declare -A DB_KIND DB_URL
for e in "${KNOWN_ENVS[@]}"; do
    _u="${PC[env.$e.db_url]:-}"
    conf_safe "[env.$e] db_url" "$_u"
    if [ "$DB_TYPE" = sqlite ]; then
        [ -n "$_u" ] || _u='sqlite:///<data>/db/sqlite_db.db'
        [[ "$_u" =~ ^sqlite:///\<data\>/db/[^/].* ]] && [[ "$_u" != *..* ]] \
            || die "[env.$e] db_url: a sqlite file goes under <data>/db/ (sqlite:///<data>/db/<file>), got: $_u"
        DB_KIND[$e]=sqlite
    elif [ -z "$_u" ]; then
        DB_KIND[$e]=postgres
    else
        case "$_u" in
            @*) ;;
            postgresql://*|postgresql+*://*|postgres://*)
                case "$_u" in *://*:*@*) die "[env.$e] db_url has a password in it; keep the URL in pass and write @<entry>" ;; esac ;;
            *) die "[env.$e] db_url must be a pass entry (@...) or a postgresql:// URL, got: $_u" ;;
        esac
        DB_KIND[$e]=external
    fi
    DB_URL[$e]="$_u"
    if [ "${DB_KIND[$e]}" = postgres ]; then
        [ -n "${PC[env.$e.postgres_password]:-}" ] \
            || die "[env.$e] postgres_password is required: db_type is postgres and no db_url is given," \
                   "so the deploy runs a PostgreSQL container for $e."
    elif [ -n "${PC[env.$e.postgres_password]+x}" ]; then
        die "[env.$e] postgres_password, but there is no PostgreSQL container for $e" \
            "(db_type $DB_TYPE${PC[env.$e.db_url]:+, db_url given}). Remove it."
    fi
done

# A host path starts at / or ~ (this host's home), or at ./ for a folder kept
# beside the product config (a broker's configuration).
# host_path <where> <path> — sets HOST_PATH to it, made absolute.
host_path() {
    case "$2" in
        "~"|"~/"*) HOST_PATH="$HOME${2#\~}" ;;
        /*) HOST_PATH="$2" ;;
        ./*) HOST_PATH="$(cd "$(dirname "$DEFAULTS_FILE")" && pwd)/${2#./}" ;;
        *) die "$1: the host path must start with /, ~ or ./: $2" ;;
    esac
}
# A container path the deploy uses itself, or one below it, is not given away.
tooling_path() {
    case "$1" in
        /|/app|/app/*|/data|/data/*|/run|/run/*|/srv/packs|/srv/packs/*|/srv/pyenv|/srv/pyenv/*) return 0 ;;
    esac
    return 1
}
# mount_spec <where> <spec> — <host path>:<container path>[:ro]: checks one,
# and sets MOUNT_SPEC to it with the host path made absolute.
mount_spec() {
    local where="$1" _m="$2" _h _c _o _x
    conf_safe "$where" "$_m"
    IFS=: read -r _h _c _o _x <<<"$_m"
    host_path "$where" "$_h"; _h="$HOST_PATH"
    case "$_c" in /*) ;; *) die "$where: the container path must be absolute: $_m" ;; esac
    tooling_path "${_c%/}" && die "$where: $_c is the tooling's own"
    case "$_o" in ''|ro) ;; *) die "$where: the only option is ro: $_m" ;; esac
    [ -z "$_x" ] || die "$where: <host path>:<container path>[:ro], got: $_m"
    MOUNT_SPEC="$_h:$_c${_o:+:$_o}"
}
# mount.<label> in [product], for every environment; the same label in
# [env.<env>] replaces it there. uploads, static and db are reserved: a host
# path only, for a folder the app always sees at /data/uploads, /data/static
# and /data/db (db: the PostgreSQL container's data with a container).
declare -A ENV_MOUNTS ENV_RESERVED
for e in "${KNOWN_ENVS[@]}"; do
    _labels=()
    for _k in ${PC_KEYS[product]:-} ${PC_KEYS[env.$e]:-}; do
        case "$_k" in mount.*) ;; *) continue ;; esac
        case " ${_labels[*]} " in *" ${_k#mount.} "*) ;; *) _labels+=("${_k#mount.}") ;; esac
    done
    ENV_MOUNTS[$e]=""
    for _l in ${_labels[@]+"${_labels[@]}"}; do
        if [ -n "${PC[env.$e.mount.$_l]+x}" ]; then _where="[env.$e] mount.$_l"; _m="${PC[env.$e.mount.$_l]}"
        else _where="[product] mount.$_l"; _m="${PC[product.mount.$_l]}"; fi
        [[ "$_l" =~ ^[a-z][a-z0-9_-]*$ ]] \
            || die "$_where: a label is lowercase letters, digits, - and _, starting with a letter"
        [ -n "$_m" ] || die "$_where is empty"
        case "$_l" in
            uploads|static|db)
                conf_safe "$_where" "$_m"
                case "$_m" in *:*) die "$_where takes a host path only, without a container path or :ro: $_m" ;; esac
                if [ "$_l" = db ] && [ "${DB_KIND[$e]}" = external ]; then
                    die "$_where: the database is not on this host (db_url is given), so there is nothing to mount"
                fi
                host_path "$_where" "$_m"; ENV_RESERVED[$e.$_l]="$HOST_PATH" ;;
            *)
                mount_spec "$_where" "$_m"
                ENV_MOUNTS[$e]="${ENV_MOUNTS[$e]}${ENV_MOUNTS[$e]:+$'\n'}$MOUNT_SPEC" ;;
        esac
    done
done

# [service.<name>]: a service beside the server.
#   image    a published image (eclipse-mosquitto:2); without one, the
#            server's own image, with the server's settings, secrets and mounts
#   command  what it runs (required on the server's image)
#   start    before: the server waits for it (healthy, if it has a health
#            check); after (default): it waits for the server to be healthy
#   health   a shell command that succeeds once it is ready
#   replicas how many (default 1); gpu = true gives it the host's GPU
#   mounts   on a published image: what it is given from the host, in
#            [mounts]' form, space-separated (its configuration, say)
#   port     the port it listens on inside its container: it is published
#            on a host port, port.<name> in each [env.<env>], on every
#            interface (nginx fronts the server, and carries only HTTP).
#            <port.<name>> in a [server_env] value is that host port.
# Every other key is a setting for that service alone, upper-cased like the
# server's. A service on a published image gets those and nothing else.
valid_port() { case "$1" in ''|*[!0-9]*) return 1 ;; esac; [ "$1" -ge 1 ] && [ "$1" -le 65535 ]; }
SERVICE_NAMES=(); PORTED_SERVICES=()
for _s in "${PC_SECTIONS[@]}"; do
    case "$_s" in service.*) ;; *) continue ;; esac
    _n="${_s#service.}"
    _img="${PC[$_s.image]:-}"
    [ -n "$_img" ] || [ -n "${PC[$_s.command]:-}" ] || { echo "ERROR: $DEFAULTS_FILE: [$_s] runs on the server's image, so it must set command" >&2; exit 1; }
    case "$_img" in *[!a-zA-Z0-9./:@_-]*) echo "ERROR: $DEFAULTS_FILE: [$_s] image must be an image reference, got '$_img'" >&2; exit 1 ;; esac
    case "${PC[$_s.start]:-after}" in before|after) ;; *) echo "ERROR: $DEFAULTS_FILE: [$_s] start must be before or after, not '${PC[$_s.start]}'" >&2; exit 1 ;; esac
    _r="${PC[$_s.replicas]:-1}"
    case "$_r" in ''|*[!0-9]*|0) echo "ERROR: $DEFAULTS_FILE: [$_s] replicas must be a whole number from 1, got '$_r'" >&2; exit 1 ;; esac
    # gpu = true: the service gets this host's GPU. One GPU service per host,
    # so one replica of one service at most.
    case "${PC[$_s.gpu]:-false}" in
        false) ;;
        true)
            [ "$_r" = 1 ] || { echo "ERROR: $DEFAULTS_FILE: [$_s] a gpu service runs once (replicas = 1)" >&2; exit 1; }
            [ -z "${_gpu_svc:-}" ] || { echo "ERROR: $DEFAULTS_FILE: [$_s] and [service.$_gpu_svc] both want the GPU; a host runs one GPU service" >&2; exit 1; }
            _gpu_svc="$_n" ;;
        *) echo "ERROR: $DEFAULTS_FILE: [$_s] gpu must be true or false, not '${PC[$_s.gpu]}'" >&2; exit 1 ;;
    esac
    if [ -n "${PC[$_s.port]+x}" ]; then
        valid_port "${PC[$_s.port]}" || { echo "ERROR: $DEFAULTS_FILE: [$_s] port must be a port number, got '${PC[$_s.port]}'" >&2; exit 1; }
        [ "$_r" = 1 ] || { echo "ERROR: $DEFAULTS_FILE: [$_s] a service with a port runs once (replicas = 1)" >&2; exit 1; }
        PORTED_SERVICES+=("$_n")
    fi
    if [ -n "${PC[$_s.mounts]+x}" ]; then
        [ -n "$_img" ] || { echo "ERROR: $DEFAULTS_FILE: [$_s] mounts: a service on the server's image has the server's [mounts]" >&2; exit 1; }
        declare -a "SERVICE_MOUNTS_${_n//-/_}=()"
        for _m in ${PC[$_s.mounts]}; do
            mount_spec "[$_s] mounts" "$_m"
            eval "SERVICE_MOUNTS_${_n//-/_}+=(\"\$MOUNT_SPEC\")"
        done
    fi
    for _k in ${PC_KEYS[$_s]:-}; do
        conf_safe "[$_s] $_k" "${PC[$_s.$_k]}"
        case "${PC[$_s.$_k]}" in *'<port.'*) echo "ERROR: $DEFAULTS_FILE: [$_s] $_k: <port.…> is a host port, for the server's settings ([server_env]); a service beside it reaches another by name" >&2; exit 1 ;; esac
        case "${PC[$_s.$_k]}" in @*) echo "ERROR: $DEFAULTS_FILE: [$_s] $_k: a service takes no secrets of its own; one on the server's image has the server's" >&2; exit 1 ;; esac
    done
    SERVICE_NAMES+=("$_n")
done
# uv_extras: comma-separated, [product] for every environment, and
# [env.<env>] adding to it for one.
extras_of() {  # extras_of <env> — product's, then the environment's, no repeats
    local out=() x
    for x in $(printf '%s,%s' "${PC[product.uv_extras]:-}" "${PC[env.$1.uv_extras]:-}" | tr ', ' '\n\n'); do
        case " ${out[*]} " in *" $x "*) ;; *) out+=("$x") ;; esac
    done
    local IFS=,; printf '%s' "${out[*]}"
}
for _s in product env.prod env.beta env.dev; do
    case "${PC[$_s.uv_extras]:-}" in *[!a-z0-9,_\ -]*)
        die "[$_s] uv_extras must be comma-separated extra names, got '${PC[$_s.uv_extras]}'" ;; esac
done


PRODUCT_PROJECT="$(pc product project)"
PRODUCT_GIT_URL="$(pc product git_url)"
PRODUCT_STACK_PREFIX="$(pc product company_id '')"
# The token that clones git_url, for every environment: they all clone the
# same repo.
GIT_TOKEN="$(pc product git_token '')"

# The image is built by cloning over http(s), with the token handed to git by
# an askpass helper. An ssh URL would need a key inside the build.
case "$PRODUCT_GIT_URL" in
    https://*|http://*) ;;
    *) echo "ERROR: $DEFAULTS_FILE: [product] git_url must be an https:// (or http://) URL, got: $PRODUCT_GIT_URL" >&2; exit 1 ;;
esac

# Derived, not declared: repeating them in every product config would be two
# more values to get wrong for no decision gained.
PRODUCT_CONF_NAME="host_${PRODUCT_PROJECT}_server.conf"

# The keys an [env.<env>] takes. Anything else is a setting for the app, which
# goes in [server_env.<env>]. port.<service> belongs to [service.<name>].
ENV_KEYS=" branch ref port websites domain db_url uv_extras use_host_venv bootstrap_password postgres_password "
# Every environment must be fully described, so a host cannot select one that
# turns out to be half-configured.
for e in "${KNOWN_ENVS[@]}"; do
    for _k in ${PC_KEYS[env.$e]:-}; do
        case "$ENV_KEYS" in *" $_k "*) continue ;; esac
        case "$_k" in
            port.*|mount.*) continue ;;
            secret_key) die "[env.$e] secret_key is no longer read. Put it in [server_env.$e] as" \
                            "secret_key = @<pass entry>: the app still gets /run/secrets/secret_key." ;;
            git_token|github_token) die "[env.$e] $_k is no longer read. The token that clones the server repo" \
                            "is [product] git_token, one for every environment." ;;
            database_url) die "[env.$e] database_url is now db_url (see [product] db_type)." ;;
        esac
        die "[env.$e] $_k is not an environment setting. A setting for the app goes in [server_env.$e]."
    done
    # prod and beta must track a branch so they can move forward; only dev may
    # be pinned to a tag or a commit, so only dev takes a `ref`.
    if [ "$e" = dev ]; then
        [ -n "${PC[env.$e.ref]+x}" ] || { echo "ERROR: $DEFAULTS_FILE has no [env.$e] ref" >&2; exit 1; }
        [ -n "${PC[env.$e.branch]+x}" ] && die "[env.dev] uses 'branch'; dev names a branch, tag or commit as 'ref'."
    else
        [ -n "${PC[env.$e.branch]+x}" ] || { echo "ERROR: $DEFAULTS_FILE has no [env.$e] branch" >&2; exit 1; }
        [ -n "${PC[env.$e.ref]+x}" ] && { echo "ERROR: [env.$e] uses 'ref'; only dev may be pinned to a tag or commit. Use 'branch'." >&2; exit 1; }
    fi
    [ -n "${PC[env.$e.port]+x}" ]   || { echo "ERROR: $DEFAULTS_FILE has no [env.$e] port" >&2; exit 1; }
    valid_port "${PC[env.$e.port]}" || die "[env.$e] port must be a port number, got '${PC[env.$e.port]}'"
    for _k in ${PC_KEYS[env.$e]:-}; do
        case "$_k" in port.*) ;; *) continue ;; esac
        case " ${PORTED_SERVICES[*]} " in
            *" ${_k#port.} "*) valid_port "${PC[env.$e.$_k]}" || { echo "ERROR: $DEFAULTS_FILE: [env.$e] $_k must be a port number, got '${PC[env.$e.$_k]}'" >&2; exit 1; } ;;
            *) echo "ERROR: $DEFAULTS_FILE: [env.$e] $_k, but [service.${_k#port.}] has no port" >&2; exit 1 ;;
        esac
    done
    for _n in "${PORTED_SERVICES[@]}"; do
        [ -n "${PC[env.$e.port.$_n]+x}" ] || { echo "ERROR: $DEFAULTS_FILE: [service.$_n] has a port, so [env.$e] needs port.$_n" >&2; exit 1; }
    done
    # websites = *: any origin may call the API (#77), for testing on a LAN
    # without a domain. Only alone: "*" in a list would read as a domain.
    case ",$(pc "env.$e" websites '' | tr -d ' ')," in
        ,\*,) ;;
        *\**) echo "ERROR: $DEFAULTS_FILE: [env.$e] websites = * must stand alone, got '${PC[env.$e.websites]}'" >&2; exit 1 ;;
    esac
    # domain (#80): a bare host name. [server_env] is the app's and is not
    # compared with it.
    _dom="$(pc "env.$e" domain '')"
    if [ -n "$_dom" ] && ! [[ "$_dom" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]]; then
        echo "ERROR: $DEFAULTS_FILE: [env.$e] domain must be a bare host name (no https://, port or path), got '$_dom'" >&2; exit 1
    fi
    # use_host_venv: keep this environment's venv on the host (#71).
    case "$(pc "env.$e" use_host_venv false)" in true|false) ;; *)
        echo "ERROR: $DEFAULTS_FILE: [env.$e] use_host_venv must be true or false, got '${PC[env.$e.use_host_venv]}'" >&2; exit 1 ;;
    esac
    # The secrets this tooling reads itself are pass entries.
    for _k in bootstrap_password postgres_password; do
        [ -z "${PC[env.$e.$_k]:-}" ] && continue
        case "${PC[env.$e.$_k]}" in @?*) ;; *) die "[env.$e] $_k must be a pass entry (@<entry>)" ;; esac
    done
done
case "${GIT_TOKEN:-@x}" in @?*) ;; *) die "[product] git_token must be a pass entry (@<entry>)" ;; esac


# <port.<name>> must name a service with a port: checked here, so a typo is
# refused before anything is asked rather than reaching the server as text.
for _s in server_env $(for e in "${KNOWN_ENVS[@]}"; do echo "server_env.$e"; done); do
    for _k in ${PC_KEYS[$_s]:-}; do
        _v="${PC[$_s.$_k]}"
        while [[ "$_v" == *'<port.'* ]]; do
            _v="${_v#*<port.}"; _n="${_v%%>*}"
            case " ${PORTED_SERVICES[*]} " in *" $_n "*) ;; *)
                echo "ERROR: $DEFAULTS_FILE: [$_s] $_k: <port.$_n> names no service with a port" >&2; exit 1 ;; esac
        done
    done
done

CONF="$DIR/$PRODUCT_CONF_NAME"

# ── Prompting ───────────────────────────────────────────────────────────────
tty_ok() { { true >/dev/tty; } 2>/dev/null; }

ask() {  # ask VAR "Prompt" — the current value of VAR is the default
    local var="$1" prompt="$2" def="${!1:-}"
    if [ "$ASSUME_YES" != 1 ] && tty_ok; then
        printf '%s [%s]: ' "$prompt" "$def" > /dev/tty
        local ans=""; read -r ans < /dev/tty || true
        printf -v "$var" '%s' "${ans:-$def}"
    else
        printf -v "$var" '%s' "$def"
    fi
}

# ── The server's config-schema version ──────────────────────────────────────
# Fetched, never assumed. A failed fetch that fell through to "no upgrade
# needed" would reproduce exactly the silence this mechanism exists to remove,
# so it is fatal.
# shellcheck source=lib_git.sh
source "$SCRIPT_DIR/lib_git.sh"

# fetch_server_file <git-url> <ref> <token-pass-path> <file> — prints the file
# at that ref. Returns 1 when the fetch fails, 2 when the ref has no such file.
fetch_server_file() {
    local url="$1" ref="$2" tokpass="${3:-}" file="$4" work token="" err out
    # Any git host: a shallow fetch of the one ref, then the file read from it.
    if [ -n "$tokpass" ]; then
        if ! token="$(pass show "$(pass_of "$tokpass")" | head -1)" || [ -z "$token" ]; then
            echo "ERROR: could not read the git token from pass: $(pass_of "$tokpass")" >&2
            return 1
        fi
    fi
    work="$(mktemp -d)"
    if ! err="$(git init -q "$work" 2>&1 \
            && git_token_run "$token" git -C "$work" fetch -q --depth 1 "$url" "$ref" 2>&1)"; then
        echo "$err" | sed 's/^/    git: /' >&2
        rm -rf "$work"; return 1
    fi
    out="$(git -C "$work" ls-tree --name-only FETCH_HEAD -- "$file" 2>&1)" || {
        echo "    git: $out" >&2; rm -rf "$work"; return 1; }
    [ "$out" = "$file" ] || { rm -rf "$work"; return 2; }
    out="$(git -C "$work" show "FETCH_HEAD:$file" 2>&1)" || {
        echo "    git: $out" >&2; rm -rf "$work"; return 1; }
    rm -rf "$work"
    printf '%s' "$out"
}

fetch_server_version() {  # <git-url> <ref> <token-pass-path>
    local out
    out="$(fetch_server_file "$1" "${2:-main}" "${3:-}" VERSION)" || return 1
    out="$(printf '%s' "$out" | tr -d '[:space:]')"
    [ -n "$out" ] || return 1
    printf '%s' "$out"
}

vminor() { printf '%s' "$1" | cut -d. -f1-2; }

# Test seam: a file named by SETUP_CONF_TEST_HOOK is sourced here, so the
# version fetch can be stubbed without network or a token.
# shellcheck disable=SC1090
[ -n "${SETUP_CONF_TEST_HOOK:-}" ] && [ -f "$SETUP_CONF_TEST_HOOK" ] && source "$SETUP_CONF_TEST_HOOK"

# ── Confirm the product ─────────────────────────────────────────────────────
# Before any question, so a wrong config is caught before its questions are
# answered. The name is the server repo's PRODUCT_NAME on main, the default
# branch of every server repo; no environment is chosen yet, so the first token
# any environment names is used. The club a club server is for comes from
# [server_env] club_name. Under --yes nothing is asked and nothing is fetched.
if [ "$ASSUME_YES" != 1 ] && tty_ok; then
    _tok=""
    _tok="$GIT_TOKEN"
    echo "==> Reading the product's name from $PRODUCT_GIT_URL (main)"
    _rc=0; PRODUCT_DISPLAY_NAME="$(fetch_server_file "$PRODUCT_GIT_URL" main "$_tok" PRODUCT_NAME)" || _rc=$?
    case "$_rc" in
        0) PRODUCT_DISPLAY_NAME="$(printf '%s' "$PRODUCT_DISPLAY_NAME" | head -1 | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')"
           [ -n "$PRODUCT_DISPLAY_NAME" ] || {
               echo "ERROR: PRODUCT_NAME on main in $PRODUCT_GIT_URL is empty" >&2; exit 1; } ;;
        2) echo "ERROR: $PRODUCT_GIT_URL has no PRODUCT_NAME on main." >&2
           echo "       Every server repo names its product there, beside VERSION." >&2
           exit 1 ;;
        *) echo "ERROR: could not read PRODUCT_NAME from $PRODUCT_GIT_URL at main" >&2; exit 1 ;;
    esac
    _club="$(pc server_env club_name '')"
    echo > /dev/tty
    printf 'Deploy `%s`%s from %s? [Y/n]: ' "$PRODUCT_DISPLAY_NAME" \
        "$([ -n "$_club" ] && printf ' of %s' "$_club")" "$DEFAULTS_FILE" > /dev/tty
    read -r _go < /dev/tty || true
    case "${_go:-Y}" in [nN]*) echo "Aborted."; exit 1 ;; esac
fi

# ── Resolving the answers ───────────────────────────────────────────────────
# Two things are decided per machine: which environments this host serves, and
# the port for each. Everything else is a product value written straight
# through.
#
# ASK=0 resolves them silently, from the existing conf where it has a value and
# from the product defaults otherwise. That is what makes a content comparison
# possible: render what THIS run would write, without asking anybody anything,
# and see whether it differs from the conf on disk.
declare -A OLD_PORT
resolve_answers() {
    local ask_them="$1" e pv _v

    # On a re-run the current conf is the default; on a fresh install the
    # product says which environments a new host serves. Not defaulted here:
    # "dev" would be a product decision made in a product-agnostic place, which
    # is the one thing this file must not do.
    if declare -p ENVS >/dev/null 2>&1; then
        SELECTED_ENVS="${ENVS[*]}"
    else
        SELECTED_ENVS="$DEFAULT_ENVS"
    fi
    local _typed=0
    if [ "$ask_them" = 1 ] && [ "$ASSUME_YES" != 1 ] && { true >/dev/tty; } 2>/dev/null; then
        local _choices _default _answer
        _choices="$(env_labels "${KNOWN_ENVS[*]}")"; _choices="${_choices// / | }"
        _default="$(env_labels "$SELECTED_ENVS")"
        echo > /dev/tty
        echo "Which environments will this host run? Each is a deployment of its own," > /dev/tty
        echo "with its own version and port. Type them as shown, in capitals." > /dev/tty
        printf '%s [%s]: ' "$_choices" "$_default" > /dev/tty
        read -r _answer < /dev/tty || true
        SELECTED_ENVS="${_answer:-$_default}"
        _typed=1
    fi

    # A typed answer is matched against the long names only. A value that was
    # not typed — carried over from an existing conf, or the fresh-install
    # default under --yes — is already an internal name and is checked as one.
    CHOSEN=()
    local k _valid
    for e in $SELECTED_ENVS; do
        if [ "$_typed" = 1 ]; then
            k="$(env_from_label "$e")" || {
                _valid="$(env_labels "${KNOWN_ENVS[*]}")"
                echo "ERROR: '$e' is not an environment. Type one of: ${_valid// / | }" >&2
                echo "       Exactly as shown, in capitals." >&2
                exit 1; }
        else
            k=""
            for _v in "${KNOWN_ENVS[@]}"; do [ "$e" = "$_v" ] && k="$e"; done
            [ -n "$k" ] || { echo "ERROR: '$e' is not an environment (${KNOWN_ENVS[*]})" >&2; exit 1; }
        fi
        CHOSEN+=("$k")
    done
    [ ${#CHOSEN[@]} -gt 0 ] || { echo "ERROR: no environments selected" >&2; exit 1; }

    # The port is a product decision — the allocation is kept disjoint so
    # products cannot collide — but still asked, because this machine may
    # already have something on that port.
    for e in "${CHOSEN[@]}"; do
        pv="${e}_PORT"
        OLD_PORT[$e]="${!pv:-}"
        [ -n "${!pv:-}" ] || printf -v "$pv" '%s' "$(pc "env.$e" port)"
        [ "$ask_them" = 1 ] && ask "$pv" "Port for ${ENV_LABEL[$e]:-$e}"   # ask() honours ASSUME_YES
        for _n in "${PORTED_SERVICES[@]}"; do
            pv="$(svc_port_var "$e" "$_n")"
            [ -n "${!pv:-}" ] || printf -v "$pv" '%s' "$(pc "env.$e" "port.$_n")"
            [ "$ask_them" = 1 ] && ask "$pv" "Port for ${ENV_LABEL[$e]:-$e}, service $_n"
            valid_port "${!pv}" || { echo "ERROR: $pv must be a port number, got '${!pv}'" >&2; exit 1; }
        done
    done
    return 0
}



# ── Rendering the conf ──────────────────────────────────────────────────────
# A function so the same text can be rendered to a scratch file and COMPARED
# against the conf on disk. Version routing catches a new setting; only a
# content comparison catches a product value that changed.
render_conf() {
{
    echo "# Generated by setup-conf.sh. Do not hand-edit: this file is owned by"
    echo "# the installer and rewritten in full on every reconfigure. To change"
    echo "# something, re-run the installer with --upgrade; your current answers"
    echo "# become the defaults, so you only change what you mean to."
    echo "#"
    echo "# Product values come from the product defaults file, not from here."
    echo
    echo "# Config-schema version of the server this conf was written for."
    echo "# The installer compares it against the server's VERSION to decide"
    echo "# whether a re-run must ask about settings added since."
    echo "CONF_SCHEMA_VERSION=\"$TARGET_VERSION\""
    echo
    echo "# The version of the product config standard this conf was written for"
    echo "# (docs/user_manual.conf). The deploy refuses a conf without it."
    echo "CONF_FORMAT=\"$CONF_FORMAT\""
    echo
    echo "PROJECT=\"$PRODUCT_PROJECT\""
    echo "GIT_URL=\"$PRODUCT_GIT_URL\""

    [ -n "${PRODUCT_STACK_PREFIX:-}" ] && echo "STACK_PREFIX=\"$PRODUCT_STACK_PREFIX\""
    # Only when it is not the default, so a postgres product's conf is unchanged.
    [ -n "$GIT_TOKEN" ] && echo "GIT_TOKEN_PASS=\"$(pass_of "$GIT_TOKEN")\""
    if [ ${#SERVICE_NAMES[@]} -gt 0 ]; then
        echo
        echo "# Services beside the server: a published image, or the server's own"
        echo "# with the server's settings and secrets; each with its own settings."
        echo "SERVICES=(${SERVICE_NAMES[*]})"
        for _n in "${SERVICE_NAMES[@]}"; do
            _v="SERVICE_${_n//-/_}"
            [ -n "${PC[service.$_n.image]:-}" ] && echo "${_v}_IMAGE=\"${PC[service.$_n.image]}\""
            [ -n "${PC[service.$_n.command]:-}" ] && echo "${_v}_COMMAND=\"$(container_value "${PC[service.$_n.command]}")\""
            echo "${_v}_START=\"${PC[service.$_n.start]:-after}\""
            [ -n "${PC[service.$_n.health]:-}" ] && echo "${_v}_HEALTH=\"${PC[service.$_n.health]}\""
            echo "${_v}_REPLICAS=\"${PC[service.$_n.replicas]:-1}\""
            [ "${PC[service.$_n.gpu]:-false}" = true ] && echo "${_v}_GPU=\"true\""
            [ -n "${PC[service.$_n.port]:-}" ] && echo "${_v}_PORT=\"${PC[service.$_n.port]}\""
            if [ -n "${PC[service.$_n.mounts]+x}" ]; then
                _mv="SERVICE_MOUNTS_${_n//-/_}[@]"
                echo "${_v}_MOUNTS=("
                for _m in "${!_mv}"; do echo "    \"$_m\""; done
                echo ")"
            fi
            echo "${_v}_ENV=("
            for _k in ${PC_KEYS[service.$_n]}; do
                case "$_k" in image|command|start|health|replicas|gpu|mounts|port) continue ;; esac
                echo "    \"$(env_name "$_k")=$(container_value "${PC[service.$_n.$_k]}")\""
            done
            echo ")"
        done
    fi
    for k in ${PC_KEYS[nginx]:-}; do
        echo "NGINX_$(env_name "$k")=\"${PC[nginx.$k]}\""
    done
    echo
    echo "# Only the environments this host serves. An environment absent here"
    echo "# cannot be deployed from this machine, which is the point."
    echo "ENVS=(${CHOSEN[*]})"
    echo
    for e in "${CHOSEN[@]}"; do
        pv="${e}_PORT"; _sites="$(pc "env.$e" websites '')"
        echo "${e}_GIT_BRANCH=\"$(env_ref "$e")\""
        echo "${e}_PORT=\"${!pv}\""
        for _n in "${PORTED_SERVICES[@]}"; do
            _spv="$(svc_port_var "$e" "$_n")"; echo "$_spv=\"${!_spv}\""
        done
        [ -n "$_sites" ] && echo "${e}_ALLOWED_WEBSITES=\"$_sites\""
        [ "$(pc "env.$e" use_host_venv false)" = true ] && echo "${e}_USE_HOST_VENV=\"true\""
        # The API's own public name (#80): [env.<env>] domain, for nginx and
        # its certificate, and the deploy binds the port to 127.0.0.1 for it.
        # No domain: no nginx, and the port listens on every interface.
        _api_domain="$(pc "env.$e" domain '')"
        [ -n "$_api_domain" ] && echo "${e}_API_DOMAIN=\"$_api_domain\""
        # The database: its kind, and its URL or the pass entry holding it.
        echo "${e}_DATABASE_KIND=\"${DB_KIND[$e]}\""
        case "${DB_URL[$e]}" in
            '') ;;
            @*) echo "${e}_DATABASE_URL_PASS=\"$(pass_of "${DB_URL[$e]}")\"" ;;
            *)  echo "${e}_DATABASE_URL=\"$(container_value "${DB_URL[$e]}")\"" ;;
        esac
        [ "${DB_KIND[$e]}" = postgres ] && echo "${e}_POSTGRES_PASSWORD_PASS=\"$(pass_of "$(pc "env.$e" postgres_password)")\""
        _bp="$(pc "env.$e" bootstrap_password '')"
        [ -n "$_bp" ] && echo "${e}_BOOTSTRAP_PASSWORD_PASS=\"$(pass_of "$_bp")\""
        _x="$(extras_of "$e")"
        [ -n "$_x" ] && echo "${e}_UV_EXTRAS=\"$_x\""
        # The mounts: the reserved folders moved off the data folder, and the
        # others, <host path>:<container path>[:ro].
        for _l in uploads static db; do
            [ -n "${ENV_RESERVED[$e.$_l]:-}" ] && echo "${e}_MOUNT_${_l^^}=\"${ENV_RESERVED[$e.$_l]}\""
        done
        if [ -n "${ENV_MOUNTS[$e]}" ]; then
            echo "${e}_MOUNTS=("
            while IFS= read -r _m; do echo "    \"$_m\""; done <<< "${ENV_MOUNTS[$e]}"
            echo ")"
        fi
        echo
    done
    echo "# The app's settings. A value starting with '@' is read from pass and"
    echo "# mounted as a secret file; the rest are literals passed as environment"
    echo "# variables."
    echo "_COMMON_ENV=("
    for sect in email_service; do
        for k in ${PC_KEYS[$sect]:-}; do
            echo "    \"$(env_name "$k")=$(printf '%s' "${PC[$sect.$k]}")\""
        done
    done
    # [server_env] is passthrough and nothing else, so every key in it goes to
    # the server, even one named like a setting the installer reads elsewhere.
    for k in ${PC_KEYS[server_env]:-}; do
        case "${PC[server_env.$k]}" in *'<port.'*) continue ;; esac   # per environment, below
        echo "    \"$(env_name "$k")=$(container_value "${PC[server_env.$k]}")\""
    done
    echo ")"
    echo
    for e in "${CHOSEN[@]}"; do
        echo "${e}_EXTRA_ENV=(\"\${_COMMON_ENV[@]}\""
        # Everything declared for this environment: its own URLs, its own
        # encryption key, its own email delivery.
        for sect in "email_service.$e"; do
            for k in ${PC_KEYS[$sect]:-}; do
                echo "    \"$(env_name "$k")=${PC[$sect.$k]}\""
            done
        done
        for k in ${PC_KEYS[server_env]:-}; do
            case "${PC[server_env.$k]}" in *'<port.'*) ;; *) continue ;; esac
            echo "    \"$(env_name "$k")=$(env_value "$e" "${PC[server_env.$k]}")\""
        done
        for k in ${PC_KEYS[server_env.$e]:-}; do
            echo "    \"$(env_name "$k")=$(env_value "$e" "${PC[server_env.$e.$k]}")\""
        done
        echo ")"
    done
} > "$1"
}

# ── Route: install, nothing-to-do, or upgrade ───────────────────────────────
MODE=install
INSTALLED_VERSION=""
if [ -f "$CONF" ]; then
    # Source the existing conf so every prior answer becomes this run's default.
    # This is what closes the gap in both directions: a value the operator
    # already chose comes back as its own default, and a value the product file
    # gained since falls through to the product default and becomes a new
    # question.
    # shellcheck disable=SC1090
    source "$CONF"
    INSTALLED_VERSION="${CONF_SCHEMA_VERSION:-0.0.0}"
    MODE=upgrade
fi

# Which environments this host serves, resolved without asking, so the version
# below can be read from the refs those environments actually deploy.
resolve_answers 0

# The version being installed is the server's own, at the ref each environment
# tracks — there is no separate setting for it. Environments can sit at
# different refs, so the highest wins: it is the one whose settings the conf has
# to be able to satisfy.
echo "==> Reading the server's config-schema version"
TARGET_VERSION=""
for e in "${CHOSEN[@]}"; do
    _ref="$(env_ref "$e")"
    _v="$(fetch_server_version "$PRODUCT_GIT_URL" "$_ref" "$GIT_TOKEN")" || {
        echo "ERROR: could not read VERSION from $PRODUCT_GIT_URL at '$_ref' (${ENV_LABEL[$e]:-$e})" >&2
        echo "       The version decides whether this run must ask you about new" >&2
        echo "       settings, so a failed read is not something to guess past." >&2
        if [ -n "$GIT_TOKEN" ]; then
            echo "       Check network access, and that $(pass_of "$GIT_TOKEN")" >&2
            echo "       is present and still valid for this repository." >&2
        else
            echo "       Check network access. No [product] git_token is named, so the" >&2
            echo "       repository is read anonymously; a private one needs one." >&2
        fi
        exit 1
    }
    echo "    ${ENV_LABEL[$e]:-$e} @ $_ref -> $_v"
    if [ -z "$TARGET_VERSION" ] || [ "$(printf '%s\n%s\n' "$TARGET_VERSION" "$_v" | sort -V | tail -1)" = "$_v" ]; then
        TARGET_VERSION="$_v"
    fi
done
[ -n "${INSTALLED_VERSION:-}" ] && echo "    conf was written for $INSTALLED_VERSION"

ASK_QUESTIONS=1
if [ "$MODE" = upgrade ] && [ "$FORCE_UPGRADE" != 1 ]; then
    if [ "$(vminor "$INSTALLED_VERSION")" = "$(vminor "$TARGET_VERSION")" ]; then
        # The schema has not moved, so there is no new setting to ask about.
        # That is NOT the same as there being nothing to do: a product value
        # may have changed — a corrected sender address, a flipped feature
        # flag, a moved branch — and comparing versions is blind to it.
        #
        # So render what this run would write, using the answers already in the
        # conf and asking nothing, and compare it against the conf on disk.
        CANDIDATE="$(mktemp)"
        trap 'rm -f "$CANDIDATE"' EXIT
        render_conf "$CANDIDATE"

        if diff -q "$CONF" "$CANDIDATE" >/dev/null 2>&1; then
            cat <<EOF

    Nothing to configure. The conf already matches the product defaults, and
    the schema has not moved ($INSTALLED_VERSION -> $TARGET_VERSION is a patch).

    Refresh the code:   cd $DIR && just deploy <env>
    Reconfigure anyway: re-run with --upgrade

EOF
            exit 0
        fi

        # Product values drifted. These are never asked — they are written
        # straight through from the product defaults — so there is nothing to
        # prompt for. Rewrite, and say exactly what moved.
        echo
        echo "==> Product values changed since this conf was written:"
        # `diff` exits 1 when files differ and `grep` exits 1 on no match, both
        # of which are normal here; under `set -e` with `pipefail` either would
        # kill the script mid-report. This must not be one of those.
        diff -u "$CONF" "$CANDIDATE" \
            | grep -E '^[-+][^-+]' \
            | sed -e 's/^-/    was: /' -e 's/^+/    now: /' || true
        echo
        echo "    Rewriting the conf. A running container keeps the old values"
        echo "    until it is restarted: cd $DIR && just restart <env>"
        echo
        ASK_QUESTIONS=0
    else
        echo "    schema changed — reconfiguring"
    fi
fi

resolve_answers "$ASK_QUESTIONS"

# ── Everything required must be present before anything is written ──────────
# An unfilled product value is not a prompt. A sender address left at
# REPLACE_ME is a decision nobody has made yet, and the operator at the
# keyboard does not know it either — asking only invites an invented value. It
# belongs in the product defaults, filled when that installer is released.
UNSET_VALUES=()
for name in ${PC_KEYS[server_env]:-}; do
    [ "${PC[server_env.$name]}" = "REPLACE_ME" ] && UNSET_VALUES+=("[server_env] $name")
done
for e in "${CHOSEN[@]}"; do
    [ -n "$(env_ref "$e")" ] || UNSET_VALUES+=("[env.$e] branch")
done
if [ ${#UNSET_VALUES[@]} -gt 0 ]; then
    echo >&2
    echo "ERROR: product values are unset and must be filled in $DEFAULTS_FILE:" >&2
    printf '  - %s\n' "${UNSET_VALUES[@]}" >&2
    echo >&2
    echo "These are product decisions, not host settings. Fill them in the" >&2
    echo "installer and release it; do not answer them here." >&2
    exit 1
fi

# ── Summary and confirm ─────────────────────────────────────────────────────
cat <<EOF

    product      $PRODUCT_PROJECT
    conf         $CONF
    schema       ${INSTALLED_VERSION:-(new)} -> $TARGET_VERSION
    environments ${CHOSEN[*]}
EOF
for e in "${CHOSEN[@]}"; do
    pv="${e}_PORT"; _sites="$(pc "env.$e" websites '')"
    printf '      %-5s port=%s branch=%s%s\n' "$e" "${!pv}" "$(env_ref "$e")" \
        "$([ -n "$_sites" ] && printf ' sites=%s' "$_sites")"
    for _n in "${PORTED_SERVICES[@]}"; do
        _spv="$(svc_port_var "$e" "$_n")"
        printf '            %s port=%s\n' "$_n" "${!_spv}"
    done
done
echo
if [ "$ASSUME_YES" != 1 ] && tty_ok; then
    printf 'Write this configuration? [Y/n]: ' > /dev/tty
    read -r go < /dev/tty || true
    case "${go:-Y}" in [nN]*) echo "Aborted."; exit 1 ;; esac
fi

# ── Changing a port under a live vhost must be loud ─────────────────────────
# There is no re-install recipe: setup-nginx.sh refuses a second run because
# certbot rewrites the vhost in place, and a rerun would drop a live site back
# to plain HTTP. So a changed port leaves nginx proxying to the old one.
for e in "${CHOSEN[@]}"; do
    pv="${e}_PORT"; old="${OLD_PORT[$e]:-}"
    if [ -n "$old" ] && [ "$old" != "${!pv}" ]; then
        _sites="$(pc "env.$e" websites '')"
        if [ -n "$_sites" ] && [ "$_sites" != none ] && [ "$_sites" != '*' ]; then
            domain="${_sites%%,*}"
            echo
            echo "!! ${e}_PORT changed $old -> ${!pv}. The nginx vhost for $domain"
            echo "   still proxies to $old. Re-run the installer's --install-ngx step"
            echo "   for $e, with --force."
            echo
        fi
    fi
done

# ── Write the conf, wholesale ───────────────────────────────────────────────
echo "==> Writing $CONF"
render_conf "$CONF"
chmod 600 "$CONF"

# ── The deployment justfile ─────────────────────────────────────────────────
echo "==> Writing $DIR/justfile"
cat > "$DIR/justfile" <<JUST_EOF
export SCRIPTS := justfile_directory() / "server_hosting_scripts"
export CONF := justfile_directory() / "$PRODUCT_CONF_NAME"
export BACKUP_DIR := justfile_directory() / "backup"

import 'server_hosting_scripts/justfile'
JUST_EOF

mkdir -p "$DIR/backup"
[ -f "$DIR/backup/.keep" ] || touch "$DIR/backup/.keep"

cat <<EOF

==> $([ "$MODE" = upgrade ] && echo "Reconfigured" || echo "Configured") $DIR

    conf    $CONF   (schema $TARGET_VERSION)
    envs    ${CHOSEN[*]}
EOF

# Offer to deploy. Configuring writes files; deploying builds an image and
# starts containers, so it is asked per environment and never assumed. Under
# --yes nothing is deployed: a scripted run should not start a server as a side
# effect of being configured.
DEPLOYED=()
if [ "$ASSUME_YES" != 1 ] && tty_ok; then
    echo > /dev/tty
    for e in "${CHOSEN[@]}"; do
        printf 'Deploy %s now? [Y/n]: ' "${ENV_LABEL[$e]:-$e}" > /dev/tty
        read -r _go < /dev/tty || true
        case "${_go:-Y}" in
            [nN]*) ;;
            *) DEPLOYED+=("$e") ;;
        esac
    done
fi

for e in ${DEPLOYED[@]+"${DEPLOYED[@]}"}; do
    echo
    echo "==> Deploying ${ENV_LABEL[$e]:-$e}"
    ( cd "$DIR" && "$SCRIPT_DIR/deploy-conf.sh" "$CONF" "$e" )
done

# Whatever was not deployed is configured and nothing more. Say so: the gap
# between "the conf says X" and "the server does X" is exactly where a change
# gets believed before it has happened.
PENDING=()
for e in "${CHOSEN[@]}"; do
    _done=0
    for d in ${DEPLOYED[@]+"${DEPLOYED[@]}"}; do [ "$d" = "$e" ] && _done=1; done
    [ "$_done" = 1 ] || PENDING+=("$e")
done

if [ ${#PENDING[@]} -gt 0 ]; then
    echo
    _pending_labels="$(env_labels "${PENDING[*]}")"; _pending_labels="${_pending_labels// /, }"
    [ ${#PENDING[@]} -eq 1 ] && _verb=runs || _verb=run
    if [ "$MODE" = upgrade ]; then
        echo "!! NOT DEPLOYED — this configuration is not live."
        echo "   A server keeps the settings it started with, so $_pending_labels"
        echo "   $_verb the previous configuration until you apply it."
    else
        echo "!! NOT DEPLOYED — nothing is running yet for $_pending_labels."
    fi
    echo
    echo "   cd $DIR"
    for e in "${PENDING[@]}"; do
        if [ "$MODE" = upgrade ]; then
            # restart re-reads the conf and recreates the containers, so a
            # configuration-only change needs no rebuild.
            echo "   just restart $e     # apply this configuration to the running image"
            echo "   just deploy  $e     # rebuild from git, then apply"
        else
            echo "   just deploy $e"
        fi
    done
    echo
fi
