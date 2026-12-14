# Database initialization and upgrades

`base.sql` is the complete schema 38 DDL. It replaces migrations 001–038,
including their final tables, columns, defaults, constraints, indexes, views and
triggers. Historical data backfills are no longer part of fresh initialization.
The minimum supported existing database version is 38. The current
`database_schema_version` is 76. Migrations 039–076 extend the baseline.

Web calls `database.initialize_db` before becoming healthy. A database at version
76 is accepted without replaying DDL or reading schema files. Versions 38–75
read and apply only their missing incremental migrations in version order.
Version 0 is initialized only when it contains no user-defined database objects,
including views. For an empty database, the initializer reads `base.sql` and
migrations 039–076, obtains a write reservation with `BEGIN IMMEDIATE`, rechecks
version and objects, then creates the baseline, applies the migrations and sets
`PRAGMA user_version=76` in the same transaction. Any failure rolls back DDL,
data and version. Existing database upgrades use the same write reservation and
atomic commit. Do not run `base.sql` directly against an existing database or
change `user_version` manually to bypass the checks.

Existing databases below version 38 are rejected, as are databases newer than
the program supports. For an older database or backup:

1. Restore the complete backup with its matching application images and data,
   following [deployment recovery](../deploy/README.md#standard-restores).
2. Back up the restored installation before upgrading. Use a historical release
   containing migrations 001–038, such as commit `5b57e73`, to bring the database
   to version 38. Use that release's checkout and deployment data together.
3. Confirm `PRAGMA user_version` returns 38 before switching to the current
   Web/SSH release. Preserve the complete backup for rollback.

The complete backup/restore workflow is unchanged. It preserves the database,
repositories, attachment bytes and deployment state together. Legacy identity-only
transfer tools are no longer supplied.

Keep schema 38 as the existing-database floor. Migrations 039–076 continue above
this baseline; future incremental migrations must extend the supported-version
logic in `database/schema.mbt`. Fresh databases must reach the same schema as
upgraded databases in one atomic initialization transaction.

Schema 040 adds repository releases, durable published-asset storage and cleanup, live job API grants, immutable run display titles and opt-in UTC schedule ticks. Migration 039 remains the compatibility step for historical artifact/cache locations.

Schema 041 adds durable repository and attachment file cleanup journals. Deleting
a repository saves its Git and mirror directories for cleanup in the deletion
transaction. Attachment cascades journal their file IDs through a trigger;
Actions artifacts, caches and Release files retain their existing journals.
The server retries cleanup with cross-process volume locks and rejects unsafe
paths. Missing files count as cleaned. The repository name stays reserved until
its old Git directory is removed; mirror and attachment tasks use immutable IDs
so they cannot remove files belonging to a later repository with the same name.

Schema 042 adds `pipeline_worker.isolation_revision`, defaulting to zero. The
outside controller must acknowledge the current configuration revision after
disabling EC2 metadata before a privileged single-use worker can claim a job.

Schema 043 adds administrator-managed Linux provider environments, controller
capability fencing and immutable per-job environment snapshots. The shared
matching view keeps queue counts, diagnostics and claims consistent. Existing
providers retain single-image behavior until environments are explicitly saved.

Schema 044 adds the repository transfer journal and reserves destination names
against concurrent repository creation until each transfer commits or rolls back.

Schema 045 extends the durable Actions trigger queue for stable Release
publication. Existing Releases and push events are not replayed.

Schema 048 adds routing for disposable macOS ASG workers.

Schema 049 adds runner groups and repository grants. Existing providers retain
their current scope; groups grant no access until explicitly configured.

Schema 059 assigns retained runs a per-workflow run number, shared by all
attempts of the same run, and reserves future numbers transactionally.

Schema 060 adds the `ssh` access token permission for account SSH key
management and preserves existing tokens and their IDs.

Migration 065 adds `merge_viewed_file`, keyed by user, pull request and immutable
file identity (both paths, modes and blobs). Repeating a mark is idempotent;
removing a mark deletes it. User and pull-request deletion cascade to progress.
The schema 38 baseline is unchanged. Fresh initialization and incremental
upgrades execute the same migration within the schema transaction.

Schema 068 preserves current provider-environment IDs and explicit order, stores
immutable historical definitions (outside the eight-current-profile limit), and
adds version 2 worker readiness acknowledgements. Historical execution requires a
saved job environment and current authorization. Deleting the current identity
cascades its history; job snapshots remain immutable. See [managed DinD
deployment](../deploy/production.md) for explicit image ownership and recovery.

Schema 070 records nullable server-owned step start and finish times and attempt
finish times in milliseconds. Historical rows keep NULL timing. Retries preserve
the first accepted transition; forced completion closes unfinished steps.

Schema 071 records the first run terminal transition in `finished_at_ms`.
Historical completed runs retain NULL; active runs record their finish time when
they complete.

Schema 072 adds a nullable `repository_mirror.branch` and updates push and merge
triggers. Existing rows keep NULL and continue syncing every branch and tag.
A named branch only schedules matching changes and excludes force pushes and
remote pruning.

Schema 073 indexes active pipeline runs and pending concurrency slots.
Schema 074 indexes merge results, revision source SHAs and branch workflow runs
for commit pages. Creating the indexes scans existing rows while the initializer
holds the writer reservation. Rehearse on a production-sized copy to estimate
startup time and extra disk usage.

Schema 075 adds nullable access-token permission sets while preserving the
original permission values. Existing tokens retain their behavior.

Schema 076 adds branch merge-queue settings, durable queue entries and candidate
groups. Existing rules start with the queue disabled. Existing workflow runs
retain an empty merge-group association.
Database initialization and schema verification also reject existing reserved
namespace/account conflicts, including on a current schema. See
[reserved namespace recovery](../docs/api.md#reserved-namespace-recovery) before
upgrading a database containing `api`, `twirp`, `assets` or `-` identities.
