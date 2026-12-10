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
#   setup-conf.sh --defaults FILE --dir DIR [--upgrade]
#
#   --defaults FILE  the product defaults file (required)
#   --dir DIR        the deployment directory (required)
#   --upgrade        reconfigure now regardless of version
#   Without a terminal it takes every default, asks nothing and deploys
#   nothing (scripted installs).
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

while [ $# -gt 0 ]; do
    case "$1" in
        --defaults)   shift; DEFAULTS_FILE="${1:-}" ;;
        --defaults=*) DEFAULTS_FILE="${1#*=}" ;;
        --dir)        shift; DIR="${1:-}" ;;
        --dir=*)      DIR="${1#*=}" ;;
        --upgrade)    FORCE_UPGRADE=1 ;;
        --yes|-y)     echo "ERROR: --yes is removed. Without a terminal the setup takes every default and deploys nothing." >&2; exit 2 ;;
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
#                       dep.<name>.port for a dependency the deploy publishes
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

# shellcheck source=lib_ini.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib_ini.sh"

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

# A value left as the template's placeholder, <...>, is refused by its key.
# A value may hold <data>, and in [server_env] and [worker_env] <host> and
# <dep.<name>.port> (#88); the old <server_url> and <port.<name>> are gone,
# and would be passed as text.
for _s in "${PC_SECTIONS[@]}"; do
    for _k in ${PC_KEYS[$_s]:-}; do
        _v="${PC[$_s.$_k]}"
        [[ "$_v" =~ ^\<[^\<\>]*\>$ ]] && [ "$_v" != "<data>" ] && [ "$_v" != "<host>" ] \
            && ! [[ "$_v" =~ ^\<dep\.[a-z][a-z0-9_-]*\.port\>$ ]] \
            && die "[$_s] $_k is still the placeholder $_v: give it a value, or remove the key if it is optional"
        case "$_v" in *'<server_url>'*|*'<port.'*)
            die "[$_s] $_k: <server_url> and <port.<name>> are no longer placeholders." \
                "A worker is given SERVER_URL itself; a dependency's address is dep.<name>.url," \
                "and its published port <dep.<name>.port>." ;;
        esac
    done
done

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

for _s in "${PC_SECTIONS[@]}"; do
    case "$_s" in service.*)
        die "[$_s] is no longer read. A process from the server's image is a [worker.<name>]" \
            "(ids, command, gpu); a service the app depends on is dep.<name> (dep.<name>.env in" \
            "[product], dep.<name>.url or dep.<name>.compose in [env.<env>])." ;;
    esac
done
case " ${PC_SECTIONS[*]} " in *" nginx "*)
    die "[nginx] is no longer read from the product config. Put it in a file of its own," \
        "holding [nginx] only, and name that file in [product]: nginx = ./nginx.conf" ;;
esac
for _s in "${PC_SECTIONS[@]}"; do
    case "$_s" in email_service|email_service.*)
        die "[$_s] is no longer read. Its keys are the app's settings: move them to" \
            "[server_env${_s#email_service}]." ;;
    esac
done
case " ${PC_SECTIONS[*]} " in *" mounts "*)
    die "[mounts] is no longer read. Each mount is mount.<label> = <host path>:<container path>[:ro]" \
        "in [product], and the same label in [env.<env>] replaces it for that environment." ;;
esac

# A section this file does not know is an error, not something to skip: a typo
# in a section name ([server-env], [env.production]) would otherwise drop every
# setting under it without a word, and the server would start on its defaults.
known_section() {
    case "$1" in
        product|tooling|server_env) return 0 ;;
        worker.*) [ -n "${1#worker.}" ] && return 0 ;;
        worker_env.*) [ -n "${1#worker_env.}" ] && return 0 ;;
        env.*|server_env.*)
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
        echo "       Known: [product] [tooling] [server_env] [server_env.<env>] [env.<env>]" >&2
        echo "              [server_env] [server_env.<env>], where <env> is one of: ${KNOWN_ENVS[*]}" >&2
        echo "              [worker.<name>] [worker_env.<name>] [worker_env.<name>.<env>]" >&2
        exit 1; }
done

# [product] holds what the product is, and nothing for the app: a setting for
# the app goes in [server_env], which is passed to it.
# [tooling] is read by deploy_server.sh, before this tooling is fetched.
for _k in ${PC_KEYS[tooling]:-}; do
    case "$_k" in
        url|ref) ;;
        git_token) case "${PC[tooling.git_token]}" in @?*) ;; *)
            die "[tooling] git_token must be a pass entry, @<path>" ;; esac ;;
        *) die "[tooling] $_k is not a tooling setting (url, ref, git_token)" ;;
    esac
done
[ -n "${PC[tooling.url]:-}" ] || die "[tooling] url is required"
[ -n "${PC[tooling.ref]:-}" ] || die "[tooling] ref is required"

PRODUCT_KEYS=" company_id project git_url git_token db_type uv_extras nginx "
for _k in ${PC_KEYS[product]:-}; do
    case "$PRODUCT_KEYS" in *" $_k "*) continue ;; esac
    case "$_k" in mount.*|dep.*) continue ;; esac
    case "$_k" in
        name) die "[product] name is no longer read. Remove it: the" \
                  "product's name is the PRODUCT_NAME file in the server repo." ;;
    esac
    die "[product] $_k is not a product setting. A setting for the app goes in [server_env]."
done

# conf_safe <where> <value> — a value written into the conf between double
# quotes, which a quote, a $ or a backquote would break out of.
conf_safe() {
    case "$2" in *'"'*|*'$'*|*'`'*|*'\'*)
        echo "ERROR: $DEFAULTS_FILE: $1 may not contain \", \$, \` or \\: $2" >&2; exit 1 ;;
    esac
}

valid_port() { case "$1" in ''|*[!0-9]*) return 1 ;; esac; [ "$1" -ge 1 ] && [ "$1" -le 65535 ]; }

# <data> in a value is the app's data folder, /data inside every container.
container_value() {
    local v="$1"
    v="${v//<data>/\/data}"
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

# A name of one's choosing: <name>, <label> and worker ids.
name_ok() { [[ "$1" =~ ^[a-z][a-z0-9_-]*$ ]]; }
# Its shell-variable form, in the host conf.
var_of() { printf '%s' "${1//-/_}"; }

# [worker.<name>]: a process beside the server, from the server's image, one
# container per id. ids and command are required, gpu optional.
WORKER_KINDS=(); declare -A WORKER_OF_ID
_gpu_kind=""
for _s in "${PC_SECTIONS[@]}"; do
    case "$_s" in worker.*) ;; *) continue ;; esac
    _n="${_s#worker.}"
    name_ok "$_n" || die "[$_s]: a worker name is lowercase letters, digits, - and _, starting with a letter"
    for _k in ${PC_KEYS[$_s]:-}; do
        case "$_k" in ids|command|gpu) ;; *) die "[$_s] $_k is not a worker setting (ids, command, gpu)." \
            "A setting for its workers goes in [worker_env.$_n]." ;; esac
    done
    [ -n "${PC[$_s.ids]:-}" ] || die "[$_s] needs ids: the worker ids, one container each"
    [ -n "${PC[$_s.command]:-}" ] || die "[$_s] needs command: the server repo's console script it runs"
    conf_safe "[$_s] command" "${PC[$_s.command]}"
    _ids=()
    for _id in $(printf '%s' "${PC[$_s.ids]}" | tr ',' ' '); do
        name_ok "$_id" || die "[$_s] ids: '$_id' is not a worker id (lowercase letters, digits, - and _, starting with a letter)"
        case "$_id" in server|db) die "[$_s] ids: $_id is taken by the deploy's own services" ;; esac
        [ -z "${WORKER_OF_ID[$(var_of "$_id")]:-}" ] || die "[$_s] ids: $_id is used twice"
        WORKER_OF_ID[$(var_of "$_id")]="$_n"; _ids+=("$_id")
    done
    case "${PC[$_s.gpu]:-false}" in
        false) ;;
        true)
            [ ${#_ids[@]} = 1 ] || die "[$_s] gpu = true needs a single id: a host has one GPU"
            [ -z "$_gpu_kind" ] || die "[$_s] and [worker.$_gpu_kind] both want the GPU; gpu is allowed in one [worker.<name>]"
            _gpu_kind="$_n" ;;
        *) die "[$_s] gpu must be true or false, not '${PC[$_s.gpu]}'" ;;
    esac
    declare -a "WORKER_IDS_$(var_of "$_n")=(${_ids[*]})"
    WORKER_KINDS+=("$_n")
done
for _s in "${PC_SECTIONS[@]}"; do
    case "$_s" in worker_env.*) ;; *) continue ;; esac
    _n="${_s#worker_env.}"
    for e in "${KNOWN_ENVS[@]}"; do [ "${_n%.$e}" != "$_n" ] && _n="${_n%.$e}"; done
    case " ${WORKER_KINDS[*]} " in *" $_n "*) ;; *) die "[$_s], but there is no [worker.$_n]" ;; esac
done

# dep.<name>: a service the app depends on. [product] dep.<name>.env names the
# variable that holds its address for the app. Each environment sets
# dep.<name>.url (its address: nothing is started) or dep.<name>.compose (a
# compose file beside the config with one service, <name>, which the deploy
# runs), or neither (nothing at all). dep.<name>.compose in [product] is every
# environment's, unless the environment sets its own or a url. With a compose
# file, dep.<name>.port in [env.<env>] is the host port the deploy publishes
# it on (#88).
DEP_NAMES=()
for _k in ${PC_KEYS[product]:-}; do
    case "$_k" in dep.*) ;; *) continue ;; esac
    _n="${_k#dep.}"; _f="${_n##*.}"; _n="${_n%.*}"
    { [ "$_f" = env ] || [ "$_f" = compose ]; } && [ "$_n" != "${_k#dep.}" ] \
        || die "[product] $_k: a dependency is dep.<name>.env in [product], with an optional dep.<name>.compose"
    [ "$_f" = env ] || continue
    name_ok "$_n" || die "[product] $_k: a dependency's name is lowercase letters, digits, - and _, starting with a letter"
    case "$_n" in server|db) die "[product] $_k: $_n is taken by the deploy's own services" ;; esac
    [ -z "${WORKER_OF_ID[$(var_of "$_n")]:-}" ] || die "[product] $_k: $_n is also a worker id"
    [[ "${PC[product.$_k]}" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || die "[product] $_k must name an environment variable, got '${PC[product.$_k]}'"
    DEP_NAMES+=("$_n")
done
for _k in ${PC_KEYS[product]:-}; do
    case "$_k" in dep.*.compose) ;; *) continue ;; esac
    _n="${_k#dep.}"; _n="${_n%.compose}"
    case " ${DEP_NAMES[*]} " in *" $_n "*) ;; *) die "[product] $_k, but [product] has no dep.$_n.env" ;; esac
done
declare -A DEP_URL DEP_COMPOSE DEP_PORT
for e in "${KNOWN_ENVS[@]}"; do
    for _k in ${PC_KEYS[env.$e]:-}; do
        case "$_k" in dep.*) ;; *) continue ;; esac
        _n="${_k#dep.}"; _f="${_n##*.}"; _n="${_n%.*}"
        case " ${DEP_NAMES[*]} " in *" $_n "*) ;; *) die "[env.$e] $_k, but [product] has no dep.$_n.env" ;; esac
        _v="${PC[env.$e.$_k]}"; conf_safe "[env.$e] $_k" "$_v"
        case "$_f" in
            url) [ -n "$_v" ] || die "[env.$e] $_k is empty"; DEP_URL[$e.$_n]="$_v" ;;
            compose)
                host_path "[env.$e] $_k" "$_v"
                [ -f "$HOST_PATH" ] || die "[env.$e] $_k: no such file: $HOST_PATH"
                DEP_COMPOSE[$e.$_n]="$HOST_PATH" ;;
            port) valid_port "$_v" || die "[env.$e] $_k must be a port number, got '$_v'"
                DEP_PORT[$e.$_n]="$_v" ;;
            *) die "[env.$e] $_k: a dependency takes dep.$_n.url, dep.$_n.compose or dep.$_n.port" ;;
        esac
    done
    for _n in ${DEP_NAMES[@]+"${DEP_NAMES[@]}"}; do
        [ -n "${DEP_URL[$e.$_n]:-}" ] && [ -n "${DEP_COMPOSE[$e.$_n]:-}" ] \
            && die "[env.$e] sets both dep.$_n.url and dep.$_n.compose; at most one"
        if [ -z "${DEP_URL[$e.$_n]:-}" ] && [ -z "${DEP_COMPOSE[$e.$_n]:-}" ] && [ -n "${PC[product.dep.$_n.compose]+x}" ]; then
            host_path "[product] dep.$_n.compose" "${PC[product.dep.$_n.compose]}"
            [ -f "$HOST_PATH" ] || die "[product] dep.$_n.compose: no such file: $HOST_PATH"
            DEP_COMPOSE[$e.$_n]="$HOST_PATH"
        fi
        [ -n "${DEP_PORT[$e.$_n]:-}" ] && [ -z "${DEP_COMPOSE[$e.$_n]:-}" ] \
            && die "[env.$e] dep.$_n.port: only a dependency the deploy runs (dep.$_n.compose) is published on a port"
    done
done

# <host> and <dep.<name>.port> (#88): in [server_env] and [worker_env] only,
# and resolved by the deploy: <host> is this machine's LAN address,
# <dep.<name>.port> the environment's dep.<name>.port, which every
# environment the value reaches must set.
for _s in "${PC_SECTIONS[@]}"; do
    for _k in ${PC_KEYS[$_s]:-}; do
        _v="${PC[$_s.$_k]}"
        case "$_v" in *'<host>'*|*'<dep.'*) ;; *) continue ;; esac
        case "$_s" in server_env|server_env.*|worker_env.*) ;; *)
            die "[$_s] $_k: <host> and <dep.<name>.port> may be used in [server_env] and [worker_env] only" ;;
        esac
        # [server_env.<env>] and [worker_env.<name>.<env>] reach one environment.
        case "$_s" in server_env.*|worker_env.*.*) _envs=("${_s##*.}") ;; *) _envs=("${KNOWN_ENVS[@]}") ;; esac
        _rest="$_v"
        while [[ "$_rest" =~ \<dep\.([^\<\>]*)\> ]]; do
            _p="${BASH_REMATCH[1]}"; _rest="${_rest/"<dep.$_p>"/}"
            [[ "$_p" =~ ^([a-z][a-z0-9_-]*)\.port$ ]] \
                || die "[$_s] $_k: <dep.$_p> is not a placeholder; the one for a dependency is <dep.<name>.port>"
            _n="${BASH_REMATCH[1]}"
            case " ${DEP_NAMES[*]} " in *" $_n "*) ;; *) die "[$_s] $_k: <dep.$_n.port>, but [product] has no dep.$_n.env" ;; esac
            for e in "${_envs[@]}"; do
                [ -n "${DEP_PORT[$e.$_n]:-}" ] || die "[$_s] $_k uses <dep.$_n.port>, but [env.$e] has no dep.$_n.port"
            done
        done
    done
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
PRODUCT_STACK_PREFIX="$(pc product company_id cloudonlanapps)"
# They name containers, folders and compose projects.
[[ "$PRODUCT_PROJECT" =~ ^[a-z][a-z0-9_]*$ ]] \
    || die "[product] project must be lowercase letters, digits and _, starting with a letter: '$PRODUCT_PROJECT'"
[[ "$PRODUCT_STACK_PREFIX" =~ ^[a-z][a-z0-9_]*$ ]] \
    || die "[product] company_id must be lowercase letters, digits and _, starting with a letter: '$PRODUCT_STACK_PREFIX'"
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
# goes in [server_env.<env>].
ENV_KEYS=" branch ref port websites domain db_url uv_extras use_host_venv bootstrap_password postgres_password "
# Every environment must be fully described, so a host cannot select one that
# turns out to be half-configured.
for e in "${KNOWN_ENVS[@]}"; do
    for _k in ${PC_KEYS[env.$e]:-}; do
        case "$ENV_KEYS" in *" $_k "*) continue ;; esac
        case "$_k" in
            mount.*|dep.*) continue ;;
            port.*) die "[env.$e] $_k is no longer read. A dependency's compose file publishes its" \
                        "own port (dep.<name>.compose)." ;;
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
    # dev always allows any website (CORS *).
    [ "$e" = dev ] && [ -n "${PC[env.dev.websites]+x}" ] \
        && die "[env.dev] websites: dev always allows any website. Remove the key."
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


# A port used twice (#88): every environment's port and dep.<name>.port in
# this config, and those of the other .conf files in its folder, which are
# deployed to the same hosts.
declare -A PORT_USER=()
port_claim() {  # port_claim <port> <where>
    [ -n "${PORT_USER[$1]:-}" ] && die "port $1 is used twice: $2, and ${PORT_USER[$1]}"
    PORT_USER[$1]="$2"
}
for e in "${KNOWN_ENVS[@]}"; do
    port_claim "${PC[env.$e.port]}" "[env.$e] port"
    for _n in ${DEP_NAMES[@]+"${DEP_NAMES[@]}"}; do
        [ -n "${DEP_PORT[$e.$_n]:-}" ] && port_claim "${DEP_PORT[$e.$_n]}" "[env.$e] dep.$_n.port"
    done
done
for _o in "$(dirname "$DEFAULTS_FILE")"/*.conf; do
    [ -f "$_o" ] && [ "$(basename "$_o")" != "$(basename "$DEFAULTS_FILE")" ] || continue
    grep -q '^\[tooling\]' "$_o" || continue      # not a product config
    while read -r _p _where; do
        [ -n "${PORT_USER[$_p]:-}" ] && die "port $_p is used twice: ${PORT_USER[$_p]}, and $(basename "$_o") $_where"
    done < <(awk '
        /^[ \t]*\[/ { sec = $0; gsub(/[ \t\[\]]/, "", sec); next }
        sec ~ /^env\./ && /^[ \t]*(port|dep\.[a-z0-9_-]+\.port)[ \t]*=/ {
            k = $0; sub(/=.*/, "", k); gsub(/[ \t]/, "", k)
            v = $0; sub(/^[^=]*=[ \t]*/, "", v); sub(/[ \t#].*/, "", v)
            print v, "[" sec "] " k
        }' "$_o")
done

# [server_env] and [worker_env]: the app's settings, passed as they are. A
# key is the variable's name in lowercase. A key the deploy sets itself is
# refused, so a setting cannot quietly replace it.
RESERVED_ENV=" project_name environment data_dir upload_dir static_dir cors_allowed_origins database_url bootstrap_password postgres_password postgres_db postgres_user worker_id server_url "
for _n in ${DEP_NAMES[@]+"${DEP_NAMES[@]}"}; do
    _v="${PC[product.dep.$_n.env]}"; RESERVED_ENV="$RESERVED_ENV${_v,,} "
done
for _s in "${PC_SECTIONS[@]}"; do
    case "$_s" in server_env|server_env.*|worker_env.*) ;; *) continue ;; esac
    for _k in ${PC_KEYS[$_s]:-}; do
        [[ "$_k" =~ ^[a-z_][a-z0-9_]*$ ]] \
            || die "[$_s] $_k: a key is an environment variable's name, in lowercase letters, digits and _"
        case "$RESERVED_ENV" in *" $_k "*)
            die "[$_s] $_k is set by the deploy itself (docs/user_manual.conf, \"What the app is" \
                "given\"), so it cannot be a setting." ;;
        esac
        conf_safe "[$_s] $_k" "${PC[$_s.$_k]}"
    done
done

# [product] nginx: the nginx scripts' file, checked here so a mistake shows
# at setup and not under sudo. The deploy does not read it.
if [ -n "${PC[product.nginx]+x}" ]; then
    _nf="$(nginx_file_of "$DEFAULTS_FILE")" || exit 1
    [ -n "$_nf" ] || die "[product] nginx is empty"
    nginx_settings "$_nf" >/dev/null || exit 1
fi

CONF="$DIR/$PRODUCT_CONF_NAME"

# ── Prompting ───────────────────────────────────────────────────────────────
tty_ok() { { true >/dev/tty; } 2>/dev/null; }

ask() {  # ask VAR "Prompt" — the current value of VAR is the default
    local var="$1" prompt="$2" def="${!1:-}"
    if tty_ok; then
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
# any environment names is used. Without a terminal nothing is asked and
# nothing is fetched.
if tty_ok; then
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
    echo > /dev/tty
    printf 'Deploy `%s` from %s? [Y/n]: ' "$PRODUCT_DISPLAY_NAME" "$DEFAULTS_FILE" > /dev/tty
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
    if [ "$ask_them" = 1 ] && tty_ok; then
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
    # default without a terminal — is already an internal name and is checked as one.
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
        if [ "$ask_them" = 1 ]; then
            ask "$pv" "Port for ${ENV_LABEL[$e]:-$e}"   # ask() takes the default without a terminal
            # The answer is written into the conf as it is, and a value that
            # is not a port (a stray "\" from a paste wrote dev_PORT="\",
            # which broke the conf, #93) is asked again.
            while ! valid_port "${!pv}"; do
                tty_ok && echo "  '${!pv}' is not a port number (1-65535)." > /dev/tty
                printf -v "$pv" '%s' "$(pc "env.$e" port)"
                ask "$pv" "Port for ${ENV_LABEL[$e]:-$e}"
            done
        fi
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

    echo "STACK_PREFIX=\"$PRODUCT_STACK_PREFIX\""
    # Only when it is not the default, so a postgres product's conf is unchanged.
    [ -n "$GIT_TOKEN" ] && echo "GIT_TOKEN_PASS=\"$(pass_of "$GIT_TOKEN")\""
    if [ ${#WORKER_KINDS[@]} -gt 0 ]; then
        echo
        echo "# Workers, from the server's image: one container per id."
        echo "WORKERS=(${WORKER_KINDS[*]})"
        for _n in "${WORKER_KINDS[@]}"; do
            _v="WORKER_$(var_of "$_n")"; _iv="WORKER_IDS_$(var_of "$_n")[@]"
            echo "${_v}_IDS=(${!_iv})"
            echo "${_v}_COMMAND=\"$(container_value "${PC[worker.$_n.command]}")\""
            [ "${PC[worker.$_n.gpu]:-false}" = true ] && echo "${_v}_GPU=\"true\""
        done
    fi
    if [ ${#DEP_NAMES[@]} -gt 0 ]; then
        echo
        echo "# Dependencies, and the variable that gives the app each one's address."
        echo "DEPS=(${DEP_NAMES[*]})"
        for _n in "${DEP_NAMES[@]}"; do
            echo "DEP_$(var_of "$_n")_ENV=\"$(env_name "${PC[product.dep.$_n.env]}")\""
        done
    fi
    echo
    echo "# Only the environments this host serves. An environment absent here"
    echo "# cannot be deployed from this machine, which is the point."
    echo "ENVS=(${CHOSEN[*]})"
    echo
    for e in "${CHOSEN[@]}"; do
        pv="${e}_PORT"; _sites="$(pc "env.$e" websites '')"
        echo "${e}_GIT_BRANCH=\"$(env_ref "$e")\""
        echo "${e}_PORT=\"${!pv}\""
        [ -n "$_sites" ] && echo "${e}_ALLOWED_WEBSITES=\"$_sites\""
        [ "$(pc "env.$e" use_host_venv false)" = true ] && echo "${e}_USE_HOST_VENV=\"true\""
        # Where the port listens (#80): with a domain, nginx serves it and
        # the port is on 127.0.0.1 only. Without, on every interface. The
        # domain itself is read by the nginx scripts, from the product config.
        if [ -n "$(pc "env.$e" domain '')" ]; then echo "${e}_BIND=\"local\""; else echo "${e}_BIND=\"all\""; fi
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
        for _n in ${DEP_NAMES[@]+"${DEP_NAMES[@]}"}; do
            [ -n "${DEP_URL[$e.$_n]:-}" ] && echo "${e}_DEP_$(var_of "$_n")_URL=\"${DEP_URL[$e.$_n]}\""
            [ -n "${DEP_COMPOSE[$e.$_n]:-}" ] && echo "${e}_DEP_$(var_of "$_n")_COMPOSE=\"${DEP_COMPOSE[$e.$_n]}\""
            [ -n "${DEP_PORT[$e.$_n]:-}" ] && echo "${e}_DEP_$(var_of "$_n")_PORT=\"${DEP_PORT[$e.$_n]}\""
        done
        echo
    done
    echo "# The app's settings. A value starting with '@' is read from pass and"
    echo "# mounted as a secret file; the rest are literals passed as environment"
    echo "# variables."
    echo "_COMMON_ENV=("
    # [server_env], for every environment. An empty value is not passed.
    for k in ${PC_KEYS[server_env]:-}; do
        echo "    \"$(env_name "$k")=$(container_value "${PC[server_env.$k]}")\""
    done
    echo ")"
    echo
    for e in "${CHOSEN[@]}"; do
        echo "${e}_EXTRA_ENV=(\"\${_COMMON_ENV[@]}\""
        # This environment's own: a key here replaces [server_env]'s, and an
        # empty value takes it away.
        for k in ${PC_KEYS[server_env.$e]:-}; do
            echo "    \"$(env_name "$k")=$(container_value "${PC[server_env.$e.$k]}")\""
        done
        echo ")"
        # Each kind of worker's own settings, over the server's: [worker_env.<name>],
        # then [worker_env.<name>.<env>]. KEY= (empty) takes the key away.
        for _n in ${WORKER_KINDS[@]+"${WORKER_KINDS[@]}"}; do
            _keys=" "
            for sect in "worker_env.$_n" "worker_env.$_n.$e"; do
                for k in ${PC_KEYS[$sect]:-}; do
                    case "$_keys" in *" $k "*) ;; *) _keys="$_keys$k " ;; esac
                done
            done
            [ "$_keys" = " " ] && continue
            echo "${e}_WORKER_ENV_$(var_of "$_n")=("
            for k in $_keys; do
                if [ -n "${PC[worker_env.$_n.$e.$k]+x}" ]; then _wv="${PC[worker_env.$_n.$e.$k]}"; else _wv="${PC[worker_env.$_n.$k]}"; fi
                echo "    \"$(env_name "$k")=$(container_value "$_wv")\""
            done
            echo ")"
        done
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
done
echo
if tty_ok; then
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
        domain="$(pc "env.$e" domain '')"
        if [ -n "$domain" ]; then
            echo
            echo "!! ${e}_PORT changed $old -> ${!pv}. The nginx vhost for $domain"
            echo "   still proxies to $old. Run setup-nginx-conf.sh for $e again with"
            echo "   --force --port ${!pv}."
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
# starts containers, so it is asked per environment and never assumed. Without
# a terminal nothing is deployed: a scripted run should not start a server as a side
# effect of being configured.
DEPLOYED=()
if tty_ok; then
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
