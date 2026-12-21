# Database initialization and upgrades

MoonHub requires [PostgreSQL 16 or later](postgres/README.md). The current
schema is **81**. Web initializes an empty database using
`db/postgres/schema.sql` and upgrades schema 80 using `081_native.sql`.
Both paths install `objects.sql` and record the version in the same locked
transaction. Reopening schema 81 checks the namespace policy. SSH, Git hooks
and management commands require the current schema. Keep these three SQL
assets with the matching server executable.

## Upgrading to 81

Use the schema 80 release first for any older installation. Migration 081
checks and converts 38 flags to BOOLEAN. The approval count and three-state
attachment readiness remain BIGINT. JSON documents stay in text columns,
with native JSON checks and expressions. UTC time representations and
case-insensitive ICU collation remain unchanged.

Several tables and indexes may be rewritten. Measure elapsed time and peak
disk usage on a production-sized copy before scheduling downtime. Check the
migration budget against that measurement. The transaction includes the
write lock, validation, rewrites, index creation and statistics refresh.
It analyzes the converted columns on 26 tables, including a full analysis
of `merge_discussion` for its expression index, before recording version 81.
Fresh databases and subsequent starts skip that refresh.

Set `MOONHUB_POSTGRES_CONFIG` to the PostgreSQL JSON file and run
`moonhub_server --migrate-only` from the installation directory. It uses
one connection and requires no repository, assets, root password or worker.
Web startup retains the same automatic initialization for manual use.
`MOONHUB_MIGRATION_TIMEOUT_SECONDS` defaults to 1800. Use a positive decimal
integer up to 2147483 so the driver can express the deadline in milliseconds.
Cancellation and rollback cleanup can take additional time.

Exit 0 means schema 81 passed verification. Exit 80 indicates a confirmed
rollback, even when the original version was unsupported. Exit 81 indicates
a commit followed by verification failure. Treat all other failures as
unknown. Never infer the database version from the exit code alone.

1. Drain active jobs and stop all old Web, SSH, Git hook and worker processes.
   Take a full backup. Capture a separate, consistent PostgreSQL recovery
   point alongside the repositories, file stores and deployment state.
2. Run the standalone migration and verify that
   `SELECT version FROM moonhub_schema` returns 81 on the intended database.
   Start Web and wait for it to become healthy. Start the matching SSH
   and worker services. Never mix versions during this upgrade.
3. To roll back, stop the services and restore the schema 80 backup, data
   and matching application images. See [recovery](../deploy/README.md#standard-restores).

## Historical migrations

The following notes apply to earlier releases. The original SQL files remain
available for schema 80 test fixtures and historical reference.

Migration 080 drops `session.last_seen_at`, `merge_request.reviews_poll_after`,
`email_outbox.payload`, `repository.display_name` and `repository.git_path`.
Check external queries and export any values you need before upgrading.
Session lookups no longer write an activity timestamp.

For versions before 79, also read the [offline cutover and recovery procedure](../docs/schema-79.md).
Migration 079 isolates pre-V10 runs, expires their credentials and retires
old concurrency reservations and merge checks while retaining historical rows.

Migration 078 adds the shared pipeline reconciliation cursor and per-repository
schedule retry state. Existing schedule settings, poll positions, errors and
ticks are preserved. No failed minutes are inferred from historical errors.

Migration 077 drops `access_token.last_used_at`. Only the pre-upgrade backup
retains those timestamps. Existing personal and delegated credentials keep
their IDs, hashes, permissions, expiration, revocation state and repository
bindings. SSH and repository deploy keys still record their last use.
Authentication reads use repeatable-read snapshots. Mutations recheck the
credential inside their write transaction.

The upgrade also fixes the comparison of saved runner identities with the JSON
returned by PostgreSQL for expanded jobs. The release asset trigger now uses
the PostgreSQL clock to schedule garbage collection ten minutes after deletion.

## Earlier upgrades

| Schema | Change |
| --- | --- |
| 69 | Repository-scoped delegated access tokens |
| 70–71 | Step, attempt and run timing |
| 72 | Optional mirror branch selection. Existing mirrors retain full scope. |
| 73–74 | Pipeline queue and commit lookup indexes |
| 75 | Token permission sets with a fallback to the original permission |
| 76 | Branch merge queues, disabled on existing rules |

Index creation can block writes during startup. Rehearse upgrades on a
production-sized copy to estimate runtime and disk usage. Resolve
[reserved namespace conflicts](../docs/api.md#reserved-namespace-recovery)
before upgrading. The server checks these on every startup.
