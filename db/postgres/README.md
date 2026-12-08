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

For Docker, put the JSON in `postgres.json` in a host directory and its
optional trust root in `root.crt`. Export `MOONHUB_POSTGRES_CONFIG_DIR` and
add `-f deploy/compose.postgres.yaml` to the project's Compose files.
`deploy/deploy.sh` includes this overlay when the directory is configured.
Ship the new release on the existing backend first, then perform the data
cutover manually. Starting the Web process on an empty PostgreSQL database
sets up schema 68 and its triggers.

The initial PostgreSQL backend preserves existing read-modify-write ordering
with a transaction-scoped advisory lock shared by MoonHub and the deployment
commands. SQLite remains available while preparing the cutover. PostgreSQL
support requires a separate database backup and restore procedure in addition
to the Docker data volume. Production should remain on SQLite until the
dataset and recovery procedure have been rehearsed.

Run the PostgreSQL integration checks with `bash scripts/postgres-backend-test.sh`.
