# Database initialization

MoonHub uses [PostgreSQL 16 or later](postgres/README.md) with ICU and
schema **81**. On first startup Web installs `postgres/schema.sql` and
`postgres/objects.sql` and records the version in one transaction under the
application write lock. Package both files with the server.

Web checks the schema version and [reserved namespaces](../docs/api.md#reserved-namespace-recovery)
on startup. SSH, Git hooks and management commands require the same schema.
For an existing deployment, verify that `SELECT version FROM moonhub_schema`
returns one row with value `81`. If the version differs, stop and check the
database configuration and release. Never edit the version to bypass this check.

Keep PostgreSQL backups consistent with the repositories, storage and
application images. See [recovery](../deploy/README.md#standard-restores).
