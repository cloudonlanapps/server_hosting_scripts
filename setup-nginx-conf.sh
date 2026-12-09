#!/bin/bash
set -e

# Usage: sudo ./setup-nginx-conf.sh <product config> <env> [setup-nginx.sh options]
#
# Wrapper around setup-nginx.sh. Reads the environment's domain and port from
# the product config ([env.<env>] domain and port), and the nginx settings
# from the file its [product] nginx names, then configures nginx and requests
# a certificate for that domain.
#
# The port is the product config's. When the setup gave this host another
# one, pass --port <port> after the env.
#
# Needs root. Does NOT need 'pass': no secrets are read.
#
# Run once per public environment. There is no re-install: certbot rewrites the
# vhost in place, so a second run would drop a live site to plain HTTP. To redo
# it, remove the file under /etc/nginx/sites-available/ first, or pass --force.

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib_ini.sh
source "$SCRIPT_DIR/lib_ini.sh"

if [ $# -lt 2 ]; then
    echo "Usage: sudo $0 <product config> <env> [setup-nginx.sh options]"
    exit 1
fi

CONF_FILE="$1"
ENV="$2"
shift 2

if [ ! -f "$CONF_FILE" ]; then
    echo "ERROR: product config not found: $CONF_FILE"
    exit 1
fi

declare -A PC PC_KEYS; PC_SECTIONS=()
parse_product_conf "$CONF_FILE"
case " ${PC_SECTIONS[*]} " in
    *" env.$ENV "*) ;;
    *) echo "ERROR: $CONF_FILE has no [env.$ENV]"; exit 1 ;;
esac
PORT="${PC[env.$ENV.port]:-}"
DOMAIN="${PC[env.$ENV.domain]:-}"
case "$PORT" in
    ''|*[!0-9]*) echo "ERROR: $CONF_FILE: [env.$ENV] port is not a port: '$PORT'"; exit 1 ;;
esac
# Not websites: those are the sites allowed to CALL the API (CORS), not where
# it is served.
if [ -z "$DOMAIN" ]; then
    echo "ERROR: $CONF_FILE: [env.$ENV] has no domain, so '$ENV' gets no nginx."
    echo "       Set domain = <host> in [env.$ENV], and re-run the setup."
    exit 1
fi
# A later --port wins: the port this host's setup chose, when it differs.
for ((i = 1; i <= $#; i++)); do
    case "${!i}" in
        --port) j=$((i + 1)); PORT="${!j:-}" ;;
        --port=*) PORT="${!i#--port=}" ;;
    esac
done
# The nginx file, checked before sudo.
NGINX_FILE="$(nginx_file_of "$CONF_FILE")" || exit 1
if [ -n "$NGINX_FILE" ]; then nginx_settings "$NGINX_FILE" >/dev/null || exit 1; fi

# Root last, not first: a wrong conf, a wrong env or an env with no domain are
# all worth learning before being told to re-run under sudo.
if [ "$EUID" -ne 0 ]; then
    echo "ERROR: run as root: sudo $0 $CONF_FILE $ENV"
    exit 1
fi

# Confirm the domain. This requests a public certificate for it and writes a
# vhost, and the domain is the part worth being sure about.
cat <<EOF

    nginx + TLS for
        $DOMAIN   ->  127.0.0.1:$PORT
    environment
        $ENV  (from $CONF_FILE)
    nginx settings
        ${NGINX_FILE:-security.conf defaults}

EOF
if { true >/dev/tty; } 2>/dev/null; then
    printf 'Request a certificate and write the vhost? [Y/n]: ' > /dev/tty
    read -r GO < /dev/tty || true
    case "${GO:-Y}" in [nN]*) echo "Aborted."; exit 1 ;; esac
fi

exec "$SCRIPT_DIR/setup-nginx.sh" --domain "$DOMAIN" --port "$PORT" --conf "$CONF_FILE" "$@"
