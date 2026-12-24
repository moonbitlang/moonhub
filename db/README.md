# Database initialization

MoonHub uses [PostgreSQL 16 or later](postgres/README.md) with ICU and schema
**85**. Package the entire `db/postgres` directory with the server. From the
checkout root run `moon run moonhub_server -- migrate --db /path/to/postgres.json`
or set `MOONHUB_POSTGRES_CONFIG` and omit `--db`. In the runtime image the
command is `moonhub migrate`.

Stop all writers before running the command. On an empty database, it takes
the initialization lock, installs `schema.sql`, `time.sql` and `objects.sql`,
and records version 85 in one transaction. On an existing database it requires
schema 85 and leaves the data intact. It rejects other versions.

The command checks [reserved namespaces](../docs/api.md#reserved-namespace-recovery)
after commit and exits without starting workers or creating a root invitation.
Web also checks the schema on startup. If verification fails, keep writers
stopped, check the database configuration and server version, and resolve
the error before retrying. For restores, use the [matching database backup,
volumes and images](../deploy/README.md#standard-restores).
