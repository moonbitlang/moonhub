# PostgreSQL backend

MoonHub selects PostgreSQL when `MOONHUB_POSTGRES_CONFIG` points to this JSON
configuration. The Web process, SSH authentication, Git hooks, and operator
commands use the same configuration.

```json
{
  "host": "postgres.internal.example",
  "port": 5432,
  "user": "moonhub",
  "database": "moonhub",
  "password": "replace-with-the-database-password",
  "root_certificate": "/run/moonhub/postgres-root.crt"
}
```

Use PostgreSQL 16 or later with ICU enabled and a database dedicated to MoonHub.
Store the configuration with the same access controls used for other MoonHub
secrets. The optional `root_certificate` selects a private trust root. TLS and
hostname verification are enabled by default. For a disposable loopback server,
the JSON can include `"tls": false`.

For Docker, put the JSON in `postgres.json` in a private host directory and its
optional trust root in `root.crt`. Export `MOONHUB_POSTGRES_CONFIG_DIR` pointing
to this directory. In the JSON, set `root_certificate` to
`/run/moonhub/postgres-root.crt` when using that file.

## Upgrade and recovery

Follow the [schema 77 upgrade procedure](../README.md) before starting Web.
Write transactions use a transaction-scoped advisory lock shared by MoonHub
and deployment commands. Read-only snapshots skip that lock. The pool needs
a spare connection to serve reads while a write is in progress.

A Docker volume backup alone cannot restore the application. Take a PostgreSQL
backup at the same recovery point as the Web and SSH volumes. Restore it into
a database dedicated to the recovered instance before restoring the volumes.
Pass `--postgres-config-dir /private/path/to/restored-postgres` to the restore
command with the file layout above. Rehearse with an isolated copy to prevent
workers sending mail or webhooks, contacting mirrors or accepting production
traffic.

## Tests

Set `MOONHUB_TEST_POSTGRES_CONFIG` to the absolute path of a separate test
configuration using the same JSON format. Use a disposable database where the
role can create schemas. Fixtures create unique schemas and remove them at
teardown. Never point the test configuration at a production database.

Build browser assets and install Node dependencies before the tests.

```sh
npm ci --prefix deploy
npm ci --prefix js
npm run build --prefix js
moon -C moonhub_server build --strip . cmd/moonhub-diff-worker
export MOONHUB_TEST_POSTGRES_CONFIG=/absolute/path/to/test-postgres.json
bash scripts/postgres-backend-test.sh
node scripts/test-module.cjs moonhub_server
```

Without a test configuration, the focused backend script starts a temporary
Docker container. Set `MOONHUB_TEST_POSTGRES_VERSION` to choose a different
PostgreSQL major version for that container. The full native suite, standalone
browser fixtures and deployment regression tests require a test configuration.
