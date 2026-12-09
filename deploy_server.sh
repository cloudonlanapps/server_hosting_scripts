#!/usr/bin/env bash
#
# deploy_server.sh — set up a product's server on this machine, from its
# product config (docs/user_manual.conf).
#
#   curl -fsSL https://raw.githubusercontent.com/cloudonlanapps/server_hosting_scripts/<commit>/deploy_server.sh | bash -s -- compute.conf
#
# It reads [tooling] from the config, checks the tooling out at ref into the
# build folder <config folder>/builds/<name>/, and hands over to that
# version's setup-conf.sh. Self-contained: it runs before any tooling is on
# the host, from a pipe, so it reads nothing beside itself.

set -euo pipefail

CONFIG=""
DO_SYNC=1
SETUP_ARGS=()

usage() {
    cat <<USAGE
Usage: deploy_server.sh <name>.conf [options]

  curl -fsSL .../<commit>/deploy_server.sh | bash -s -- <name>.conf
  ./deploy_server.sh <name>.conf --upgrade

Options:
  --upgrade    reconfigure now, whatever the config-schema version says
  --yes        take every default, skip confirmations
  --no-sync    use the tooling already in the build folder; do not fetch
  -h, --help   this message

The build folder is <config folder>/builds/<name>/. The setup offers to
deploy each environment when it finishes; decline and it prints the command
to run later.

For nginx and TLS, once per environment with a domain:

  sudo builds/<name>/server_hosting_scripts/setup-nginx-conf.sh <name>.conf <env>
USAGE
}

die() { echo "ERROR: $*" >&2; echo >&2; usage >&2; exit 2; }

while [ $# -gt 0 ]; do
    case "$1" in
        --upgrade)   SETUP_ARGS+=(--upgrade) ;;
        --yes|-y)    SETUP_ARGS+=(--yes) ;;
        --no-sync)   DO_SYNC=0 ;;
        -h|--help)   usage; exit 0 ;;
        -*)          die "unknown option: $1" ;;
        *)  [ -z "$CONFIG" ] || die "more than one config file given: $CONFIG and $1"
            CONFIG="$1" ;;
    esac
    shift
done

[ -n "$CONFIG" ] || die "name a product config file, <name>.conf"
[ -f "$CONFIG" ] || die "no such config file: $CONFIG"
case "$CONFIG" in *.conf) ;; *) die "a product config is <name>.conf: $CONFIG" ;; esac
CONFIG="$(cd "$(dirname "$CONFIG")" && pwd)/$(basename "$CONFIG")"

# <name>.conf of any name; its build folder is beside it, under builds/.
DEPLOY_NAME="$(basename "$CONFIG" .conf)"
[ -n "$DEPLOY_NAME" ] || die "a product config is <name>.conf: $CONFIG"
DIR="$(dirname "$CONFIG")/builds/$DEPLOY_NAME"

# Only what is needed to fetch the tooling. setup-conf.sh reads and checks the
# rest.
ini_get() {  # ini_get <section> <key> <file>
    awk -v want_s="$1" -v want_k="$2" '
        /^[[:space:]]*[;#]/ { next }
        /^[[:space:]]*\[/ {
            s = $0; sub(/^[[:space:]]*\[/, "", s); sub(/\][[:space:]]*$/, "", s); next
        }
        s == want_s && index($0, "=") {
            k = substr($0, 1, index($0, "=") - 1)
            v = substr($0, index($0, "=") + 1)
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", k)
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", v)
            if (k == want_k) { print v; exit }
        }
    ' "$3"
}

TOOLING_URL="$(ini_get tooling url "$CONFIG")"
TOOLING_REF="$(ini_get tooling ref "$CONFIG")"
TOOLING_TOKEN_ENTRY="$(ini_get tooling git_token "$CONFIG")"
[ -n "$TOOLING_URL" ] || { echo "ERROR: $CONFIG does not set [tooling] url" >&2; exit 1; }
[ -n "$TOOLING_REF" ] || { echo "ERROR: $CONFIG does not set [tooling] ref" >&2; exit 1; }
case "$TOOLING_REF" in '<'*'>') echo "ERROR: $CONFIG: [tooling] ref is still the placeholder $TOOLING_REF" >&2; exit 1 ;; esac

# [tooling] git_token: a pass entry, for a private tooling repo. It reaches git
# through an askpass helper reading this process's environment, never a URL,
# a command line or a git config (as lib_git.sh does, which is not here yet).
TOOLING_TOKEN=""
if [ -n "$TOOLING_TOKEN_ENTRY" ]; then
    case "$TOOLING_TOKEN_ENTRY" in
        @?*) ;;
        *) echo "ERROR: $CONFIG: [tooling] git_token must be a pass entry, @<path>" >&2; exit 1 ;;
    esac
    if ! TOOLING_TOKEN="$(pass show "${TOOLING_TOKEN_ENTRY#@}")"; then
        echo "ERROR: could not read ${TOOLING_TOKEN_ENTRY#@} from pass ([tooling] git_token)" >&2
        exit 1
    fi
    TOOLING_TOKEN="${TOOLING_TOKEN%%$'\n'*}"
    [ -n "$TOOLING_TOKEN" ] || { echo "ERROR: ${TOOLING_TOKEN_ENTRY#@} is empty in pass" >&2; exit 1; }
fi
tooling_git() {
    if [ -z "$TOOLING_TOKEN" ]; then GIT_TERMINAL_PROMPT=0 git "$@"; return; fi
    local d rc=0
    d="$(mktemp -d)"
    printf '#!/bin/sh\ncase "$1" in Username*) echo git ;; *) printf "%%s\\n" "$SHS_GIT_TOKEN" ;; esac\n' > "$d/askpass"
    chmod 700 "$d/askpass"
    SHS_GIT_TOKEN="$TOOLING_TOKEN" GIT_ASKPASS="$d/askpass" GIT_TERMINAL_PROMPT=0 git "$@" || rc=$?
    rm -rf "$d"
    return $rc
}

mkdir -p "$DIR"
TOOLING="$DIR/server_hosting_scripts"

if [ "$DO_SYNC" = 1 ]; then
    if [ -d "$TOOLING/.git" ]; then
        echo "==> Updating tooling to $TOOLING_REF"
        git -C "$TOOLING" remote set-url origin "$TOOLING_URL"
        tooling_git -C "$TOOLING" fetch --quiet --tags origin
    else
        echo "==> Fetching tooling at $TOOLING_REF"
        tooling_git clone --quiet "$TOOLING_URL" "$TOOLING"
    fi
    # checkout, not clone --branch: --branch rejects a raw commit. A branch is
    # checked out as origin has it now.
    # No chmod: the scripts that run are executable in git, and the libraries
    # are sourced. Changing a mode makes the next checkout refuse.
    if git -C "$TOOLING" rev-parse --verify --quiet "refs/remotes/origin/$TOOLING_REF" >/dev/null; then
        git -C "$TOOLING" checkout --quiet --detach "origin/$TOOLING_REF"
    else
        git -C "$TOOLING" checkout --quiet --detach "$TOOLING_REF"
    fi
    echo "    at $(git -C "$TOOLING" rev-parse --short HEAD)"
else
    echo "==> --no-sync: leaving $TOOLING as it is"
    [ -d "$TOOLING" ] || { echo "ERROR: $TOOLING does not exist; run without --no-sync first." >&2; exit 1; }
fi

exec "$TOOLING/setup-conf.sh" --defaults "$CONFIG" --dir "$DIR" ${SETUP_ARGS[@]+"${SETUP_ARGS[@]}"}
