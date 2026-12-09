#!/bin/bash
# Reading a host conf (setup-conf.sh writes it) for one environment. Sourced
# by the *-conf.sh scripts, so each reads the conf the same way.

# load_host_conf <conf file> <env>
#   Sources the conf and sets, for <env>: GIT_BRANCH, PORT, ALLOWED_WEBSITES,
#   BIND, USE_HOST_VENV, DATABASE_KIND, UV_EXTRAS and STACK_NAME (<company_id>_<project>_<env>).
#   Refuses a conf of another format: it was written by an older setup-conf.sh
#   and is rewritten by running the setup again.
load_host_conf() {
    local conf="$1" env="$2" e ok=false v
    if [ ! -f "$conf" ]; then
        echo "ERROR: Conf file not found: $conf" >&2; return 1
    fi
    # shellcheck disable=SC1090
    source "$conf"
    if [ "${CONF_FORMAT:-}" != 0.1.0 ]; then
        echo "ERROR: $conf was written for an older product config format." >&2
        echo "       Move the product config to the standard (docs/user_manual.conf)" >&2
        echo "       and run the setup again (deploy_server.sh <name>.conf)." >&2
        return 1
    fi
    for v in PROJECT GIT_URL; do
        [ -n "${!v:-}" ] || { echo "ERROR: $conf must define $v" >&2; return 1; }
    done
    if [ -z "${ENVS+x}" ] || [ ${#ENVS[@]} -eq 0 ]; then
        echo "ERROR: $conf must define ENVS=(...) with at least one entry" >&2; return 1
    fi
    for e in "${ENVS[@]}"; do [ "$e" = "$env" ] && ok=true; done
    if [ "$ok" = false ]; then
        echo "ERROR: Unknown env '$env'. Allowed: ${ENVS[*]}" >&2; return 1
    fi
    v="${env}_GIT_BRANCH";       GIT_BRANCH="${!v:-}"
    v="${env}_PORT";             PORT="${!v:-}"
    v="${env}_ALLOWED_WEBSITES"; ALLOWED_WEBSITES="${!v:-}"
    v="${env}_BIND";             BIND="${!v:-}"
    v="${env}_USE_HOST_VENV";    USE_HOST_VENV="${!v:-false}"
    v="${env}_DATABASE_KIND";    DATABASE_KIND="${!v:-}"
    v="${env}_UV_EXTRAS";        UV_EXTRAS="${!v:-}"
    case "$DATABASE_KIND" in postgres|sqlite|external) ;; *)
        echo "ERROR: $conf: ${env}_DATABASE_KIND must be postgres, sqlite or external" >&2; return 1 ;;
    esac
    # <company_id>_<project>_<env>: the compose project, the containers'
    # names and the folders.
    [ -n "${STACK_PREFIX:-}" ] || { echo "ERROR: $conf has no STACK_PREFIX (company_id): it was written by an older setup. Re-run the setup." >&2; return 1; }
    STACK_NAME="${STACK_PREFIX}_${PROJECT}_${env}"
    HOST_ENV="$env"
    return 0
}

# _pass_read <entry> <var> — read an entry into <var>, failing loudly.
_pass_read() {
    local out
    if ! out="$(pass show "$1")" || [ -z "$out" ]; then
        echo "ERROR: could not read $1 from pass (missing, empty, or the GPG agent is locked)" >&2
        return 1
    fi
    printf -v "$2" '%s' "$out"
}

# read_host_secrets — after load_host_conf: reads the pass entries the conf
# names for HOST_ENV, and exports them for deploy.sh / restart.sh as
# DEPLOY_BOOTSTRAP_PASSWORD, DEPLOY_POSTGRES_PASSWORD and DEPLOY_DATABASE_URL.
# Sets GIT_TOKEN (empty for a public repo). Every entry is checked first, so
# one missing entry is reported with the others before anything is read.
read_host_secrets() {
    local v bp pp up missing=() k
    if ! command -v pass >/dev/null; then
        echo "ERROR: 'pass' (password manager) is not installed." >&2; return 1
    fi
    v="${HOST_ENV}_BOOTSTRAP_PASSWORD_PASS"; bp="${!v:-}"
    v="${HOST_ENV}_POSTGRES_PASSWORD_PASS";  pp="${!v:-}"
    v="${HOST_ENV}_DATABASE_URL_PASS";       up="${!v:-}"
    for k in "${GIT_TOKEN_PASS:-}" "$bp" "$pp" "$up"; do
        [ -n "$k" ] || continue
        pass show "$k" >/dev/null 2>&1 || missing+=("$k")
    done
    if [ ${#missing[@]} -gt 0 ]; then
        echo "ERROR: Missing secrets in pass store:" >&2
        printf '  - %s\n' "${missing[@]}" >&2
        echo "Add them with:" >&2
        printf '  pass insert %s\n' "${missing[@]}" >&2
        return 1
    fi
    GIT_TOKEN=""
    [ -z "${GIT_TOKEN_PASS:-}" ] || _pass_read "$GIT_TOKEN_PASS" GIT_TOKEN || return 1
    unset DEPLOY_BOOTSTRAP_PASSWORD DEPLOY_POSTGRES_PASSWORD DEPLOY_DATABASE_URL
    if [ -n "$bp" ]; then _pass_read "$bp" DEPLOY_BOOTSTRAP_PASSWORD || return 1; export DEPLOY_BOOTSTRAP_PASSWORD; fi
    if [ -n "$pp" ]; then _pass_read "$pp" DEPLOY_POSTGRES_PASSWORD || return 1; export DEPLOY_POSTGRES_PASSWORD; fi
    if [ -n "$up" ]; then
        _pass_read "$up" DEPLOY_DATABASE_URL || return 1
    else
        v="${HOST_ENV}_DATABASE_URL"; DEPLOY_DATABASE_URL="${!v:-}"
    fi
    [ -n "${DEPLOY_DATABASE_URL:-}" ] && export DEPLOY_DATABASE_URL
    return 0
}
