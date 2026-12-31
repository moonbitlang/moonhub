# Rehearse PR ref migration from schema 87

Use a disposable copy. Schema 88 uses full SHA comparisons. The sealed
`merge_legacy_range` table preserves the original numbered links. The
operations manifest and its schema 87 inputs are specific to this recovery point.
See the [offline rehearsal results](pr-sha-rehearsal.md) for the local recovery
fixture and reproducible checks.

## Read-only preflight

Set `MOONHUB_REPO_ROOT` and `MOONHUB_POSTGRES_CONFIG` for the same site.
Run `python3 scripts/pr-sha-refs.py preflight --timeout-seconds 600` with the
candidate checkout, its deploy dependencies and read-only repository access.
Check the repository totals, skipped reservations, external refs and CI counts.
The command creates no journal. Production runs it before the provider pause
and after draining. A successful online probe expires as soon as inputs change.
The offline step reads the frozen inventory again.

Pending and failed reservations with no directory, PR or transfer keep their
jobs. Reconcile running jobs, unexpected published directories, unfinished
transfers and unavailable ready repositories in the old release. Recover
missing objects or incorrect internal pins from a consistent backup.

### Replacement refs and Git locks

For schemas 84 through 87, a repository with `refs/replace/*` blocks the
upgrade. Record the reported repository and refs. Preserve a copy and compare
the affected history with `git --no-replace-objects`. Reconcile approvals,
check results and candidate trees against the original objects before
resolving the replacement refs and repeating preflight. Removing a replacement
alone cannot establish what was reviewed or tested. Schema 88 imports keep
replacement refs. PR reviews, CI and merges read the original objects.

Online preflight retries conflicting locks for up to one second in total.
Frozen planning and upgrade check immediately, before saving a plan or
changing refs. Each pending Git transaction needs the locks for all refs it
verifies, creates or deletes. Deletions also need `packed-refs.lock`. Creation
rechecks the repositories before writing. Evidence generation checks the
pending cleanup locks before the database migration.

If a lock is reported, inspect the repository, path and phase in the error.
Identify the writer or Git maintenance job and wait for it to finish. Never
delete locks automatically. Investigate suspected stale locks with the
repository owner while writers remain stopped. Retry the failed step after
the lock is resolved. A lock can still appear after inspection. Keep the plan
and use the recovery steps below if a Git transaction fails. Retries check
only the transactions still needed in each repository.

## Automated upgrade

`deploy/deploy.sh upgrade` runs the combined upgrade in the candidate Web
image after stopping Web and SSH and backing up the volumes. Production uses
the same path after draining work. Arrange a matching PostgreSQL recovery
point separately. Keep other writers and Git maintenance stopped.

For a manual Compose upgrade or an interrupted migration, use the **same
candidate image, project, configuration, and volumes** with writers stopped.
Run the following command under the deployment lock or equivalent exclusive
maintenance access.

```sh
docker compose run --rm --no-deps --pull never -T web python3 scripts/pr-sha-refs.py upgrade --timeout-seconds 600
```

On schemas 84 through 87 the command inventories the frozen PRs, checks all
repositories and saves a private plan at `/data/repos/.pr-sha-88.json`.
It creates and verifies new refs, runs `moonhub migrate`, checks schema 88
in the same database and verifies the refs before and after removing the old
ones. Fresh installs and schema 88 without a pending plan run the database
command alone. A failed step prevents the wrapper from starting services.

Keep the plan intact on failure. With the old schema, a retry checks the
inventory against the saved plan before resuming creation. With schema 88,
it resumes cleanup. Each repository must match a complete state for that
step. The command removes the plan after successful verification. For drift
or a changed inventory, keep writers paused and investigate or restore the
complete recovery point. Do not mix the automated upgrade with the separate
manual schema 87 procedure below. Follow the production recovery procedure
for paused providers and controllers before resuming work.

## Prepare a consistent recovery point

Record the release owner, database and repository recovery owners, client
versions, free space, active checks, queue and jobs. Disable outbound delivery,
mirroring and executors on the copy. Freeze writes and new claims, drain workers
and reconcile merge receipts. Stop Web, SSH, hooks, schedulers and GC. Back up
PostgreSQL, Git repositories, Web and SSH volumes, configuration and the previous
images and browser assets together. Test restoration into an isolated instance.
Record the start time and measure each operation on a representative copy.

Run from the checkout root with a private operations directory, a PostgreSQL
service pointing to the restored database, and the absolute repository root
containing the owner directories. The operations manifest binds absolute paths.
Use only a trusted manifest generated on this copy. Keep it outside Git.
Set `MOONHUB_POSTGRES_CONFIG` to the same database and schema used by psql.
The manual commands verify database identity and version before changing refs.

```sh
set -eu
umask 077
psql -XqAt -v ON_ERROR_STOP=1 -f db/postgres/preflight-87-to-88.sql > "$OPS/inventory.jsonl"
python3 scripts/pr-sha-refs.py plan "$OPS/refs.json" --root "$ROOT" < "$OPS/inventory.jsonl"
python3 scripts/pr-sha-refs.py create "$OPS/refs.json"
python3 scripts/pr-sha-refs.py verify "$OPS/refs.json" --evidence "$OPS/evidence.json"
```

Inspect the inventory and resolve missing objects, unexpected refs, unlinked
runs and incomplete jobs before proceeding. Check that historical run snapshot
paths do not depend on old MR refs. Existing upstream `refs/pull/*` move to
`refs/moonhub/imported/pull/*` even if the new local ref has the same SHA.
An occupied archive destination blocks planning. Each repository passes
through four complete states. Starting from the original refs, separate atomic
transactions archive upstream refs, publish local refs alongside legacy pins,
and finally remove legacy pins after the database commits. Resume
an interrupted operation with the same command and manifest. Investigate any
unexpected state before retrying.

Preflight checks every run attempt linked to each check, including attempts
whose check no longer names a run. All attempts for a comparison must match
its immutable candidate pin. The migration archives candidates owned by those
checks or runs. A current, available comparison on an open, ready PR keeps its
public merge ref even without a check. Cleanup validates all legacy objects
before removing refs. On retry, repositories that already completed cleanup
need only the objects retained by the new refs and receipts.

Both planning and the database transaction reject running jobs. A pending
job needs a current comparison on the same open, non-draft PR and must have
no recorded result or batch publication in progress. A stale job remains
unsafe even if its old SHA matches the current head. Reconcile with the
schema 87 workers and Git receipts before taking a new recovery point.
Never clear a result or reset a job to pending to bypass this check. If
the `create` step already installed new refs, follow the pre-commit rollback steps
before restarting any schema 87 worker.

## Database and cleanup

Run the [database command](../README.md) against the same isolated copy.

```sh
moonhub migrate --pr-ref-evidence "$OPS/evidence.json" --timeout-seconds 600
```

The private evidence file is created exclusively with mode 0600. The schema
transaction checks the site identity, schema version, inventory digest and
candidate coordinates. Regenerate evidence with `verify` into a fresh path
after a rollback. Never reuse it against a restored database.
Verify schema 88, original and dismissed decision counts, inactive grants,
pending jobs, queue state and receipt consistency. Compare old diff links,
check logs and event counts with the backup. Confirm no duplicate deliveries.
Migrated pending jobs have a null `merge_job.publication_order` until the
worker saves a result for publication. Schema 88 uses the
`repository_ref_event` identity sequence for both this reservation and
`repository_last_push.push_order`. Preserve the sequence state on restore.
Gaps are expected since some branch updates do not produce pipeline events.
Keep writes frozen. Only after successful validation remove the old pins.

```sh
python3 scripts/pr-sha-refs.py verify "$OPS/refs.json"
python3 scripts/pr-sha-refs.py cleanup "$OPS/refs.json"
python3 scripts/pr-sha-refs.py verify-clean "$OPS/refs.json"
```

Recheck reachability and read paths after cleanup. Measure elapsed time,
database lock waits, storage and recovery duration. Keep the measured freeze
and recovery budgets with the inventory. Run `python3 scripts/pr-sha-refs-test.py`
for local Git transaction, collision and interruption tests.

Check active results and run numbers against the backup. Verified runs
retain their state. Unverifiable results stay in history. Affected jobs
release their merge locks and dependent groups become obsolete. Review
the [execution approval rules](../../docs/merge-checks.md#checks-during-the-schema-88-upgrade)
before approving or re-enqueueing a PR.

With an [isolated test database](README.md), run the schema checks from the
checkout root.

```sh
moon -C moonhub_server test --strip --deny-warn database/native_schema_wbtest.mbt \
  database/ownership_schema_wbtest.mbt collaboration/merge_recovery_wbtest.mbt
```

These tests compare columns, defaults, constraints, indexes, sequences,
views, functions and triggers across fresh and upgraded databases. They
also check rollback and retry with a pending queue entry, its original actor
and priority, and event counts. The queue regression checks that the original
manager can reapprove an ambiguous grant and enqueue the PR after migration.
For a separate recovery drill, restore
the frozen database backup into another empty database. Repeat the read-only
inventory before upgrading the copy. Compare repository and PR rows, counts
and receipts with the originals. Compare schema-only dumps using the same
PostgreSQL tools and backup/restore steps on both paths. Recreating views
from a dump can add aliases to unnamed expressions.

## Check historical consumers after cutover

Finish `verify-clean` first. Archive maintenance can change the ref inventory,
so never rerun the schema 87 manifest after starting this step. Keep writers,
workers, mirrors and GC paused. Point `MOONHUB_POSTGRES_CONFIG` at the same
database as psql. Inspect each repository in the inventory. For example, with
`REPO=alice/demo` and `ROOT` set to the absolute repository storage root, run

```sh
moonhub repo-pr-archive "$REPO" --root "$ROOT"
```

Zero missing and zero orphaned pins give exit status 0. If the audit reports
drift, inspect the affected consumers before applying repairs. Each row in
`merge_archive_consumer` identifies the repository, PR, owner ID, purpose, SHA
and required object type. For example, save a grouped report with

```sh
psql -X -v ON_ERROR_STOP=1 -c '
  SELECT repository_id, purpose, object_type, count(*) AS claims,
         count(DISTINCT sha) AS objects
  FROM merge_archive_consumer
  GROUP BY repository_id, purpose, object_type
  ORDER BY repository_id, purpose, object_type' > "$OPS/consumers.txt"
```

Each approved repair rereads ownership under the repository write lock and
updates only `refs/moonhub/archive/<sha>` in an atomic Git transaction.
A retained run or check can keep a commit pinned without granting direct
repository content access. Live PR, queue, receipt and run snapshot refs keep
their own lifecycles. A missing object, wrong type or unexpected ref stops
the operation. Restore missing objects from the matching backup or resolve
collisions manually before retrying. After reviewing the report, run

```sh
moonhub repo-pr-archive "$REPO" --root "$ROOT" --apply
moonhub repo-pr-archive "$REPO" --root "$ROOT"
```

Repeat after interrupted publications and before scheduled archive maintenance.
Leave Git's normal GC grace period in effect. Test the audit on a disposable
checkout using `moon -C moonhub_server test --strip --deny-warn repository/content_wbtest.mbt gitops/git_wbtest.mbt --filter '*PR archive*'`
with an [isolated test database](README.md). Record the observed timings and
object counts from the rehearsal. Tests alone cannot estimate a production
freeze window or recover missing historical decisions.

## Interrupted PR comparison publication

The comparison worker, repository writers and check workers recover pending
publications under the repository write lock. A row in `merge_ref_publication`
records the operation ID, PR number and the old and new values of the head,
candidate, live target and tree. The worker locks this row to wait out an
uncertain commit. It restores the old values after rollback and confirms the
new values after commit. Cleanup removes temporary pins under
`refs/moonhub/recovery/<operation_id>/` before deleting the row.

If recovery reports a changed ref, pause writers and keep the row and pins.
Compare the current refs with both recorded states and investigate the
unexpected value before retrying. An empty SHA denotes an absent ref. The
archive audit above handles shared historical pins separately. It cannot
repair the four live refs or decide whether a publication committed.

## Recovery

- Before the database commits, roll back the transaction and run
  `python3 scripts/pr-sha-refs.py rollback "$OPS/refs.json"`. Compare the old
  refs with the inventory and check startup with the previous image.
- If commit status is uncertain, keep writers and providers paused. Recheck
  the schema and resume with the saved plan. After commit, retry cleanup.
  Returning to the old layout requires restoring the complete recovery point,
  including repositories and volumes. Reconcile receipts before reopening.
- If writes have resumed, freeze them and stop outbound delivery immediately.
  Preserve commits, decisions, notifications, receipts and job evidence.
  Prefer a forward repair. Restore only after establishing lossless replay and
  deduplication, or keep the site paused for the recovery owner's decision.
