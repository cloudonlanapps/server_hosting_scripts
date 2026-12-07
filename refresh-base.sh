#!/bin/bash
set -euo pipefail

# Build this host's template image from Dockerfile.base: the server's system
# layer (apt packages, ImageMagick, pip, uv), which every deploy's image starts
# FROM. Nothing in it is secret or product-specific, so every product on this
# host at the same tooling version shares one.
#
# The tag is server_hosting_base:<first 12 hex of sha256(Dockerfile.base)>, so a
# tooling version that changes Dockerfile.base gets a template of its own and
# one that does not reuses the one already here.
#
# Usage:
#   ./refresh-base.sh                 Rebuild from scratch: pull the newest
#                                     python image, take every Debian update.
#                                     Run on each host before a release.
#   ./refresh-base.sh --check         Exit 0 and print when it was built if this
#                                     host has the template, 1 if it has not,
#                                     2 if docker failed (deploy.sh).
#   ./refresh-base.sh --print-tag     Print the tag and exit.
#
# Options:
#   --mirror URL            Debian mirror for this build, e.g.
#                           http://mirror.sg.gs/debian (or DEBIAN_MIRROR)
#   --security-mirror URL   Debian security mirror, e.g.
#                           http://mirror.sg.gs/debian-security
#                           (or DEBIAN_SECURITY_MIRROR)
#   --imagemagick FILE      The ImageMagick AppImage Dockerfile.base pins, to
#                           use instead of downloading it from GitHub (or
#                           IMAGEMAGICK_APPIMAGE). Checked against the same
#                           SHA-256, so a wrong file fails the build.
#   --template FILE         A product's own template, used instead of
#                           Dockerfile.base ([image] template). It must provide
#                           git, curl, ca-certificates and uv; the deploy image
#                           is built FROM it like any template.
#   --apt "PKG ..."         Packages added on top of the template ([image] apt),
#                           as a layer of their own.
#
# A product template or apt packages get a tag of their own, from the hash of
# what they add: the default recipe's tag stays the hash of Dockerfile.base.

cd "$(dirname "$0")"

MODE=refresh
MIRROR="${DEBIAN_MIRROR:-}"
SECURITY_MIRROR="${DEBIAN_SECURITY_MIRROR:-}"
IMAGEMAGICK="${IMAGEMAGICK_APPIMAGE:-}"
TEMPLATE=""
APT=""

while [ $# -gt 0 ]; do
    case "$1" in
        --check) MODE=check ;;
        --print-tag) MODE=print-tag ;;
        --mirror) shift; MIRROR="${1:?--mirror needs a URL}" ;;
        --security-mirror) shift; SECURITY_MIRROR="${1:?--security-mirror needs a URL}" ;;
        --imagemagick) shift; IMAGEMAGICK="${1:?--imagemagick needs a file}" ;;
        --template) shift; TEMPLATE="${1:?--template needs a file}" ;;
        --apt) shift; APT="${1:-}" ;;
        -h|--help) sed -n '4,32p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "ERROR: unknown argument: $1" >&2; exit 1 ;;
    esac
    shift
done

RECIPE=Dockerfile.base
if [ -n "$TEMPLATE" ]; then
    [ -f "$TEMPLATE" ] || { echo "ERROR: --template: no such file: $TEMPLATE" >&2; exit 1; }
    RECIPE="$TEMPLATE"
fi
HASH="$(sha256sum "$RECIPE" | cut -c1-12)"
[ ${#HASH} -eq 12 ] || { echo "ERROR: could not hash $RECIPE" >&2; exit 1; }
BASE_TAG="server_hosting_base:$HASH"
TAG="$BASE_TAG"
# The apt layer is named for the template under it and the sorted package
# list, so the same packages on the same template are built once per host.
APT="$(printf '%s\n' $APT | sort -u | tr '\n' ' ')"; APT="${APT% }"
if [ -n "$APT" ]; then
    case "$APT" in *[!a-z0-9.+:\ -]*) echo "ERROR: --apt: not a package list: $APT" >&2; exit 1 ;; esac
    TAG="server_hosting_base:$(printf '%s apt:%s' "$HASH" "$APT" | sha256sum | cut -c1-12)"
fi

if [ "$MODE" = print-tag ]; then
    echo "$TAG"
    exit 0
fi

# Present, absent, or docker itself failing: only "No such image" means absent.
have_template() {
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
    have_template || exit 1
    if [ "$RECIPE" = Dockerfile.base ] && [ -z "$APT" ]; then
        BUILT="$(docker run --rm "$TAG" sed -n 's/^built: //p' /etc/server_hosting_base.txt)" \
            || { echo "ERROR: could not read $TAG's build record" >&2; exit 2; }
    else
        # A product template keeps no build record of ours; the image's own
        # creation time says the same thing.
        BUILT="$(docker image inspect --format '{{.Created}}' "$TAG")" \
            || { echo "ERROR: could not read $TAG's creation time" >&2; exit 2; }
    fi
    echo "$BUILT"
    exit 0
fi

# shellcheck source=lib_docker.sh
source "./lib_docker.sh"
require_buildkit || exit 1

echo "==> Building template $BASE_TAG from scratch ($RECIPE)"
[ -n "$MIRROR" ] && echo "    Debian mirror: $MIRROR"
[ -n "$SECURITY_MIRROR" ] && echo "    Debian security mirror: $SECURITY_MIRROR"

# --pull and --no-cache: a refresh is for taking updates, so nothing is reused.
# The build context holds nothing but the ImageMagick AppImage, when given.
CONTEXT="$(mktemp -d)"
trap 'rm -rf "$CONTEXT"' EXIT
if [ -n "$IMAGEMAGICK" ]; then
    [ -f "$IMAGEMAGICK" ] || { echo "ERROR: --imagemagick: no such file: $IMAGEMAGICK" >&2; exit 1; }
    echo "    ImageMagick from: $IMAGEMAGICK"
    cp "$IMAGEMAGICK" "$CONTEXT/magick.AppImage"
fi
docker build --pull --no-cache \
    --build-arg "DEBIAN_MIRROR=$MIRROR" \
    --build-arg "DEBIAN_SECURITY_MIRROR=$SECURITY_MIRROR" \
    -f "$RECIPE" -t "$BASE_TAG" "$CONTEXT"

if [ "$RECIPE" = Dockerfile.base ]; then
    echo "==> Template $BASE_TAG built:"
    docker run --rm "$BASE_TAG" sed -n '1,6s/^/    /p' /etc/server_hosting_base.txt
    echo "    (full package list: docker run --rm $BASE_TAG cat /etc/server_hosting_base.txt)"
else
    echo "==> Template $BASE_TAG built from $RECIPE"
fi

if [ -n "$APT" ]; then
    echo "==> Adding packages on top: $APT"
    # shellcheck disable=SC2086
    printf 'FROM %s\nRUN apt-get update \\\n    && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends %s \\\n    && rm -rf /var/lib/apt/lists/*\n' \
        "$BASE_TAG" "$APT" > "$CONTEXT/Dockerfile.apt"
    docker build --no-cache -f "$CONTEXT/Dockerfile.apt" -t "$TAG" "$CONTEXT"
    echo "==> Template $TAG built ($BASE_TAG + $APT)"
fi
