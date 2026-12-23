# Database initialization

MoonHub uses [PostgreSQL 16 or later](postgres/README.md) with ICU and schema
**84**. Package the entire `db/postgres` directory with the server. From the
checkout root run `moon run moonhub_server -- migrate --db /path/to/postgres.json`
or set `MOONHUB_POSTGRES_CONFIG` and omit `--db`. In the runtime image the
command is `moonhub migrate`.

With all writers stopped, the command installs `schema.sql`, `time.sql` and
`objects.sql` on an empty database, upgrades 83 or verifies 84. Installation
and migration take the same initialization lock and write the version last
in one transaction. The command checks reserved namespaces after commit and
exits without starting workers, listening for requests or creating the root
invitation. Web checks the schema on startup and refuses an empty or outdated
database.

## Upgrading from 83

Drain active tasks and stop all writers, including SSH, hooks and workers.
Capture a consistent database and filesystem backup with the matching images.
Run the candidate image's `moonhub migrate` once. It applies
`migrate-83-to-84.sql` and checks [reserved namespaces](../docs/api.md#reserved-namespace-recovery).
Verify that `SELECT version FROM moonhub_schema` returns exactly one row
containing 84 before starting matching Web, SSH and workers. Never mix
versions of writers. Earlier versions must first reach 83 using matching old
releases.

The counters start at the maximum surviving number in each scope. Previously
deleted high numbers cannot be reconstructed. After upgrade, deleting a
record leaves its committed number allocated for the life of its scope.
Rollback of a transaction also rolls back the allocation.

A rolled-back upgrade leaves version 83 intact. If the command times out,
loses its connection or fails verification after commit, keep writers stopped
and check the version before retrying. Resolve the cause and repeat
`moonhub migrate` before starting Web. To roll back after commit, stop writers and restore
the schema 83 backup, volumes and application together. See
[recovery](../deploy/README.md#standard-restores).
