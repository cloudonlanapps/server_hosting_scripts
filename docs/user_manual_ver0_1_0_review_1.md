# Review 1 of user_manual.conf, version 0.1.0

Reviewed: 2026-12-09. Line numbers refer to `docs/user_manual.conf` at version 0.1.0.

The file is consistent for the most part. Below are the real contradictions first, then what is missing.

## Conflicts

1. **`server_base_url` check vs. "not checked" (line 202 vs. 280).** `domain` says an https `server_base_url` in `[server_env.prod]` must name the same host. But `[server_env]` says the deploy "does not check these keys or values". Either the deploy checks this one key, or line 202 is only advice. Also, it names `[server_env.prod]` only, but the same value could come from plain `[server_env]`.
2. **Placeholder refusal vs. `<data>` (line 27 vs. 83).** Step 2 says setup refuses the file while any `<...>` placeholder is left. But `<data>` is a placeholder you're meant to keep, for example in `db_url = sqlite:///<data>/db/auth.db`. Say that `<data>` doesn't count.
3. **Worker keys look optional but must be required (lines 305–308).** The reading rules say `#` with no value means "optional, no default", which is how `ids =` and `command =` are written. A `[worker.<name>]` can't work without them. The section is commented out, so the file should say which keys are required inside it.
4. **"Only `[server_env]` and `[worker_env]` take keys of your choosing" (line 64).** That's not true as written. `mount.<label>` and `dep.<name>.*` in `[product]` and `[env.*]` are also names you choose, and so are the `.<env>` variants.
5. **Mounts go to "the server and every worker" (line 148).** That's not true for `mount.db` with a PostgreSQL container, which goes into the postgres container (line 160).
6. **Waiting for the database (line 378 vs. 396).** `_migrate` runs "once the database is reachable", but the start order waits for the database only with a PostgreSQL container. With an external `db_url`, nothing makes sure the database is reachable first.
7. **`PRODUCT_NAME` is read "on main" (line 366).** prod and beta deploy their own branch, and dev any ref. What happens if the repo has no `main`, or `PRODUCT_NAME` differs on the deployed branch?
8. **`websites` in dev (line 266 vs. 428).** `[env.dev]` says `websites` "is not needed", but History lists `websites` for all three environments. Is it refused, ignored or allowed in dev?
9. **Smaller inconsistencies:**
   - **`[tooling] ref`:** line 19 says it "should" be a commit, but line 102 calls it "the commit". Is a branch refused or just discouraged?
   - **`url` in `[tooling]`:** it's required (no `#`) but has no placeholder to replace. The reading rules don't cover that case.
   - **`secret_key` example:** it points at `…/prod/…` but sits in the product-wide `[server_env]`, so every environment would get the prod secret. It belongs in `[server_env.prod]`.

## Missing info

### Names and collisions

- There are no character rules for `company_id`, worker ids, `<name>` or dep names. The example `ocr-1` uses `-`, which `project` doesn't allow.
- Nothing stops a worker id or dep name from being `server` or `postgres`. That would clash with container names and with `SERVER_URL=http://server:8000`.
- It doesn't say what happens if a `[server_env]` key matches a variable the deploy sets itself (`ENVIRONMENT`, `DATA_DIR`, `WORKER_ID`, `POSTGRES_USER`…).
- It doesn't say what happens if a secret key matches `database_url`, `bootstrap_password` or `postgres_password`.
- The `/run/secrets/<key>` file name could be lowercase (as written) or upper-cased (as the variable is). It should say which.

### Database

- External postgres: `db_url` must not contain a password, and only the PostgreSQL container gets `postgres_password`. So how does the app log in to an external database other than by putting the whole URL in pass?
- The values of `POSTGRES_DB` and `POSTGRES_USER`, and the URL the app gets for the PostgreSQL container (its host name), aren't given.
- `mount.db` with postgres and a `db_url`: is it refused or ignored?

### Mounts

- The forbidden container paths should probably also include `/data`, `/data/*` and `/srv/packs`.
- It doesn't say whether `:ro` is allowed on the reserved labels.

### Server env inheritance

- `[worker_env]` says an empty value means "not passed". It doesn't say whether an empty value in `[server_env.<env>]` removes a product-wide key.

### Dependencies

- Where does a `dep.<name>.compose` service keep its data?
- Does the server wait for the dep to be healthy, or only for it to start?

### nginx and TLS

- The format of the `nginx` file isn't described.
- Who runs the nginx scripts, and when?
- How are TLS certificates obtained?

### CORS

- `websites` can only produce `https://<domain>`. There's no way to allow an http origin or a non-default port (for example a beta frontend on `:3000`).

### Workers

- There's no way to have different workers per environment (fewer workers in dev, say). The file should say it isn't supported.
- `[worker_env.<name>]` for a worker that doesn't exist: is it an error?

### Operations

- No prerequisites are listed: docker, `just`, `pass`, git, curl.
- No `just` commands besides `deploy` and `cleanup`: logs, stop, removing an environment, backup.
- It doesn't say whether port clashes between environments or products on a host are checked.
- The redeploy step isn't spelled out: does `just deploy prod` pull the branch's latest commit?
- The build folder (`<config folder>/builds/<name>/`) isn't in "What the tooling keeps on a host". Host venvs sit outside `server_hosting/`, unlike the other tooling folders.
- What `VERSION` is used for isn't explained.
- `sys_tools.lock` doesn't say whether the image build installs the packages or only the server checks them.

### Security

- `git_url` allows `http://` together with `git_token`, which sends the token unencrypted. That deserves a warning.

## Open decisions

To settle before a 0.1.1:

- Is `server_base_url` checked by the deploy or not? (Conflict 1)
- How does the app authenticate to an external PostgreSQL? (Database)
