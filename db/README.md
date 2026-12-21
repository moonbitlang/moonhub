# Database initialization

MoonHub uses [PostgreSQL 16 or later](postgres/README.md) with ICU and
schema **83**. Package the entire `db/postgres` directory with the server.
On first startup Web installs `schema.sql`, `time.sql` and `objects.sql` in
order and records version 83 in the same transaction.

## Upgrading from 82

Web automatically upgrades schema 82 under the application write lock. It
replaces the provider-name unique constraint with a partial unique index that
keeps names unique among active providers and allows revoked historical
providers to share a name with a replacement. The version changes last. The
upgrade is transactional. After a successful upgrade, rolling back to an older
binary requires restoring the matching pre-upgrade database backup.

## Upgrading from 81

Before switching images, stop writers and take a PostgreSQL backup consistent
with the repositories, storage and application images. Web automatically
upgrades schema 81 under the application write lock. It applies `time.sql`
to replace 61 column defaults and 12 trigger functions in place, then runs
`migrate-81-to-82.sql` to drop the four legacy function signatures, followed by
`migrate-82-to-83.sql`. Stored UTC text and trigger bindings are preserved. The
version changes last.
Unexpected dependencies roll back the transaction. Resolve them before
restarting Web. After a successful upgrade, rolling back to an older binary
requires the matching pre-upgrade database backup.
See [recovery](../deploy/README.md#standard-restores).

Web checks the schema version and [reserved namespaces](../docs/api.md#reserved-namespace-recovery)
on startup. Start Web before SSH, Git hooks and management commands, which
require version 83. Verify that `SELECT version FROM moonhub_schema` returns
one row with value `83` after startup. Never edit the version to bypass this check.
