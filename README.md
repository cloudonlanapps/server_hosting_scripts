# server_hosting_scripts

Generic tooling for running a FastAPI + PostgreSQL server as a Docker stack.
Nothing here names a product. You write one installer per product; it fetches
this repo and generates a conf and a justfile.

## Prerequisites

- **Docker**, with the current user in the `docker` group:
  `groups | grep docker` — fix with `sudo usermod -aG docker $USER && newgrp docker`
- **BuildKit** (the buildx plugin), which the images are built with: `docker buildx version`.
  Ubuntu's `docker.io` comes without it: `sudo apt install docker-buildx`
  (`docker-buildx-plugin` with Docker's own `docker-ce`). A deploy checks for it first.
- **git**, **just** (1.19+, for `import`), and **`pass`** with a working gpg-agent
- For a private server repo: a fine-grained PAT with **Contents: Read**

## What the server repo must provide

Derived from the `[project] name` in the server repo's own `pyproject.toml`,
with a trailing `_server` stripped — `myproduct-server` gives `myproduct`. A
conf may set `PACKAGE` to override that, for a repo that does not follow the
convention, but it should not need to:

| | Example for `PROJECT="myproduct"` |
|---|---|
| uvicorn entry point | `myproduct_server.main:app` |
| bootstrap command | `myproduct_bootstrap` — seeds the initial admin |
| migrations | `alembic upgrade head`, run on every deploy |
| dependencies | [uv](https://docs.astral.sh/uv/) with a committed `uv.lock` |

One branch per deployed environment, e.g. `release` for prod, `beta_release`
for beta.

---

## How to write an installer for a new product

An installer has two parts: a **product config** — plain INI, holding every
product decision — and a shipped script whose only jobs are to carry that file,
fetch this repo at a pinned ref, and hand both to `setup-conf.sh`.

The config is data, not code. `setup-conf.sh` parses it rather than sourcing it,
so a product config cannot run anything, shadow a function, or set a variable
the tooling relies on.

`setup-conf.sh` owns the conf. It rewrites the file in full on every run that
writes, so nothing in it is hand-edited; what survives a reconfigure is the
answers, because the existing conf is sourced first and each value becomes the
default for the prompt that regenerates it. A setting the product file gained
since falls through to its product default and becomes a new question, which is
what stops a new setting from silently missing an existing deployment.

**This repo holds no product defaults.** It knows a conf's shape — which
variables must exist, which are per-environment — and nothing about their
values. A required value the product config does not declare is a hard error
naming the key.

The one thing it does fix is the set of environment **names**: `prod`, `beta`,
`dev`. Those carry tooling semantics — `dev` is the only one that may track a
commit rather than a branch — so a product picks values for them, never the
set.

**Where the server's port listens** depends on the domain, not on the
environment (#80). With `domain = <host>` in `[env.<env>]`, nginx serves that
domain, so the port is bound to 127.0.0.1 and the server is called only
through nginx. Without one, the port itself is the address: it is
published on every interface, and firewalls are the host's business. Ports
Docker publishes are not filtered by ufw, so a domain is what keeps a port off
the network.

Two things are asked, because only two are decided per machine: which
environments this host serves, and the port for each. Everything else is a
product decision written straight through, a secret derived from `PASS_PREFIX`,
or an unfilled value that stops the install.

Whether a run reconfigures is decided by the server's own `VERSION`, fetched
from git and compared against the `CONF_SCHEMA_VERSION` stamped into the conf.
Same major.minor, there is nothing to ask. Different, it asks again. The server
repo is what makes a setting mandatory, so it is what declares the version.

### The older, single-file form

An installer used to be one shipped file that wrote the conf itself with a
heredoc. That form still works — the conf format has not changed — but it is
what `setup-conf.sh` exists to replace: a conf written once and hand-edited
afterwards cannot receive a new setting, and a regenerated one silently
discards hand-filled values.

**1. Choose values that do not collide with existing deployments:** a
`PROJECT` name, a `PASS_PREFIX`, and one port per environment.

**2. Write the conf your installer will emit.** Required:

```bash
PROJECT="myproduct"
GIT_URL="https://github.com/<org>/<server-repo>.git"
STACK_PREFIX="myprefix"              # names containers and the data dir by env
PASS_PREFIX="secrets/myproduct"      # defaults to $PROJECT

ENVS=(prod beta dev)

prod_GIT_BRANCH="release"     ; prod_PORT="9001" ; prod_ALLOWED_WEBSITES="example.com,www.example.com"
beta_GIT_BRANCH="beta_release"; beta_PORT="9002" ; beta_ALLOWED_WEBSITES="beta.example.com"
dev_GIT_BRANCH="main"         ; dev_PORT="8001"
```

`prod` and `beta` must name a branch. A commit SHA is rejected for anything but
`dev`. `websites` are the origins a browser may call the API from (CORS); a
service only other services call says so with `websites = none`.
`websites = *` lets any origin call it (CORS `*`), for testing beta or prod on
a machine without a domain. It must stand alone, and the deploy prints a
warning for it. Do not use it in a real deployment.

`domain = api.example.com` in `[env.<env>]` is the API's own public name: the
nginx script serves it, and the deploy binds the port to 127.0.0.1 for it. It
is a bare host name. If the app is also given an `https` `server_base_url`,
that URL must name the same host, or setup refuses the config.

**3. Add whatever the server needs in its environment**, as
`<env>_EXTRA_ENV` entries. A value starting with `@` is read from `pass`;
anything else is a literal. Only variable *names* are written to disk.

The `@` is also the routing rule. A literal is passed to the container as an
environment variable. A `pass`-sourced value is mounted as a **Docker secret** —
a tmpfs file at `/run/secrets/<lowercased name>` — so it appears in neither
`docker inspect`, `/proc/<pid>/environ`, nor the compose config dump, all of
which are readable by anyone in the `docker` group. The application picks these
up by pointing `pydantic-settings` at `secrets_dir="/run/secrets"`, which
matches a file to a settings field by name.

The same applies to the values this tooling supplies itself: the database URL,
the secret key, the bootstrap password and the postgres password are all
mounted rather than exported. Postgres reads its own via `POSTGRES_PASSWORD_FILE`.
Where a secret file is absent the environment is still honoured, so a
deployment can move one value at a time.

```bash
_IDENTITY_ENV=(
    "CLUB_NAME=Example Club"
    "API_BASE_URL=https://api.example.com"
)
_PROD_SECRETS=("ENCRYPTION_KEY=@secrets/myproduct/prod/encryption_key")

prod_EXTRA_ENV=("${_IDENTITY_ENV[@]}" "${_PROD_SECRETS[@]}")
```

**4. Optionally override nginx tuning** — read by `setup-nginx.sh` and
`audit-security.sh` (both via `--conf`; `setup-nginx-conf.sh` passes it), taking
precedence over `security.conf`:

```bash
NGINX_CLIENT_MAX_BODY_SIZE="60M"     # set from [server] max_upload_mb in a product config
NGINX_AUTH_PATH="/v1/auth/"          # where the auth limit applies
NGINX_API_PATH="/v1/"                # where the api limit applies
NGINX_PUBLIC_WRITE_PATH="/v1/public/contact"     # optional; exact match, 429
NGINX_RATE_PUBLIC_WRITE="3r/m"
NGINX_PUBLIC_WRITE_BURST=5
NGINX_HSTS_MAX_AGE=31536000          # HSTS on HTTPS: one year
```

The paths must be ones the app serves. nginx forwards the path unchanged, so
the defaults (`/api/v1/auth/`, `/api/`) only help an app that serves under
`/api/`; for any other app they never match, and every request quietly gets the
general limit. Check what was generated, without root and without changing
anything:

```bash
./setup-nginx.sh --domain api.example.com --port 9001 --conf <conf-file> --dry-run
```

**5. Have the installer fetch this repo and write the deployment justfile.**
It exports this deployment's paths and imports the generic recipes, so `just`
runs from the deployment directory with nothing in between:

```bash
git clone "$HOSTING_SCRIPTS_URL" "$DIR/server_hosting_scripts"
git -C "$DIR/server_hosting_scripts" checkout "$HOSTING_SCRIPTS_REF"

cat > "$DIR/justfile" <<EOF
export CONF := justfile_directory() / "<conf-name>.conf"
export BACKUP_DIR := justfile_directory() / "backup"

import 'server_hosting_scripts/justfile'
EOF
```

Export rather than declare: `just` rejects a variable defined in both the
importing and the imported file.

Clone then checkout — `git clone --branch` rejects a raw commit, so pinning
would fail.

**6. Copy `project_README_template.md`** into the product's folder as its
README and replace the placeholders. Keep the prose — every product's README
should differ only in its values table, so a reader can move between products
without re-reading, and so one product's instructions cannot be corrected while
another's rot.

**7. Required secrets in `pass`**, under `$PASS_PREFIX`:

```
github-token                          (private server repos only)
<env>/bootstrap-password
<env>/postgres-password
<env>/secret-key
```

Missing ones are listed by name on the first deploy.

---

## Optional sections of a product config

A product config with none of these deploys exactly as before: one server,
PostgreSQL beside it, the shared base0 image. `tests/render_check.sh` holds
that line. Each section adds one capability, and any section the installer does
not know stops the install by name.

**`[server_env]`, `[server_env.<env>]`** — settings passed to the server as
they are, for every environment or for one. Every key goes through, upper-cased;
an `@pass/path` value becomes a mounted secret, as everywhere else.

```ini
[server_env]
learning_language = mar
api_key           = @myproduct/api-key

[server_env.dev]
log_level = debug
```

**`git_token`** (in `[env.<env>]`) — the pass entry of the token that clones a
private repository, on any git host: `VERSION` is read with a shallow
`git fetch`, and the token reaches git through an askpass helper, never a URL
or a command line. `github_token` is the older name and still read; set one, not
both. `git_url` must be `https://` (or `http://`): the image is built by cloning
over http.

**`[server]`** — how the server runs. Its keys are the ones
[native_deploy](https://github.com/cloudonlanapps/native_deploy) reads from a
section of the same name, so one service is described the same way to both.

- `database_url` — where the server's database is; in `[env.<env>]` for one
  environment. Every environment names the same kind.
  - `sqlite:///<data>/db/server.db` — a file in the server's data directory
    (or under `<shared>/`, with `shared = rw`). No database container.
  - `postgresql+asyncpg://user@host:5432/name`, or `@<pass entry>` holding the
    URL — a database on the network, used as it is. A URL with a password in
    it is refused: keep it in pass.
  - Left out: a PostgreSQL container beside the server, as always.

  For the first two there is no `postgres_password`, and `secret_key` and
  `bootstrap_password` are needed only if the server signs tokens or seeds an
  admin; name them in `[env.<env>]` if it does. The server's data directory is
  mounted whole at `/data` (`DATA_DIR=/data`). `just reset` and
  `just restore-backup` handle the PostgreSQL container only.
- `max_upload_mb = 50` — the largest upload the server takes, in MB: given to
  the server as `MAX_VIDEO_UPLOAD_SIZE_MB` and to nginx as its body limit (5 MB
  above, for the request's envelope), so the two cannot disagree. A product
  setting, never asked at deploy time. Left out, the server gets no such
  setting and nginx keeps its default.
- `extras = a, b` — uv extras installed in the image (`uv sync --extra a
  --extra b`).
- `app`, `migrate`, `bootstrap`, `setup` — what the server container runs:
  `uvicorn <app>` (default `<package>_server.main:app`), the migration command
  (default `alembic upgrade head`), the bootstrap command, given the bootstrap
  password (default `<package>_bootstrap`; `none` skips it), and a shell command
  run before them all (default none).

**`[service.<name>]`** — a service beside the server: a published image (a
message broker), or the server's own image (a worker).

- `image = eclipse-mosquitto:2` — a published image, pulled and run as it is,
  with its own settings and nothing of the server's. Without it, the service
  runs on the server's image with the server's settings, secrets and mounts,
  and `command` is required.
- `command` — what it runs.
- `start = before | after` (default `after`). `before`: the server waits for
  it, healthy if it has a health check, running if not; a broker the server
  connects to at startup. `after`: it waits for the server to be healthy, so
  for the migrations; a worker.
- `health = <shell command>` — succeeds once the service is ready.
- `mounts = ./broker:/mosquitto/config:ro` — on a published image, what it is
  given from the host, in `[mounts]`' form, space-separated. A service on the
  server's image has the server's `[mounts]`.
- `port = 1883` — the port it listens on inside its container, published on a
  host port of each environment's own: `port.<name>` in every `[env.<env>]`,
  asked at setup beside the server's port. It listens on every interface,
  in prod as in dev: nginx may front the server's HTTP, and nothing fronts this.
  Such a service runs once (one replica). In `[server_env]` values,
  `<port.<name>>` is that environment's host port, so the server can tell
  its callers where the service is.
- `replicas` (default 1); `gpu = true` gives the service the host's GPU (an
  NVIDIA device reservation). A host runs one GPU service: such a service has
  one replica, a product has one, and a deploy stops while another
  deployment's GPU service runs.

Every other key is a setting for that service alone, upper-cased. A service
takes no secrets of its own. Within the deployment the services reach each
other by service name: the server is `server`, a broker `[service.broker]` is
`broker`. Other deployments on the shared network use the container's name
(below).

```ini
[server_env]
mqtt_url         = mqtt://broker:1883
mqtt_public_port = <port.broker>

[service.broker]
image   = eclipse-mosquitto:2
command = mosquitto -c /mosquitto/config/mosquitto.conf
mounts  = ./broker:/mosquitto/config:ro
start   = before
health  = mosquitto_sub -t health -E
port    = 1883

[service.worker-ocr]
command      = compute-worker
replicas     = 2
worker_tasks = ocr_tesseract,script_detect
compute_url  = <server_url>

[env.dev]
ref         = main
port        = 8041
port.broker = 8042
```

- `shared = ro | rw` — mount the directory every deployment on this host
  shares (`~/.local/share/server_hosting_shared`, one per machine as
  native_deploy has it) at `/shared`. It is how one deployment hands another a
  file, such as a public key: `rw` for the one that writes it, `ro` for those
  that read it. One host-wide directory: a deployment publishes under a path
  of its own, such as `<shared>/auth/dev/`, and the config of each reader
  names the one it means.

- `network = own | shared` (default `own`) — `shared` also joins the network
  every deployment on the host shares (`server_hosting`, created by the first
  deploy that needs it). There each container is reached by its name, which
  is its environment's own, so every environment of every product runs side
  by side and a caller names the one it means:
  - the server: `<company_id>_<project>_server_<env>`;
  - a service: `<company_id>_<project>_<service>_<env>` (one with replicas has
    no single name);
  - without `company_id`, `<project>-<branch>-server` and
    `<project>-<branch>-<service>` (`<project>-dev-...` for dev).

  So an rl_server's dev environment calls a compute's dev one at
  `http://acme_compute_server_dev:8000`, and its broker at
  `mqtt://acme_compute_mqtt_dev:1883`; port 8000 is the server's inside the
  container, whatever the environment publishes.

**`[mounts]`** — host directories mounted into the server and every service on
its image:
`<label> = <host path>:<container path>[:ro]`. The host path starts at `/`,
`~`, or `./` for a directory beside the product config; a deploy stops if it
is missing rather than let docker create it empty.

```ini
[mounts]
models  = /srv/models:/models:ro
```

Placeholders, in `[server]` commands, `[server_env]` values and service
settings: `<data>` is the server's data directory (`/data`), `<shared>` the
shared directory (`/shared`), `<server_url>` the server as the services reach
it (`http://server:8000`), and in `[server_env]` values `<port.<service>>` the
host port of a service that publishes one, in each environment.

**System tools** are not in the product config. They belong to the server's
code, so they are in the server repo, in `sys_tools.lock` at its root (see
*The image* below). `[image]` is refused.

## Commands once deployed

Run `just` from the deployment directory. `<env>` is any name in `ENVS`.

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
- **Store.** `~/.local/share/server_hosting_packs/<id>/`.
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

- **Folder.** `~/.local/share/<company_id>_<project>/`, shared by every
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

Reads `backup/` in the deployment directory and nothing else — it never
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
sudo ./setup-nginx-conf.sh <conf-file> <env>           # resolves domain + port
sudo ./setup-security.sh --domain <domain>:<port>      # ufw, fail2ban, rate limits
sudo ./audit-security.sh --domain <domain>:<port>      # check without changing
```

`setup-security.sh` only adds: it sets ufw's default policies and allows
`UFW_ALLOWED_PORTS`, and leaves every other rule as it is, so a host that also
runs a VPN or NTP keeps their rules. `audit-security.sh` lists those as not
managed here. It refuses to enable ufw if the SSH session's own port is not
allowed.

`setup-nginx-conf.sh` takes the same `(conf, env)` pair as `deploy-conf.sh` and
the rest: it reads the environment's port and its API domain (`domain` in
`[env.<env>]`) from the conf, confirms them, and calls `setup-nginx.sh`.
Call that one directly only if you are configuring a domain the conf does not
name.
