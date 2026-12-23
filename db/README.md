# Database initialization

MoonHub uses [PostgreSQL 16 or later](postgres/README.md) with ICU and schema
**84**. Package the entire `db/postgres` directory with the server. Web installs
`schema.sql`, `time.sql` and `objects.sql` on an empty database. Installation
and migration use the same schema initialization lock and write the version
last in one transaction.

## Upgrading from 83

Drain active tasks and stop all writers, including SSH, hooks and workers.
Capture a consistent database and filesystem backup with the matching images.
Start the new Web service alone. It applies `migrate-83-to-84.sql` and checks
[reserved namespaces](../docs/api.md#reserved-namespace-recovery). Verify that
`SELECT version FROM moonhub_schema` returns exactly one row containing 84
before starting matching SSH, workers and management commands. Never mix
versions of writers. Earlier versions must first reach 83 using matching old
releases.

The counters start at the maximum surviving number in each scope. Previously
deleted high numbers cannot be reconstructed. After upgrade, deleting a
record leaves its committed number allocated for the life of its scope.
Rollback of a transaction also rolls back the allocation.

A failed upgrade transaction leaves version 83 intact. Resolve the cause
before restarting Web. To roll back after commit, stop writers and restore
the schema 83 backup, volumes and application together. See
[recovery](../deploy/README.md#standard-restores).
