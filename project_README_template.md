# Deploy the <Product Name> server

<!--
  Template for a product's deploy README. Copy it beside the product's config,
  then replace every placeholder:

    <name>           the config's name: <name>.conf, and builds/<name>/
    <project>        [product] project
    <Product Name>   the server repo's PRODUCT_NAME
    <pass-prefix>    where this product's secrets live in pass
    <server-repo>    org/repo of the application this deploys
    <prod-port> <beta-port> <dev-port>
    <domains>        the [env.<env>] domain of each environment that has one

  Keep the prose as it is. Every product's README should differ only in the
  values table. Identical wording lets a reader move between products without
  re-reading, and stops one product's instructions being corrected while
  another's rot.
-->

| | |
|---|---|
| Product config | `<name>.conf` (format: `docs/user_manual.conf` in server_hosting_scripts) |
| Build folder | `builds/<name>/`, beside the config |
| Secrets in `pass` | `<pass-prefix>` |
| Ports | prod `<prod-port>` · beta `<beta-port>` · dev `<dev-port>` |
| Domains | <domains> |

Run everything on the target machine, as the user who owns the `pass` store.
Not over a non-interactive SSH command: gpg cannot ask for the passphrase
without a terminal.

## 1. Check the secrets exist

```bash
pass ls <pass-prefix>
```

Every value in `<name>.conf` that starts with `@` is a `pass` entry. The git
token needs read access to `<server-repo>`, nothing more. Anything missing is
listed by name on the first deploy.

## 2. Set up

From the folder that holds `<name>.conf`, with `<commit>` the `[tooling] ref`
in it:

```bash
curl -fsSL https://raw.githubusercontent.com/cloudonlanapps/server_hosting_scripts/<commit>/deploy_server.sh | bash -s -- <name>.conf
```

It checks the config, asks which environments this host serves and the port
for each, and writes `builds/<name>/`. It offers to deploy each environment
when it finishes. Running it again is safe: the answers are kept as the
defaults. To change a setting, change `<name>.conf` and run it again. The
files in `builds/<name>/` are rewritten, never edited by hand.

## 3. Deploy an environment

```bash
cd builds/<name>
just deploy dev          # or beta, or prod
```

## 4. Configure nginx: environments with a domain only, once

```bash
cd builds/<name>
sudo server_hosting_scripts/setup-nginx-conf.sh ../../<name>.conf prod
```

Generates the vhost and requests a certificate. An environment without a
domain gets no nginx. There is no re-install: certbot rewrites the vhost in
place, so a second run would drop a live site to plain HTTP.

## Day-to-day: `just`

Run from `builds/<name>`. `<env>` is `prod`, `beta` or `dev`.

```bash
just --list                # every recipe
just deploy <env>          # rebuild the image and restart
just restart <env>         # restart without rebuilding
just stop <env>            # stop the stack
just reset <env>           # DESTRUCTIVE: empty the database, clear uploads and static
just backup-pass           # back up the pass store and its GPG key material
```

## Restore a backup

Restore reads `builds/<name>/backup/` and nothing else. It never contacts a
backup host, so it needs no credentials for one. Copying an archive across is
a separate job.

```
backup/<project>-<stamp>.tar.gz    database archive
backup/files/static/               static content
backup/files/uploads/              uploaded media
```

```bash
cd builds/<name>
just restore-list                  # what is available locally
just restore-dry <env>             # resolve everything, touch nothing
just restore-backup <env>          # newest archive
just restore-backup <env> <stamp>  # a specific one
```

Restore refuses when the archive's schema revision does not match the running
code. Deploy the matching code rather than overriding.

Restored `uploads/` is ciphertext under the **source** environment's key. To
load one environment's data into another, the target's `encryption_key` in
`pass` must be a copy of the source's, or the media will not decrypt.
