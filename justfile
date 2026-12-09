# Lifecycle recipes for a deployed server. Generic: nothing here names a
# product. The deployment supplies CONF and BACKUP_DIR by exporting them.

#
# First-run bootstrap is not here — that is the installer's job. These are the
# commands for a deployment that already exists.
#
# Not run directly. A deployment's justfile imports this one and exports the
# two values it needs:
#
#     export SCRIPTS := justfile_directory() / "server_hosting_scripts"
#     export CONF := justfile_directory() / "host_<product>.conf"
#     export BACKUP_DIR := justfile_directory() / "backup"
#     import 'server_hosting_scripts/justfile'
#
# Then `just deploy prod` works from the deployment directory. CONF and
# BACKUP_DIR are read from the environment rather than declared here, because
# `just` rejects a variable defined in both the importing and imported file.
#
# SCRIPTS is passed in rather than derived. justfile_directory() would resolve
# to the importing file's directory under an import, and source_directory()
# — which does the right thing — needs just 1.23, newer than distributions
# ship. The importing justfile already knows where it put these scripts.

default:
    @just --list

# Fail early and clearly when the importing justfile did not export CONF.
_require-conf:
    #!/usr/bin/env bash
    if [ -z "${SCRIPTS:-}" ] || [ ! -d "${SCRIPTS:-}" ]; then
        echo "ERROR: SCRIPTS is unset or not a directory: '${SCRIPTS:-}'" >&2
        echo "       The importing justfile must export it." >&2
        exit 1
    fi
    if [ -z "${CONF:-}" ] || [ ! -f "${CONF:-}" ]; then
        echo "ERROR: CONF is unset or not a file: '${CONF:-}'" >&2
        echo "       Run from a deployment directory whose justfile imports this one," >&2
        echo "       or set it: SCRIPTS=... CONF=... just -f .../justfile <recipe>" >&2
        exit 1
    fi

# ── Stack lifecycle ───────────────────────────────────────────────────────────

# Deploy <env>: rebuild the image and restart the stack.
deploy env="": _require-conf
    @if [ -z "{{env}}" ]; then just --list; else "$SCRIPTS/deploy-conf.sh" "$CONF" "{{env}}"; fi

# Restart <env> reusing the saved deploy config (faster than deploy).
restart env="": _require-conf
    @if [ -z "{{env}}" ]; then just --list; else "$SCRIPTS/restart-conf.sh" "$CONF" "{{env}}"; fi

# Rebuild this host's base0 image from scratch, taking every security update.
# Extra arguments go to refresh-base.sh (--mirror URL ...).
refresh-base *args:
    @"$SCRIPTS/refresh-base.sh" {{args}}

# Run by hand only. It lists them and asks first. --dry-run lists only,
# --yes asks nothing.
# Remove the packs and host venvs no image on this host needs.
cleanup *args:
    @"$SCRIPTS/cleanup.sh" {{args}}

# Stop <env>. No secrets needed.
stop env="": _require-conf
    @if [ -z "{{env}}" ]; then just --list; else "$SCRIPTS/stop-conf.sh" "$CONF" "{{env}}"; fi

# DESTRUCTIVE, and single purpose — it neither backs up nor restores. Take a
# backup first.

# Blank <env>: stop the server, empty the database, clear uploads and static.
reset env="": _require-conf
    @if [ -z "{{env}}" ]; then just --list; else "$SCRIPTS/reset-conf.sh" "$CONF" "{{env}}"; fi

# ── Restore ───────────────────────────────────────────────────────────────────
# Reads archives already sitting in BACKUP_DIR. Putting them there is out of
# scope by design: restore then needs no credentials for, and no network path
# to, wherever backups are kept.

# List the archives available locally.
restore-list: _require-conf
    @"$SCRIPTS/restore-backup.sh" "$CONF" --list --backup-dir "$BACKUP_DIR"

# Restore <env> from an archive in BACKUP_DIR — newest, or a given stamp/path.
restore-backup env="" archive="": _require-conf
    @if [ -z "{{env}}" ]; then just --list; else "$SCRIPTS/restore-backup.sh" "$CONF" "{{env}}" {{archive}} --backup-dir "$BACKUP_DIR"; fi

# Show what a restore would do, touching nothing.
restore-dry env="" archive="": _require-conf
    @if [ -z "{{env}}" ]; then just --list; else DRY_RUN=1 "$SCRIPTS/restore-backup.sh" "$CONF" "{{env}}" {{archive}} --backup-dir "$BACKUP_DIR"; fi

# ── Secrets ───────────────────────────────────────────────────────────────────

# Not optional where media is encrypted at rest: uploads are ciphertext under a
# per-environment KEK held only in this store. A media backup without the key is
# unrecoverable noise, so treat the two as one backup.

# Back up the `pass` store AND the GPG key material needed to read it.
backup-pass: _require-conf
    @"$SCRIPTS/backup-pass.sh" "$CONF"

# ── Notes ─────────────────────────────────────────────────────────────────────
#
# Backups are taken outside this repo (udesktop's backup chain); restore-backup.sh
# (`just restore-backup`) loads them.
#
# nginx is configured once per domain, by hand, with setup-nginx-conf.sh. There is no
# recipe to re-install it: the vhost is generated and then rewritten in place by
# certbot, so a second install would drop a live site back to plain HTTP.
