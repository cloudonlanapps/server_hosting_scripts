#!/bin/bash
# The product config's INI format, read by setup-conf.sh and by the nginx
# scripts (setup-nginx-conf.sh, setup-nginx.sh, audit-security.sh).

# parse_product_conf <file> — into PC ("section.key" -> value), PC_KEYS
# ("section" -> its keys, space-separated, in file order) and PC_SECTIONS
# (every section in file order, keys or not). The caller declares them:
#   declare -A PC PC_KEYS; PC_SECTIONS=()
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

# The keys the nginx file may hold, in its [nginx] section. Each becomes
# NGINX_<KEY> for setup-nginx.sh and audit-security.sh, over security.conf.
NGINX_KEYS=" auth_path api_path rate_api api_burst public_write_path rate_public_write public_write_burst "

# nginx_file_of <product config> — the file [product] nginx names, as an
# absolute path, or nothing when it names none. Relative to the config's
# folder when it starts with ./, and ~ is the home folder.
nginx_file_of() {
    local conf="$1" v
    v="$(
        declare -A PC PC_KEYS; PC_SECTIONS=()
        parse_product_conf "$conf"
        printf '%s' "${PC[product.nginx]:-}"
    )" || return 1
    case "$v" in
        '') return 0 ;;
        "~"|"~/"*) printf '%s' "$HOME${v#\~}" ;;
        /*) printf '%s' "$v" ;;
        ./*) printf '%s/%s' "$(cd "$(dirname "$conf")" && pwd)" "${v#./}" ;;
        *) echo "ERROR: $conf: [product] nginx: the path must start with /, ~ or ./: $v" >&2; return 1 ;;
    esac
}

# nginx_settings <nginx file> — checks the file holds [nginx] only, with known
# keys, and prints NGINX_<KEY>=<value> lines, shell-quoted, to eval.
nginx_settings() {
    local file="$1"
    [ -f "$file" ] || { echo "ERROR: no such nginx file: $file" >&2; return 1; }
    (
        declare -A PC PC_KEYS; PC_SECTIONS=()
        parse_product_conf "$file"
        for s in "${PC_SECTIONS[@]}"; do
            [ "$s" = nginx ] || { echo "ERROR: $file: [$s]: an nginx file holds [nginx] only" >&2; exit 1; }
        done
        for k in ${PC_KEYS[nginx]:-}; do
            case "$NGINX_KEYS" in
                *" $k "*) ;;
                *) echo "ERROR: $file: [nginx] $k is not a known nginx setting (${NGINX_KEYS# })" >&2; exit 1 ;;
            esac
            printf 'NGINX_%s=%q\n' "$(printf '%s' "$k" | tr '[:lower:]' '[:upper:]')" "${PC[nginx.$k]}"
        done
    )
}

# load_nginx_conf <product config> — sets NGINX_<KEY> from the file its
# [product] nginx names. Nothing when it names none.
load_nginx_conf() {
    local f out
    f="$(nginx_file_of "$1")" || return 1
    [ -n "$f" ] || return 0
    out="$(nginx_settings "$f")" || return 1
    eval "$out"
    NGINX_FILE="$f"
}
