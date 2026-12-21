# Database initialization and upgrades

MoonHub requires [PostgreSQL 16 or later](postgres/README.md). The current
schema is **80**. Web runs `database.initialize_db` before becoming healthy.
On an empty database it installs the functions, tables, constraints, triggers
and merge queue definitions under `db/postgres/`. The version row in
`moonhub_schema` commits in the same transaction. An existing database at
version 68 through 79 receives only the missing migrations. Other versions
are rejected. SSH, Git hooks and management commands require the current
schema. Keep the SQL assets with the matching server executable.

## Upgrading to 80

Migration 080 drops `session.last_seen_at`, `merge_request.reviews_poll_after`,
`email_outbox.payload`, `repository.display_name` and `repository.git_path`.
Check external queries and export any values you need before upgrading.
Session lookups no longer write an activity timestamp.

For versions before 79, also read the [offline cutover and recovery procedure](../docs/schema-79.md).
Migration 079 isolates pre-V10 runs, expires their credentials and retires
old concurrency reservations and merge checks while retaining historical rows.

1. Drain active jobs and stop all old Web, SSH, Git hook and worker processes.
   Take a full backup. Capture a separate, consistent PostgreSQL recovery
   point alongside the repositories, file stores and deployment state.
2. Start the new Web service. Wait for it to become healthy and verify that
   `SELECT version FROM moonhub_schema` returns 80. Start the matching SSH
   and worker services. Never mix versions during this upgrade.
3. To roll back, stop the services and restore the pre-upgrade database, data
   and matching application images. See [recovery](../deploy/README.md#standard-restores).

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

## Earlier supported upgrades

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
