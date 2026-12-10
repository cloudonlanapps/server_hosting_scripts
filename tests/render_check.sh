#!/usr/bin/env bash
#
# render_check.sh — prove a product config renders what it rendered before.
#
# For each product config, offline and without a docker daemon:
#   1. setup-conf.sh, with no terminal, writes the host conf, serving every
#      environment;
#   2. deploy-conf.sh <conf> <env> --render-only prints the compose config each
#      environment would bring up;
# and both are compared with the goldens. A difference is a failure: either the
# change was meant (re-run with --update and commit the goldens with it) or it
# is a regression in a deployment that did not ask for anything new.
#
# Usage:
#   tests/render_check.sh [--update]                     the fixtures in tests/fixtures,
#                                                        and the configs in tests/bad
#                                                        that must be refused
#   tests/render_check.sh [--update] --golden DIR CONF   any product config, goldens in DIR
#
# The second form checks a real product's config without copying it here.
# `pass` is faked (every entry exists and reads back as a fixed string) and the
# server's VERSION is stubbed, so nothing leaves this machine.

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPTS="$(cd "$HERE/.." && pwd)"
UPDATE=0
GOLDEN=""
CONFS=()
while [ $# -gt 0 ]; do
    case "$1" in
        --update) UPDATE=1 ;;
        --golden) shift; GOLDEN="${1:?--golden needs a directory}" ;;
        -h|--help) sed -n '3,20p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) CONFS+=("$1") ;;
    esac
    shift
done
if [ ${#CONFS[@]} -eq 0 ]; then
    [ -z "$GOLDEN" ] || { echo "ERROR: --golden needs a product config" >&2; exit 2; }
    for c in "$HERE"/fixtures/*/product.conf; do CONFS+=("$c"); done
elif [ ${#CONFS[@]} -gt 1 ] && [ -n "$GOLDEN" ]; then
    echo "ERROR: --golden takes one product config" >&2; exit 2
fi
command -v docker >/dev/null || { echo "ERROR: the docker CLI is needed for 'docker compose config'" >&2; exit 2; }

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/bin"

# Every pass entry exists and reads back as a string derived from its path:
# deterministic, long enough for deploy.sh's checks, and plainly fake.
cat > "$WORK/bin/pass" <<'PASS'
#!/bin/sh
[ "$1" = show ] || exit 0
printf 'fake-secret:%s\n' "$2"
PASS
chmod +x "$WORK/bin/pass"

cat > "$WORK/hook.sh" <<'HOOK'
fetch_server_version() { printf '1.0.0'; }
HOOK

FAILED=0
check() {  # check <golden file> <produced file>
    local want="$1" got="$2"
    if [ "$UPDATE" = 1 ]; then
        mkdir -p "$(dirname "$want")"; cp "$got" "$want"; return 0
    fi
    if [ ! -f "$want" ]; then
        echo "  MISSING golden ${want#"$SCRIPTS"/} (run with --update)"; FAILED=1; return 0
    fi
    if diff -u --label "golden" --label "now" "$want" "$got" > "$WORK/diff"; then
        echo "  ok   $(basename "$want")"
    else
        echo "  DIFF $(basename "$want")"; sed 's/^/       /' "$WORK/diff"; FAILED=1
    fi
}

# Paths that differ per run or per checkout are replaced by placeholders.
normalise() { sed -e "s|$WORK|@WORK@|g" -e "s|$SCRIPTS|@SCRIPTS@|g"; }

for conf in "${CONFS[@]}"; do
    conf="$(cd "$(dirname "$conf")" && pwd)/$(basename "$conf")"
    name="$(basename "$(dirname "$conf")")"
    gdir="${GOLDEN:-$HERE/golden/$name}"
    echo "== $name"
    run="$WORK/$name"; mkdir -p "$run/home" "$run/dir"

    # Seed the environment choice: a fresh install serves dev only, and the
    # check wants every environment the product describes.
    project="$(awk -F= '/^\[product\]/{s=1;next} /^\[/{s=0} s&&$1~/^[ \t]*project[ \t]*$/{gsub(/[ \t]/,"",$2);print $2;exit}' "$conf")"
    hostconf="$run/dir/host_${project}_server.conf"
    echo 'ENVS=(prod beta dev)' > "$hostconf"

    if ! HOME="$run/home" PATH="$WORK/bin:$PATH" SETUP_CONF_TEST_HOOK="$WORK/hook.sh" \
            setsid -w "$SCRIPTS/setup-conf.sh" --defaults "$conf" --dir "$run/dir" \
            </dev/null > "$run/setup.log" 2>&1; then
        echo "  FAIL setup-conf.sh:"; sed 's/^/       /' "$run/setup.log"; FAILED=1; continue
    fi
    normalise < "$hostconf" > "$run/host.conf"
    check "$gdir/host.conf" "$run/host.conf"

    # shellcheck disable=SC1090
    envs="$(bash -c 'source "$1"; echo "${ENVS[*]}"' _ "$hostconf")"
    for e in $envs; do
        if ! HOME="$run/home" PATH="$WORK/bin:$PATH" SHS_LAN_ADDRESS=192.0.2.1 \
                "$SCRIPTS/deploy-conf.sh" "$hostconf" "$e" --render-only \
                </dev/null > "$run/deploy.$e.log" 2>&1; then
            echo "  FAIL deploy-conf.sh $e:"; sed 's/^/       /' "$run/deploy.$e.log"; FAILED=1; continue
        fi
        sed -n '/^==> Render only/,$p' "$run/deploy.$e.log" | sed 1d | normalise > "$run/compose.$e.yml"
        [ -s "$run/compose.$e.yml" ] || { echo "  FAIL $e: no compose config printed"; FAILED=1; continue; }
        check "$gdir/compose.$e.yml" "$run/compose.$e.yml"
    done
done

# Configs that must be refused. Each names, on its first line, text the error
# must contain:   # expect: unknown section [server-env]
# Only with the fixtures: a real product's config is never expected to fail.
if [ -z "$GOLDEN" ] && [ "$UPDATE" = 0 ]; then
    for bad in "$HERE"/bad/*.conf; do
        [ -e "$bad" ] || continue
        expect="$(sed -n '1s/^# expect: //p' "$bad")"
        [ -n "$expect" ] || { echo "  FAIL $(basename "$bad"): no '# expect:' line"; FAILED=1; continue; }
        run="$WORK/bad.$(basename "$bad" .conf)"; mkdir -p "$run/home" "$run/dir" "$run/conf"
        # Alone in its folder, with the files the bad configs name: the others
        # share ports, which the setup would refuse first (#88).
        cp "$bad" "$run/conf/"
        for f in "$HERE"/bad/*; do case "$f" in *.conf) ;; *) ln -s "$f" "$run/conf/" ;; esac; done
        if HOME="$run/home" PATH="$WORK/bin:$PATH" SETUP_CONF_TEST_HOOK="$WORK/hook.sh" \
                setsid -w "$SCRIPTS/setup-conf.sh" --defaults "$run/conf/$(basename "$bad")" --dir "$run/dir" \
                </dev/null > "$run/log" 2>&1; then
            echo "  FAIL $(basename "$bad"): accepted, but must be refused"; FAILED=1
        elif grep -qF -- "$expect" "$run/log"; then
            echo "  ok   refused $(basename "$bad")"
        else
            echo "  FAIL $(basename "$bad"): refused without '$expect':"; sed 's/^/       /' "$run/log"; FAILED=1
        fi
    done
fi

if [ "$UPDATE" = 1 ]; then
    [ "$FAILED" = 0 ] || { echo "goldens written, but some runs FAILED (above)"; exit 1; }
    echo "goldens written"; exit 0
fi
[ "$FAILED" = 0 ] && echo "render check passed" || { echo "render check FAILED"; exit 1; }
