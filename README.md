# server_hosting_scripts

Generic tooling for running a FastAPI server as a Docker stack: one compose
project per environment, with its database, its workers and the services it
depends on. Nothing here names a product. A product is described by one
product config, and this tooling turns it into a stack on each host.

## Prerequisites

- **Docker**, with the current user in the `docker` group:
  `groups | grep docker` (fix with `sudo usermod -aG docker $USER && newgrp docker`)
- **BuildKit** (the buildx plugin), which the images are built with: `docker buildx version`.
  Ubuntu's `docker.io` comes without it: `sudo apt install docker-buildx`
  (`docker-buildx-plugin` with Docker's own `docker-ce`). A deploy checks for it first.
- **git**, **curl**, **just** (1.19+, for `import`), and **`pass`** with an
  unlocked GPG agent when the config names pass entries
- For a private server repo: a token with read access to it, in `pass`

## The product config

The product config standard is [`docs/user_manual.conf`](docs/user_manual.conf)
(version 0.1.0). It is a commented template: every section and key, what it
does, its default, and the rules the setup checks. Where this README and the
manual differ, the manual is right.

In short:

| Section | What it holds |
|---|---|
| `[tooling]` | `url` and `ref` of this repo, and `git_token` for a private one |
| `[product]` | `company_id`, `project`, `git_url`, `git_token`, `db_type`, `uv_extras`, `mount.<label>`, `dep.<name>.env`, `nginx` |
| `[env.prod]` `[env.beta]` `[env.dev]` | `branch` (`ref` in dev), `port`, `websites`, `domain`, `db_url`, `uv_extras`, `mount.<label>`, `dep.<name>.url` or `.compose`, `use_host_venv`, `bootstrap_password`, `postgres_password` |
| `[server_env]` `[server_env.<env>]` | the app's own settings, passed as they are |
| `[worker.<name>]` | `ids`, `command`, `gpu`: processes from the server's image |
| `[worker_env.<name>]` `[worker_env.<name>.<env>]` | a worker's own settings, over the server's |

A value starting with `@` is a `pass` entry. The tooling reads it at deploy
time and gives it to the containers as a file in `/run/secrets/`, never as an
environment variable and never on disk.

## The server repo's contract

What every server repo must provide is in the manual, under "The server repo's
contract". `<package>` is the name in its `pyproject.toml` with `-` changed to
`_`.

| | |
|---|---|
| `PRODUCT_NAME` | a file on `main`: the product's display name |
| `VERSION` | a file: the server's version |
| `uv.lock` | committed; the image is built with `uv sync --frozen` |
| `<package>/main.py` | defines `app`, run as `uvicorn <package>.main:app` on port 8000 |
| `GET /health` | 200 when the server is ready |
| `<package>_migrate` | console script: brings the database to the current schema, on every start |
| `<package>_bootstrap` | console script, no arguments: runs after `_migrate` on every start |
| `sys_tools.lock` | the system packages the server needs, if any |

One branch per deployed environment, for example `release` for prod and
`beta_release` for beta.

## Setting up a product on a host

```bash
# 1. The template, at the tooling commit you choose, named after the product
curl -fsSL https://raw.githubusercontent.com/cloudonlanapps/server_hosting_scripts/<commit>/docs/user_manual.conf -o compute.conf
# 2. Fill it in: every <...> placeholder, and [tooling] ref = <commit>
# 3. The setup, at the same commit
curl -fsSL https://raw.githubusercontent.com/cloudonlanapps/server_hosting_scripts/<commit>/deploy_server.sh | bash -s -- compute.conf
# 4. Deploy
cd builds/compute && just deploy dev
```

`deploy_server.sh` reads `[tooling]`, checks this repo out at `ref` into the
build folder `<config folder>/builds/<name>/`, and hands over to that
version's `setup-conf.sh`. A config is `<name>.conf` of any name, and several
may share a folder. A relative path in a config is relative to the config's
folder.

`setup-conf.sh` checks the whole config before it asks anything. A section or
key it does not know, a placeholder left in, a name that breaks the rules or a
key the deploy sets itself is an error that names the key. Then it asks two
things, because only two are decided per host: which environments this host
serves, and the port for each. It writes the host conf
(`host_<project>_server.conf`) and a justfile into the build folder.

The config is data, not code. `setup-conf.sh` parses it rather than sourcing
it, so a product config cannot run anything. The host conf is the setup's
output: it is rewritten in full on every run, and never edited by hand. The
answers survive a reconfigure, because the existing host conf is read first
and each answer becomes the default.

Whether a run asks again is decided by the server's own `VERSION`, read from
git and compared with the version recorded in the host conf. The same
major.minor means there is nothing to ask.

The environment names are fixed: `prod`, `beta` and `dev`. `dev` may track a
commit, and always allows any website (CORS `*`). `prod` and `beta` track a
branch.

**Where the server's port listens** depends on the domain, not on the
environment (#80). With `domain = <host>` in `[env.<env>]`, nginx serves that
domain, so the port is bound to 127.0.0.1. Without one, the port itself is the
address, on every interface. Ports Docker publishes are not filtered by ufw,
so a domain is what keeps a port off the network.

## What a deploy runs

One compose project per environment, `<company_id>_<project>_<env>`, on its
own network:

| Container | What it is |
|---|---|
| `<company_id>_<project>_server_<env>` | the server |
| `<company_id>_<project>_postgres_<env>` | the PostgreSQL container, with `db_type = postgres` and no `db_url` |
| `<company_id>_<project>_<id>_<env>` | one per worker id, from the server's image |
| `<company_id>_<project>_<dep>_<env>` | a dependency with `dep.<name>.compose` |

The server container starts with `<package>_migrate`, then
`<package>_bootstrap`, then the app. With a PostgreSQL container it waits for
the database first. Workers start once the server is healthy. The server
waits for each dependency the deploy runs: to start, or to be healthy when its
compose file gives it a healthcheck. A dependency's compose file is included
as it is, so its relative paths are its own.

## What the tooling keeps on a host

| Path | What it holds |
|---|---|
| `<config folder>/builds/<name>/` | the build folder: the host conf, the justfile and the pinned tooling |
| `~/.local/share/<company_id>_<project>_<env>/` | the app's data, mounted whole at `/data`: `db/`, `uploads/`, `static/` |
| `~/.local/share/server_hosting/<company_id>_<project>_<env>_state/` | the tooling's own files: `.deploy.env` and the compose files. Rewritten on every deploy |
| `~/.local/share/server_hosting/packs/` | the shared packs, for every product on the host |
| `~/.local/share/server_hosting/<company_id>_<project>_venvs/` | the host venvs, for `use_host_venv = true` |

The packs and host venvs were at `~/.local/share/server_hosting_packs/` and
`~/.local/share/<company_id>_<project>/` before #82. The first deploy with
this version moves them and leaves a symlink at the old place, for tooling
pinned before the move. A `restart` of a stack not deployed since reads its
state from the data folder, where it used to be.

## Commands once deployed

Run `just` from the build folder. `<env>` is an environment this host serves.

```bash
just --list                # every recipe
just deploy <env>          # rebuild the image and restart the stack
just refresh-base          # rebuild this host's base0 image, taking security updates
just cleanup               # remove the packs and host venvs no image needs (asks first)
just restart <env>         # restart using the saved config
just stop <env>            # stop the stack
just reset <env>           # DESTRUCTIVE: empty the database, clear uploads and static
just backup-pass           # back up the pass store and its GPG key material
```

### The image

A deploy's image is built in this order:

```
base0 → sys_tools + appimage.* → pyproject.toml + uv.lock → uv sync → code → certifi fix → entrypoint
```

**base0** (`Dockerfile.base`) is `ubuntu:24.04` with the system Python (3.12),
git, curl, ca-certificates and uv, and no emSign root. It is the same for every
product and server, holds no secret and no checkout, and is built once per host
and kept. Every venv uses its Python (`UV_PYTHON=/usr/bin/python3`), so a server
must allow Python 3.12.

**The server's system tools** come from `sys_tools.lock` at the root of the
server repo, in the product config's syntax:

```ini
sys_tools = ffmpeg poppler-utils postgresql-client
appimage.magick = https://github.com/ImageMagick/ImageMagick/releases/download/7.1.2-23/ImageMagick-7.1.2-23-gcc-x86_64.AppImage sha256:394276441870822786a8bb0ef8ec56db744567d2662ba5c1e1404e2ad969a28b
```

- `sys_tools`: Ubuntu packages.
- `appimage.<command>`: an AppImage, checked against its SHA-256, extracted to
  `/opt/<command>` (Docker has no FUSE) and linked as `/usr/local/bin/<command>`.

A repo without the file gets base0 only. A postgres server names
`postgresql-client` there: the entrypoint needs `pg_isready` and `psql`. Each
server checks its own tools when it starts, and does not serve `/health` if a
check fails, so the deploy fails.

Each step copies only the files it needs from the checkout (`sys_tools.lock`,
then `pyproject.toml` and `uv.lock`, then the source), so Docker reuses a step
while its inputs are unchanged. A `uv.lock` change reruns only the uv step and
what follows it.

base0 is tagged `server_hosting_base:<hash of Dockerfile.base>`, so every
product on a host at the same tooling version shares one, and a tooling version
that changes `Dockerfile.base` gets its own.

A deploy builds base0 when the host has none for its `Dockerfile.base`.
Otherwise it shows when base0 was built and asks whether to rebuild it from
scratch, taking security updates (default no). Without a terminal the deploy
reuses it. Either way this happens before the stack is stopped.
`just refresh-base` rebuilds it without deploying.

When the default Ubuntu mirror is slow from a host, pick another for that build,
on the command line or with `UBUNTU_MIRROR` / `UBUNTU_SECURITY_MIRROR` set for a
deploy:

```bash
just refresh-base --mirror http://in.archive.ubuntu.com/ubuntu/
```

What went into base0: `docker run --rm <tag> cat /etc/server_hosting_base.txt`.
What a server's image added: `/etc/server_hosting_sys_tools.lock`.

### Python packages

`uv sync` keeps its download cache on the host (a BuildKit cache mount shared
by every stack there), so a deploy downloads only the packages the host has not
fetched before, and `uv.lock`'s hashes check each one. When PyPI is unreachable
from a host but the cache holds every package, `UV_OFFLINE=1` for a deploy
installs from the cache alone.

A deploy resolves the branch to the commit it names now, and builds in layers
keyed on it: the source at that commit, then the dependencies from
`pyproject.toml` and `uv.lock` alone, then the project. A commit that changes
only code reuses the installed packages; redeploying the same commit reuses
the whole image.

A deploy builds the new image before it stops the stack, so a failed build
leaves the running server up.

### Shared packs

A package whose wheel in `uv.lock`, for the host's platform, is 100 MB or more
(torch, triton, the nvidia libraries) is a **pack**: it is kept once per host,
outside every image, and mounted read-only at `/srv/packs`. `packs.py` lists
them; it is the one list for the build and the deploy.

- **Identity.** `<name>-<version>-<first 12 hex of the wheel's sha256>`, e.g.
  `torch-2.15.0-6d8c86f4e33a`. The same wheel gives the same pack for any
  product or environment on the host.
- **Store.** `~/.local/share/server_hosting/packs/<id>/`.
- **In the image.** `uv sync --no-install-package <each pack>`, a `_packs.pth`
  in site-packages that names `/srv/packs/<id>` for each, and `/app/.packs`
  with the list. An image with packs does not run without the store.
- **Made by the deploy,** after the build and before the old stack stops: for
  each pack the host has not got, a one-off container from base0 runs
  `uv pip install --target <id> --no-deps --require-hashes` on that one wheel,
  then writes `<id>/.complete`. A lock stops two deploys making the same pack.
  A failed pack leaves the old stack running. A restart makes none: it says
  which are missing.

A deploy removes no pack. Cleaning up the store is a command run by hand
(*Cleanup* below).

### The venv on the host: `use_host_venv`

`use_host_venv = true` in `[env.<env>]` (off by default) keeps that
environment's venv on the host instead of in the image. The image is then built
without a venv, in seconds, and a `uv.lock` change needs a new venv instead of a
new image layer.

- **Folder.** `~/.local/share/server_hosting/<company_id>_<project>_venvs/`, shared by every
  environment of the product: `uv/` (uv's cache) and `venvs/venv-<12 hex>/`,
  mounted read-only at `/srv/pyenv`. The cache and the venvs are under one
  mount, so each venv is hard-linked from the cache.
- **Key.** sha256 of `key.txt` in the venv: the scheme (`1`), base0's tag, the
  extras, `uv.lock`, `pyproject.toml` and the packs. The project is installed
  editable from `/app`, so a commit that changes only code reuses the venv.
- **Built by the deploy,** after the packs and before the old stack stops, in a
  one-off container of the new image, at its final path (a venv cannot be
  moved). `.complete` is written last; a folder without it is built again. A
  restart builds none.
- The containers find it through `UV_PROJECT_ENVIRONMENT`, with `UV_CACHE_DIR`
  in `/tmp`: `uv run` cannot lock a read-only cache.

Measured with cl_compute on the laptop: the first venv 35 s from an empty cache,
a new one after a `uv.lock` change 2 s.

### Cleanup

`just cleanup` (`cleanup.sh`) removes the packs and host venvs that no image on
the host needs. No deploy runs it: a stack may be stopped and removed for a
while during testing, and its packs must survive.

1. It lists the images labelled `server_hosting=1`.
2. It reads each image's `/app/.packs`, and works out the host venv each needs
   (the same key as the deploy, from `/app` and `/etc/server_hosting_build.txt`).
3. It lists the packs and host venvs that nothing needs, asks `[y/N]`, and
   removes them under the deploys' locks.

Packs are kept for every image still on the host, so a rollback to one finds
them. If reading any image fails, it removes nothing. If an image has no build
record (built before this command), it removes no host venv. It only touches
host venv folders a deploy marked (`.server_hosting_host_venv`). `--dry-run`
lists only, `--yes` asks nothing. It does not empty the host venvs' uv cache.

### Restore

Reads `backup/` in the build folder and nothing else — it never
contacts a backup host, so it needs no credentials for one. Putting an archive
there is a separate job.

```
backup/<project>-<stamp>.tar.gz    database archive
backup/files/static/               static content
backup/files/uploads/              uploaded media
```

```bash
just restore-list                  # what is available locally
just restore-dry <env>             # resolve everything, touch nothing
just restore-backup <env>          # newest archive
just restore-backup <env> <stamp>  # a specific one
```

Restore refuses when the archive's alembic revision does not match the running
code. Deploy the matching code rather than overriding.

Where media is encrypted at rest, `uploads/` is ciphertext under the **source**
environment's key. The target environment's `encryption_key` must be a copy of
it, or the restored media will not decrypt.

### nginx and TLS

Run once per public environment, as root. It generates the vhost and requests a
certificate; there is no re-install recipe, because certbot rewrites the vhost
in place and a second run would drop a live site to plain HTTP. To redo it,
remove the file under `/etc/nginx/sites-available/` first, or pass `--force`.

```bash
cd builds/<name>
sudo server_hosting_scripts/setup-nginx-conf.sh ../../<name>.conf <env>   # domain + port from the config
sudo server_hosting_scripts/setup-security.sh --domain <domain>:<port>    # ufw, fail2ban, rate limits
sudo server_hosting_scripts/audit-security.sh --domain <domain> --conf ../../<name>.conf   # check without changing
```

`setup-security.sh` only adds: it sets ufw's default policies and allows
`UFW_ALLOWED_PORTS`, and leaves every other rule as it is, so a host that also
runs a VPN or NTP keeps their rules. `audit-security.sh` lists those as not
managed here. It refuses to enable ufw if the SSH session's own port is not
allowed.

`setup-nginx-conf.sh` takes the product config and an environment. It reads
the environment's `domain` and `port` from `[env.<env>]`, confirms them, and
calls `setup-nginx.sh`. When this host's setup chose another port, pass
`--port <port>` after the environment. An environment without a domain gets
no nginx.

The nginx settings (location paths, rate limits) are in a file of their own,
named by `[product] nginx`, holding `[nginx]` only. `setup-nginx.sh` and
`audit-security.sh` read it with `--conf <product config>`, over
`security.conf`. Without one they use `security.conf`. The deploy reads
neither. The file's keys: `auth_path`, `api_path`, `rate_api`, `api_burst`,
`public_write_path`, `rate_public_write`, `public_write_burst`.
