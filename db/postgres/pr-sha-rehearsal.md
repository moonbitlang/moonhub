# Offline PR cutover rehearsal

The local [recovery procedure](pr-sha-recovery.md) passed on synthetic data
with PostgreSQL 16.16, fsync enabled and Git 2.43.0. This covers the database
and bare repositories at a single recovery point. The operations team still
needs to rehearse on a production-scale copy with the release images,
configuration, browser assets and all volumes before setting a freeze budget.

## Reproduce

Use Linux, Python 3.10+, Git and PostgreSQL 16 with ICU. Put the PostgreSQL
server and client tools on PATH and use a non-root account. Resolve dependencies
in both checkouts with the pinned MoonBit toolchain and build the current Web
assets. From the workspace root, run the following commands with a clean
temporary directory for the [schema 87 baseline](https://github.com/moonbitlang/moonhub/commit/68407c18344dcfda839530367dd64b9cb9fae575).

```sh
set -eu
baseline=$(mktemp -d)
git archive 68407c18344dcfda839530367dd64b9cb9fae575 | tar -x -C "$baseline"
cp -a .mooncakes "$baseline/"
npm ci --prefix deploy
npm ci --prefix js
npm run build --prefix js
for tree in "$baseline" "$PWD"; do
  moon -C "$tree/moonhub_server" build --target native --strip --deny-warn . cmd/moonhub-diff-worker
done
python3 scripts/pr-sha-rehearsal.py "$baseline"
```

To test the automated deployment command using the current server build
and the frozen schema 87 SQL, run `npm ci --prefix deploy` and
`python3 scripts/pr-sha-rehearsal.py` without the baseline argument.
This exercise checks that existing ref locks and `packed-refs.lock` block
preflight and frozen upgrade without changing the database or refs or creating
a journal. It also covers fresh initialization, a ref collision, interrupted
creation and cleanup, a failed database transaction, and retry after Git GC
in the first repository while cleanup is still pending in the second.

The [driver](../../scripts/pr-sha-rehearsal.py) starts a private loopback cluster under a new directory
in /tmp, ignores database settings from the caller and stops the cluster on
exit. The archived checkout is reusable. To run one phase at a time use
`--offline-only "$baseline"` or `--workers-only "$baseline"`. The latter needs
Node, a C compiler and the current local action runtime. It executes only the
fixture workflow on the local machine. It does not launch a browser.

## Worker restart and execution approval

The schema 87 service created a protected PR and the candidate Runner executed
its workflow through the shared assignment protocol. The drill saved a PostgreSQL
dump and a Git copy, then checked both the upgraded site and an independently
restored copy. After three distinct worker claims, two poll intervals had
elapsed. Both copies kept the original successful run, grants and event counts.
The workflow and its required named job still satisfied the merge rules.
Neither copy queued another run.

On another restored copy the drill removed the original grant and supplied a
previous manager push. The merge stayed blocked across polling. Submitting the
same approval twice produced one successful replacement run. An authenticated
Git push through receive-pack and the deployed hooks scheduled the new head.
Advancing the target branch then scheduled a check against the new target SHA.

The separate deployment drill checks the current definition format, terminal
results, in-flight attempts, old successes followed by failures, pending checks,
missing grants, direct and queued merge locks, obsolete groups, and retries
after interruption. Failed and pending import reservations survive unchanged.

## Observations

| Schema 87 input | Verified schema 88 result |
|---|---|
| Two owners with one bare repository each, eight PRs sharing repository-local numbers | All eight current ranges matched. Two PRs were drafts and two had already merged. |
| 24 comparisons with independent source tips | All 24 historical links kept their original source, target, merge base, tree and branch. All 24 file bodies remained readable after cleanup and immediate GC in the disposable copies. |
| 24 stored decisions | 24 matched by reviewer and original range. Eight withdrawals became dismissals and eight stale approvals received additional dismissal rows. All 32 imported rows have unknown timestamps. |
| Eight execution grants | Four retained their target. Four associated with drafts or merged PRs are inactive and require reapproval before reuse. |
| Eight comments and discussions, six checks and four runs | All comment and discussion identities survived. Two checks retained current inputs. Two historical checks retained their selected runs and two had cleared their run numbers. All four run commits survived GC. |
| Two pending jobs, two active queue entries, two succeeded jobs | Preserved expected heads, actor, target branch, edit version, priorities and both Git receipts. An independent restore with pending jobs and queue entries removed retained both successful jobs. |
| Ten collaboration events and two notifications | Identical records after retry. Workflow and webhook events stayed at zero with outbound delivery disabled. |
| 80 old refs including eight candidates, plus two receipts | 54 archive refs and 26 live refs, both receipts unchanged. Four candidates remained archived for runs, two stayed live only under public merge refs and GC collected two. Both repositories passed the server archive audit with zero missing or orphaned pins. |

There were zero unmapped comparisons, missing objects, collisions or outstanding
blockers on the clean inputs. No surviving review was lost. Schema 87 stored
one decision per PR and reviewer. Earlier overwritten decisions cannot be
counted from that table. The fixture makes no estimate of real historical loss.

## Faults and recovery

1. With no writers or workers running, take a custom-format PostgreSQL dump
   and copy both repositories. Inject an occupied import archive ref and then
   a missing ancestor in the inventory. Both plans must fail.
2. Inject a real lock at the second repository's `update-ref` after the
   all-repository scan. Confirm that only the first repository commits
   creation, then release the lock and retry.
   Force the database transaction to fail on its final schema marker update.
   Verify schema 87 inventory, events and queues, roll back the new refs
   and compare the complete old Git inventory. On a separate clone with the
   pending jobs removed, start the baseline Web server, sign in and read
   the first historical comparison over loopback. The page returned HTTP 200
   with the original SHA. This server used the current checkout's assets.
3. Repeat creation and migration. Interrupt cleanup after its lock scan
   with another lock in the second repository and retry. Verify the refs, repeat migration, run GC and verify
   archive ownership and historical reads.
4. After the upgrade, restore the original dump and repositories to new paths
   with writes still paused. Compare old records and refs before regenerating
   the path-bound manifest and performing a second upgrade. Both final Git
   inventories agreed. The direct upgrade matched the fresh schema-only dump.
   For restored copies, replay schema-only dumps of both sides into empty
   databases before comparing, because PostgreSQL supplies missing view aliases
   during restore. Only random psql restrict keys are omitted.
5. Separate native tests interrupt database recording after Git publication.
   The [direct merge](../../moonhub_server/collaboration/merge_requests_wbtest.mbt)
   recovered from the receipt despite a later target push. The
   [queue test](../../moonhub_server/pipeline/merge_groups_wbtest.mbt) finished
   the published batch once. See the [acceptance matrix](../../docs/pr-sha-acceptance.md)
   for reproduction and issue closure coverage.

## Earlier timing sample

One local run took 0.107 s to back up both stores and 4.585 s to restore and
verify the frozen records and refs. Direct and restored migrations took
0.226 s each. Creation through final validation took 1.263 s and
5.702 s respectively, including the injected cleanup failure on the first
path and extra dump normalization on the second. These wall times include
process startup. There were no concurrent database writers, so the run does
not measure production lock contention, external execution or replay of
writes after traffic resumes.
