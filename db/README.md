# Database initialization

MoonHub uses [PostgreSQL 16 or later](postgres/README.md) with ICU and schema
**87**. Package the entire `db/postgres` directory with the server. From the
checkout root run `moon run moonhub_server -- migrate --db /path/to/postgres.json`
or set `MOONHUB_POSTGRES_CONFIG` and omit `--db`. In the runtime image the
command is `moonhub migrate`.

Stop all writers before running the command. On an empty database, it takes
the initialization lock, installs `schema.sql`, `time.sql` and `objects.sql`,
and records version 87 in one transaction. It can upgrade 84, 85 or 86, or verify 87.
All other versions are rejected. Web, SSH and ordinary commands require 87.

For any upgrade, drain jobs and back up the database, volumes and images
together before migration. Schemas 84 and 85 first receive the ownership changes
below. All paths then add the nullable `merge_request.merged_by_user_id`
foreign key and backfill under the same lock and transaction. The migration
reports attributed and unknown counts. It requires one merged activity with
an existing actor and the exact valid merged SHA. Conflicting successful jobs
leave attribution unknown. Disabled accounts retain their history. Any failure
before commit rolls back the entire upgrade. After commit, retry with a schema
87 image or restore the complete pre-upgrade recovery point.

Before upgrading 84 or 85, run [the read-only preflight](postgres/preflight-85-to-86.sql)
against the configured schema. Both counts must be zero. Investigate missing
parents and mismatched ownership before retrying. The migration never deletes
or repairs these rows. Pause claims, drain active jobs, stop writers and back
up PostgreSQL, Web and SSH volumes and images at one recovery point.
Under the initialization lock the command repeats preflight and updates the
runner routing view on schema 84. It installs and validates composite foreign
keys for job outputs and latest releases, drops
the old foreign keys and redundant pipeline_run_repository index, and updates
the version atomically. Allow space for two new unique indexes.

After migration, verify version 87, the runner routing view, both validated
composite foreign keys and the absence of `pipeline_run_repository`. Check service health before resuming
claims. [Webhook attempt statistics](postgres/webhook-attempt-stats.sql)
can identify historical unfinished attempts whose end times are unknown.

The command checks [reserved namespaces](../docs/api.md#reserved-namespace-recovery)
after commit and exits without starting workers or creating a root invitation.
Web also checks the schema on startup. If verification fails, keep writers
stopped, check the database configuration and server version, and resolve
the error before retrying. For restores, use the [matching database backup,
volumes and images](../deploy/README.md#standard-restores).
