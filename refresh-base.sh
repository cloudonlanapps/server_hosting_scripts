#!/bin/bash
set -euo pipefail

# Build this host's base0 image from Dockerfile.base: Ubuntu, the system
# Python, git, curl, ca-certificates and uv, which every deploy's image starts
# FROM. Nothing in it is secret or product-specific, so every product on this
# host at the same tooling version shares one. A server's own system tools
# come from its repo's sys_tools.lock, installed by Dockerfile on top.
#
# The tag is server_hosting_base:<first 12 hex of sha256(Dockerfile.base)>, so a
# tooling version that changes Dockerfile.base gets a base0 of its own and one
# that does not reuses the one already here.
#
# Usage:
#   ./refresh-base.sh                 Rebuild from scratch: pull the newest
#                                     ubuntu image, take every Ubuntu update.
#                                     Run for security updates.
#   ./refresh-base.sh --check         Exit 0 and print when it was built if this
#                                     host has base0, 1 if it has not,
#                                     2 if docker failed (deploy.sh).
#   ./refresh-base.sh --print-tag     Print the tag and exit.
#
# Options:
#   --mirror URL            Ubuntu mirror for this build, e.g.
#                           http://in.archive.ubuntu.com/ubuntu/ (or UBUNTU_MIRROR)
#   --security-mirror URL   Ubuntu security mirror (or UBUNTU_SECURITY_MIRROR)

cd "$(dirname "$0")"

MODE=refresh
MIRROR="${UBUNTU_MIRROR:-}"
SECURITY_MIRROR="${UBUNTU_SECURITY_MIRROR:-}"

while [ $# -gt 0 ]; do
    case "$1" in
        --check) MODE=check ;;
        --print-tag) MODE=print-tag ;;
        --mirror) shift; MIRROR="${1:?--mirror needs a URL}" ;;
        --security-mirror) shift; SECURITY_MIRROR="${1:?--security-mirror needs a URL}" ;;
        --template|--apt|--imagemagick)
            echo "ERROR: $1 is no longer read. A server's system tools are in its repo's" >&2
            echo "       sys_tools.lock (sys_tools, appimage.<command>)." >&2
            exit 1 ;;
        -h|--help) sed -n '4,25p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "ERROR: unknown argument: $1" >&2; exit 1 ;;
    esac
    shift
done

HASH="$(sha256sum Dockerfile.base | cut -c1-12)"
[ ${#HASH} -eq 12 ] || { echo "ERROR: could not hash Dockerfile.base" >&2; exit 1; }
TAG="server_hosting_base:$HASH"

if [ "$MODE" = print-tag ]; then
    echo "$TAG"
    exit 0
fi

# Present, absent, or docker itself failing: only "No such image" means absent.
have_base() {
    local err
    if err="$(docker image inspect --format '{{.Id}}' "$TAG" 2>&1 >/dev/null)"; then
        return 0
    fi
    case "$err" in
        *"No such image"*) return 1 ;;
        *) echo "ERROR: docker image inspect $TAG failed: $err" >&2; exit 2 ;;
    esac
}

if [ "$MODE" = check ]; then
    have_base || exit 1
    BUILT="$(docker run --rm "$TAG" sed -n 's/^built: //p' /etc/server_hosting_base.txt)" \
        || { echo "ERROR: could not read $TAG's build record" >&2; exit 2; }
    echo "$BUILT"
    exit 0
fi

# shellcheck source=lib_docker.sh
source "./lib_docker.sh"
require_buildkit || exit 1

echo "==> Building base0 $TAG from scratch (Dockerfile.base)"
[ -n "$MIRROR" ] && echo "    Ubuntu mirror: $MIRROR"
[ -n "$SECURITY_MIRROR" ] && echo "    Ubuntu security mirror: $SECURITY_MIRROR"

# --pull and --no-cache: a refresh is for taking updates, so nothing is reused.
# The build context is empty.
CONTEXT="$(mktemp -d)"
trap 'rm -rf "$CONTEXT"' EXIT
docker build --pull --no-cache \
    --build-arg "UBUNTU_MIRROR=$MIRROR" \
    --build-arg "UBUNTU_SECURITY_MIRROR=$SECURITY_MIRROR" \
    -f Dockerfile.base -t "$TAG" "$CONTEXT"

echo "==> base0 $TAG built:"
docker run --rm "$TAG" sed -n '1,4s/^/    /p' /etc/server_hosting_base.txt
echo "    (full package list: docker run --rm $TAG cat /etc/server_hosting_base.txt)"
