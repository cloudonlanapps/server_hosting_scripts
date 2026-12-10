#!/bin/bash
# The app's settings ([server_env], [worker_env], dep.<name>.url), from the
# host conf to the containers. Generic: this tooling never looks at what a
# setting is for.
#
# Two halves. build_env_spec runs where pass is read (deploy-conf.sh,
# restart-conf.sh): it works out each service's settings and reads the
# secrets into this process's environment. write_env_override runs in
# deploy.sh / restart.sh and writes them as a compose file. Between them is
# DEPLOY_ENV_SPEC, one setting per line:
#
#   <target> TAB <KEY> TAB p TAB <value>          a literal, an environment variable
#   <target> TAB <KEY> TAB s TAB SHS_SEC_<n>      a secret, /run/secrets/<key>
#
# <target> is "server" or a worker kind; every id of a kind gets its kind's.
# A secret's value is in SHS_SEC_<n> in the environment only: compose reads it
# from there into a tmpfs file, and it is never written to disk.

# _env_apply <map name> <KEY=value>... — later entries win; an empty value
# takes the key away (an empty value is not passed).
_env_apply() {
    local -n _m="$1"; shift
    local kv k v
    for kv in "$@"; do
        k="${kv%%=*}"; v="${kv#*=}"
        if [ -z "$v" ]; then unset '_m[$k]'; else _m[$k]="$v"; fi
    done
}

# lan_address — this machine's LAN address, the source address of its route
# to the internet. SHS_LAN_ADDRESS replaces it, on a host with more than one
# network and in the render check.
lan_address() {
    if [ -n "${SHS_LAN_ADDRESS:-}" ]; then printf '%s' "$SHS_LAN_ADDRESS"; return 0; fi
    local a
    a="$(ip -4 route get 1.1.1.1 | awk '{ for (i = 1; i < NF; i++) if ($i == "src") { print $(i + 1); exit } }')"
    [ -n "$a" ] || { echo "ERROR: cannot find this machine's LAN address for <host> (set SHS_LAN_ADDRESS)" >&2; return 1; }
    printf '%s' "$a"
}

# _env_resolve <map name> — <host> and <dep.<name>.port> (#88) in its values.
_env_resolve() {
    local -n _r="$1"
    local k v n p
    for k in "${!_r[@]}"; do
        v="${_r[$k]}"
        case "$v" in *'<host>'*|*'<dep.'*) ;; *) continue ;; esac
        if [[ "$v" == *'<host>'* ]]; then
            [ -n "${_LAN_ADDRESS:-}" ] || _LAN_ADDRESS="$(lan_address)" || return 1
            v="${v//<host>/$_LAN_ADDRESS}"
        fi
        while [[ "$v" =~ \<dep\.([a-z][a-z0-9_-]*)\.port\> ]]; do
            n="${BASH_REMATCH[1]}"; p="DEP_${n//-/_}_PORT"
            [ -n "${!p:-}" ] || { echo "ERROR: $k uses <dep.$n.port>, but this environment has no dep.$n.port" >&2; return 1; }
            v="${v//"<dep.$n.port>"/${!p}}"
        done
        _r[$k]="$v"
    done
}

# build_env_spec <env> — after load_host_conf. Sets and exports
# DEPLOY_ENV_SPEC and the SHS_SEC_<n> secrets. Fails, naming them, when pass
# entries are missing.
build_env_spec() {
    local env="$1" v n k t
    declare -A server=() ; local order=()
    v="${env}_EXTRA_ENV[@]"
    [ -n "$(eval "echo \${${env}_EXTRA_ENV+x}")" ] && _env_apply server "${!v}"
    # A dependency's address, in the variable dep.<name>.env names.
    for n in ${DEPS[@]+"${DEPS[@]}"}; do
        v="${env}_DEP_${n//-/_}_URL"; [ -n "${!v:-}" ] || continue
        k="DEP_${n//-/_}_ENV"; server[${!k}]="${!v}"
    done
    # Each kind of worker: the server's, then its own over them.
    local targets=(server)
    for n in ${WORKERS[@]+"${WORKERS[@]}"}; do
        declare -A "w_${n//-/_}=()"
        local -n _w="w_${n//-/_}"
        for k in "${!server[@]}"; do _w[$k]="${server[$k]}"; done
        if [ -n "$(eval "echo \${${env}_WORKER_ENV_${n//-/_}+x}")" ]; then
            v="${env}_WORKER_ENV_${n//-/_}[@]"; _env_apply "w_${n//-/_}" "${!v}"
        fi
        unset -n _w
        targets+=("$n")
    done

    # The placeholders the deploy fills in.
    _LAN_ADDRESS=""
    for t in "${targets[@]}"; do
        if [ "$t" = server ]; then _env_resolve server || return 1; else _env_resolve "w_${t//-/_}" || return 1; fi
    done

    # The pass entries, checked all at once, then read once each.
    declare -A sec_of=(); local missing=() entry i=0 out
    for t in "${targets[@]}"; do
        if [ "$t" = server ]; then local -n _t=server; else local -n _t="w_${t//-/_}"; fi
        for k in "${!_t[@]}"; do
            [[ "${_t[$k]}" == @* ]] || continue
            entry="${_t[$k]#@}"
            [ -n "${sec_of[$entry]+x}" ] && continue
            if pass show "$entry" >/dev/null 2>&1; then sec_of[$entry]=""; else missing+=("$entry"); sec_of[$entry]=missing; fi
        done
        unset -n _t
    done
    if [ ${#missing[@]} -gt 0 ]; then
        echo "ERROR: Missing secrets in pass store:" >&2
        printf '  - %s\n' "${missing[@]}" >&2
        return 1
    fi
    for entry in $(printf '%s\n' "${!sec_of[@]}" | LC_ALL=C sort); do
        i=$((i + 1))
        if ! out="$(pass show "$entry")"; then
            echo "ERROR: could not read $entry from pass" >&2; return 1
        fi
        export "SHS_SEC_$i=$out"
        sec_of[$entry]="SHS_SEC_$i"
    done

    DEPLOY_ENV_SPEC=""
    local line
    for t in "${targets[@]}"; do
        if [ "$t" = server ]; then local -n _t=server; else local -n _t="w_${t//-/_}"; fi
        for k in $(printf '%s\n' "${!_t[@]}" | LC_ALL=C sort); do
            if [[ "${_t[$k]}" == @* ]]; then
                line="$t"$'\t'"$k"$'\t'"s"$'\t'"${sec_of[${_t[$k]#@}]}"
            else
                line="$t"$'\t'"$k"$'\t'"p"$'\t'"${_t[$k]}"
            fi
            DEPLOY_ENV_SPEC="${DEPLOY_ENV_SPEC}${line}"$'\n'
        done
        unset -n _t
    done
    export DEPLOY_ENV_SPEC
}

# write_env_override <path> — from DEPLOY_ENV_SPEC, for the server and each
# worker id (WORKERS, WORKER_<kind>_IDS from load_shape). Removes the file
# when there is nothing to pass.
write_env_override() {
    local path="$1" t k ty v svc n
    if [ -z "${DEPLOY_ENV_SPEC:-}" ]; then rm -f "$path"; return 0; fi
    # services of a target
    _svcs_of() {
        if [ "$1" = server ]; then echo server; return; fi
        local iv="WORKER_${1//-/_}_IDS[@]"; printf '%s\n' "${!iv}"
    }
    local targets=(server) ; for n in ${WORKERS[@]+"${WORKERS[@]}"}; do targets+=("$n"); done
    declare -A used_sec=()
    {
        echo "# Generated: the app's settings. Secrets are compose secrets, read from"
        echo "# the deploying process's environment; no secret value is in this file."
        echo "services:"
        for t in "${targets[@]}"; do
            for svc in $(_svcs_of "$t"); do
                local envs=() secs=()
                while IFS=$'\t' read -r tt k ty v; do
                    [ "$tt" = "$t" ] || continue
                    if [ "$ty" = p ]; then
                        v="${v//\\/\\\\}"; v="${v//\"/\\\"}"
                        envs+=("$k: \"$v\"")
                    else
                        secs+=("$v $(printf '%s' "$k" | tr '[:upper:]' '[:lower:]')"); used_sec[$v]=1
                    fi
                done <<< "$DEPLOY_ENV_SPEC"
                [ ${#envs[@]} -gt 0 ] || [ ${#secs[@]} -gt 0 ] || continue
                echo "  $svc:"
                if [ ${#envs[@]} -gt 0 ]; then
                    echo "    environment:"
                    for v in "${envs[@]}"; do echo "      $v"; done
                fi
                if [ ${#secs[@]} -gt 0 ]; then
                    echo "    secrets:"
                    for v in "${secs[@]}"; do
                        echo "      - source: $(printf '%s' "${v% *}" | tr '[:upper:]' '[:lower:]')"
                        echo "        target: ${v#* }"
                    done
                fi
            done
        done
        if [ ${#used_sec[@]} -gt 0 ]; then
            echo "secrets:"
            for v in $(printf '%s\n' "${!used_sec[@]}" | LC_ALL=C sort); do
                echo "  $(printf '%s' "$v" | tr '[:upper:]' '[:lower:]'):"
                echo "    environment: $v"
            done
        fi
    } > "$path"
    chmod 600 "$path"
}
