#!/bin/bash
set -euo pipefail

# cleanup.sh — remove the shared packs and host venvs that no image on this
# host needs (#71). Run by hand only: no deploy runs it, because a stack may be
# stopped and removed for a while during testing, and its packs must survive.
#
#   1. List the images labelled server_hosting=1 (every image this tooling
#      builds, running or not, tagged or not).
#   2. Read each image's /app/.packs, and work out the host venv it needs
#      (lib_host_venv.sh's key, from the image's /app and its build record).
#   3. Remove the packs and the host venvs that nothing lists.
#
# Packs are kept for every image still on the host, so a rollback finds them.
# Remove an image first (docker image rm) to let its packs go.
#
# Safety:
#   - If listing or reading any image fails, it removes nothing.
#   - If an image has no build record (/etc/server_hosting_build.txt, built
#     before this command existed), it removes no host venv.
#   - It takes the deploys' locks, so it never removes what a deploy is
#     making.
#
# Usage:
#   ./cleanup.sh          list what would be removed, then ask [y/N]
#   ./cleanup.sh --yes    remove without asking
#   ./cleanup.sh --dry-run  list only

cd "$(dirname "$0")"
# shellcheck source=lib_packs.sh
source "./lib_packs.sh"
# shellcheck source=lib_host_venv.sh
source "./lib_host_venv.sh"

MODE=ask
case "${1:-}" in
    '') ;;
    --yes|-y) MODE=yes ;;
    --dry-run|-n) MODE=dry ;;
    -h|--help) sed -n '4,27p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "ERROR: unknown argument: $1" >&2; exit 1 ;;
esac

# ── What the images need ────────────────────────────────────────────────────
if ! IMAGES="$(docker image ls --all --no-trunc --filter label=server_hosting=1 --format '{{.ID}}' | sort -u)"; then
    echo "ERROR: could not list the images; nothing removed." >&2
    exit 1
fi
declare -A KEEP_PACK=() KEEP_VENV=()
VENVS_KNOWN=true
n=0
for image in $IMAGES; do
    n=$((n + 1))
    read_packs "$image" || { echo "ERROR: could not read $image; nothing removed." >&2; exit 1; }
    while read -r id _rest; do [ -n "$id" ] && KEEP_PACK[$id]=1; done <<< "$PACK_LINES"
    if ! record="$(docker run --rm --entrypoint /bin/sh "$image" -c \
            'if [ -f /etc/server_hosting_build.txt ]; then cat /etc/server_hosting_build.txt; else echo none; fi')"; then
        echo "ERROR: could not read $image; nothing removed." >&2
        exit 1
    fi
    if [ "$record" = none ]; then
        VENVS_KNOWN=false
        continue
    fi
    base="$(sed -n 's/^base0: //p' <<< "$record")"
    extras="$(sed -n 's/^extras: //p' <<< "$record")"
    host_venv_key "$image" "$base" "$extras" || { echo "ERROR: could not read $image; nothing removed." >&2; exit 1; }
    KEEP_VENV[$HOST_VENV_NAME]=1
done
echo "==> $n image(s) labelled server_hosting=1"

# ── What is on the host ─────────────────────────────────────────────────────
# Packs not yet moved by a deploy (#82) are still at the old place.
[ ! -e "$PACKS_DIR" ] && [ -d "$OLD_PACKS_DIR" ] && [ ! -L "$OLD_PACKS_DIR" ] && PACKS_DIR="$OLD_PACKS_DIR"
REMOVE=()
if [ -d "$PACKS_DIR" ]; then
    for d in "$PACKS_DIR"/*/; do
        [ -d "$d" ] || continue
        id="$(basename "$d")"
        [ -n "${KEEP_PACK[$id]:-}" ] || REMOVE+=("${d%/}")
    done
fi
# Host venv folders: ~/.local/share/server_hosting/<company_id>_<project>_venvs/
# venvs/venv-<12 hex>, or ~/.local/share/<company_id>_<project>/venvs/ where a
# deploy has not moved them yet, in a folder the deploy marked as its own. The
# symlinks left at the old places are skipped, so nothing is counted twice. A
# venv a kept image needs also keeps the packs its key.txt names.
VENV_ROOTS=()
for marker in "$HOME"/.local/share/server_hosting/*_venvs/"$HOST_VENV_MARKER" \
              "$HOME"/.local/share/*/"$HOST_VENV_MARKER"; do
    [ -f "$marker" ] || continue
    root="$(dirname "$marker")"
    [ -L "$root" ] && continue
    VENV_ROOTS+=("$root")
    for v in "$root"/venvs/venv-*/; do
        [ -d "$v" ] || continue
        name="$(basename "$v")"
        [[ "$name" =~ ^venv-[0-9a-f]{12}$ ]] || continue
        if [ -n "${KEEP_VENV[$name]:-}" ] || [ "$VENVS_KNOWN" = false ]; then
            for id in $(sed -n 's/^packs: //p' "$v/key.txt" 2>/dev/null); do
                if [ -z "${KEEP_PACK[$id]:-}" ]; then
                    KEEP_PACK[$id]=1
                    for i in "${!REMOVE[@]}"; do [ "${REMOVE[$i]}" = "$PACKS_DIR/$id" ] && unset 'REMOVE[i]'; done
                fi
            done
            continue
        fi
        REMOVE+=("${v%/}")
    done
done

[ "$VENVS_KNOWN" = true ] || echo "    Some image has no build record: no host venv is removed."
echo "==> Kept: ${#KEEP_PACK[@]} pack(s), ${#KEEP_VENV[@]} host venv(s) in use"
if [ ${#REMOVE[@]} -eq 0 ]; then
    echo "==> Nothing to remove."
    exit 0
fi
echo "==> Not needed by any image on this host:"
for r in "${REMOVE[@]}"; do echo "    $(du -sh "$r" | cut -f1)  $r"; done

case "$MODE" in
    dry) exit 0 ;;
    ask)
        { true >/dev/tty; } 2>/dev/null || { echo "No terminal: run with --yes to remove them." >&2; exit 1; }
        printf 'Remove these? [y/N]: ' > /dev/tty
        read -r _go < /dev/tty || true
        case "${_go:-N}" in [yY]*) ;; *) echo "Nothing removed."; exit 0 ;; esac
        ;;
esac

# ── Remove, under the deploys' locks ────────────────────────────────────────
if [ -d "$PACKS_DIR" ]; then
    exec 9>>"$PACKS_DIR/.lock"
    flock 9
fi
for root in ${VENV_ROOTS[@]+"${VENV_ROOTS[@]}"}; do
    exec {fd}>>"$root/.lock"
    flock "$fd"
done
for r in "${REMOVE[@]}"; do
    # Not complete first, so nothing half-removed looks usable.
    rm -f "$r/.complete" && rm -rf "$r" && echo "    removed $r"
done
echo "==> Done."
