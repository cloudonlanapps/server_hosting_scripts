#!/bin/bash
# install-sys-tools.sh FILE — install a server's system tools, as its repo's
# sys_tools.lock names them. Run by Dockerfile on base0, as root.
#
# The file is in the product config's syntax, without sections:
#
#   sys_tools = ffmpeg poppler-utils postgresql-client
#   appimage.magick = https://…/ImageMagick-7.1.2-23-gcc-x86_64.AppImage sha256:3942…
#
#   sys_tools          apt packages
#   appimage.<command> an AppImage, checked against its SHA-256, extracted to
#                      /opt/<command> (Docker has no FUSE) and linked as
#                      /usr/local/bin/<command>
#
# An empty FILE installs nothing: a repo without sys_tools.lock gets base0 only.
# A line that is not one of these fails the build.
set -euo pipefail

FILE="${1:?usage: install-sys-tools.sh FILE}"
APT=""
APPIMAGES=()   # "command url sha256", in file order

while IFS= read -r line || [ -n "$line" ]; do
    line="${line%$'\r'}"
    t="${line#"${line%%[![:space:]]*}"}"
    case "$t" in ''|'#'*|';'*) continue ;; esac
    case "$t" in
        *=*) ;;
        *) echo "ERROR: sys_tools.lock: no '=' in line: $t" >&2; exit 1 ;;
    esac
    key="${t%%=*}"; value="${t#*=}"
    key="${key%"${key##*[![:space:]]}"}"
    value="${value#"${value%%[![:space:]]*}"}"; value="${value%"${value##*[![:space:]]}"}"
    case "$key" in
        sys_tools)
            case "$value" in *[!a-z0-9.+:\ -]*)
                echo "ERROR: sys_tools.lock: sys_tools must be package names, got '$value'" >&2; exit 1 ;;
            esac
            APT="$APT $value" ;;
        appimage.*)
            cmd="${key#appimage.}"
            case "$cmd" in ''|[!a-z0-9]*|*[!a-z0-9_.-]*)
                echo "ERROR: sys_tools.lock: $key: the command must be lowercase letters, digits, '.', '_' or '-'" >&2; exit 1 ;;
            esac
            read -r url sum extra <<<"$value"
            case "$url" in https://*) ;; *)
                echo "ERROR: sys_tools.lock: $key: the URL must be https://, got '$url'" >&2; exit 1 ;;
            esac
            sum="${sum#sha256:}"
            if [ -n "${extra:-}" ] || ! [[ "$sum" =~ ^[0-9a-f]{64}$ ]]; then
                echo "ERROR: sys_tools.lock: $key must be '<https URL> sha256:<64 hex>'" >&2; exit 1
            fi
            APPIMAGES+=("$cmd $url $sum") ;;
        *)
            echo "ERROR: sys_tools.lock: $key is not a known setting (sys_tools, appimage.<command>)" >&2
            exit 1 ;;
    esac
done < "$FILE"

APT="$(printf '%s\n' $APT | sort -u | tr '\n' ' ')"; APT="${APT% }"
if [ -n "$APT" ]; then
    echo "==> sys_tools: $APT"
    apt-get update
    # shellcheck disable=SC2086
    apt-get install -y --no-install-recommends $APT
    rm -rf /var/lib/apt/lists/*
fi

for a in ${APPIMAGES[@]+"${APPIMAGES[@]}"}; do
    read -r cmd url sum <<<"$a"
    echo "==> appimage.$cmd: $url"
    curl -fsSL --retry 3 -o /tmp/app.AppImage "$url"
    echo "$sum  /tmp/app.AppImage" | sha256sum -c -
    chmod +x /tmp/app.AppImage
    rm -rf /tmp/squashfs-root "/opt/$cmd"
    (cd /tmp && ./app.AppImage --appimage-extract >/dev/null)
    mv /tmp/squashfs-root "/opt/$cmd"
    ln -sf "/opt/$cmd/AppRun" "/usr/local/bin/$cmd"
    rm /tmp/app.AppImage
done

# Kept in the image, beside base0's record, so a running container can say
# what it was built with.
cp "$FILE" /etc/server_hosting_sys_tools.lock
