# SHA-based pull request acceptance

This matrix follows [MoonHub issue 416, section 8](https://github.com/moonbitlang/moonhub/issues/416).
It records observations on disposable Git repositories and PostgreSQL databases.
See the [performance comparison](pr-sha-performance.md), [protocol audit](pr-sha-audit.md)
and [offline recovery drill](../db/postgres/pr-sha-rehearsal.md) for the other release checks.
A row may combine independent fixtures. The release owner still needs to record
the candidate SHA, full checks and recovery point for the deployment.

## Reproduce

Use the [native test prerequisites](../README.md#manual-testing), the pinned
compiler, Chromium for Playwright and a C compiler. Set
`MOONHUB_TEST_POSTGRES_CONFIG` to an absolute path for a
[disposable PostgreSQL cluster](../db/postgres/README.md#tests).
Run from the checkout root after resolving the workspace dependencies.

```sh
npm ci --prefix deploy
npm ci --prefix js
npm run build --prefix js
moon -C moonhub_server build --target native --strip --deny-warn . cmd/moonhub-diff-worker
moon -C moonhub build --target native --strip --deny-warn cmd/moonhub
export MOONHUB_DIFF_WORKER="$PWD/_build/native/debug/build/hackwaly/moonhub_server/cmd/moonhub-diff-worker/moonhub-diff-worker.exe"
node scripts/test-module.cjs moonhub_server
```

For a focused rerun, use the paths in the matrix relative to
`moonhub_server/`. The native suite above includes the API, MCP and Git
transport tests as well as these files.

```sh
moon -C moonhub_server test --strip --deny-warn \
  collaboration/merge_requests_wbtest.mbt collaboration/merge_comparison_worker_wbtest.mbt \
  collaboration/merge_targets_wbtest.mbt collaboration/merge_discussions_wbtest.mbt \
  collaboration/closing_issues_wbtest.mbt pipeline/merge_groups_wbtest.mbt
moon -C moonhub_server test --strip --deny-warn \
  pipeline/merge_checks_wbtest.mbt pipeline/named_checks_wbtest.mbt
moon -C moonhub_server test --strip --deny-warn \
  repository/content_wbtest.mbt web/views/merge_requests/merge_requests_wbtest.mbt \
  web/api/native/closing_issues_wbtest.mbt \
  database/native_schema_wbtest.mbt database/ownership_schema_wbtest.mbt
python3 scripts/pr-sha-refs-test.py
node scripts/mr-write-locks-smoke.cjs
node scripts/merge-checks-smoke.cjs
node scripts/cli-smoke.cjs
npm run check --prefix js
npm run test:browser --prefix js -- pr-ux.spec.ts structured-diff.spec.ts spa.spec.ts repository-ux.spec.ts
```

## Evidence by scenario

The native test names below omit the `_wbtest.mbt` suffix. The review and
comparison tests live in `collaboration/`, check and group tests in `pipeline/`,
and browser tests in `js/tests/`.

| ID | Where to look | Observed behavior |
| --- | --- | --- |
| T01 | `merge_comparison_worker`, `merge_requests` | A newly opened PR with no supplied comparison waits. A push burst leaves the old comparison pending until the latest input wins. Drafts and conflicts block merging. Deleting the source blocks enqueue, removes temporary pins and preserves history. Restoring the original SHA returns the comparison to current. |
| T02 | `merge_requests` (approval follows the reviewed range), `merge_checks` | On each of 100 target fast-forwards the target SHA advances while the merge base, activity ID, Git patch, approval count and Viewed flag stay fixed. The final PR and internal ref names equal the initial set. A separate required-check fixture reruns the candidate for the new base while keeping the source grant. |
| T03 | `merge_targets`, `merge_checks`, `web/views/merge_requests/merge_targets`, `pr-ux.spec.ts` | Switching master to release and back at one SHA reloads the approval rule and invalidates old review and execution forms. Historical entries retain their target. The workflow fixture cancels the old run and selects the new target requirements. A returning browser draft requires a new decision. |
| T04 | `merge_requests`, `merge_comparison_worker`, `merge_checks` | A changed diff followed by a force push to the original head leaves the approval count at zero. Coalesced pushes invalidate a queued merge and its grant. Delete and restore cannot reuse a superseded run. A suspended comparison released after newer pushes cannot publish over them. |
| T05 | `merge_targets`, `merge_requests`, `merge_identity`, `merge_groups` | Request changes, approve, comment and withdraw remain in the timeline. The comment preserves readiness. Withdrawal clears the list and review counts, blocks readiness and rejects enqueue. Separate tests cover stale dismissal policy, lost contributor rights, latest-pusher approval and revoked direct or queued operators. |
| T06 | `merge_discussions` (inline positions), `web/views/merge_requests/structured_anchors` | Insertion and rename move an inline range when there is one match. Repeated context, removed lines and a deleted file mark it outdated. Restoration, resolution and reopening preserve the original text and location. Historical links locate the correct file page. |
| T07 | `viewed_files`, `web/api/native/commit_diff`, `web/views/merge_requests/merge_requests`, `pr-ux.spec.ts` | Changed blobs lose Viewed while unchanged files and other users retain their own state. Single commits and a selected interval within a recorded range resolve. A real 87 to 88 upgrade redirects version 1 to its original target and SHAs even with version 2 current. Unknown versions return 404 and mixed coordinates return 400. Browser storage seeded for another actor stays isolated. Unmapped legacy text remains recoverable. |
| T08 | `merge_checks`, `named_checks`, `merge-checks-smoke.cjs` | Jobs execute the pinned merged tree and workflow. Revocation stops authorized work and deleting a required workflow blocks preparation. A stale lease cannot renew after invalidation. Replaying an old success after a failed retry leaves the newer failure in place. Missing and ambiguous named results block merging. |
| T09 | `merge_checks` (strict and loose), `merge_groups` | Strict mode blocks a green candidate when the head lacks the latest base. Loose mode accepts an exact push when no PR workflow applies. A green push on another branch at the identical SHA and a green head with a failed PR candidate cannot pass. Candidate mode checks the merged tree. Queue-only jobs wait for enqueue and receive the merge group context. |
| T10 | `web/api/native/closing_issues`, `closing_issues`, `merge_requests` | An authorized POST to `/merge` with the current edit version and a wrong full head SHA returns HTTP 409 with `stale_head`. No job is available and both branches and issues remain unchanged. The right head with missing or stale edit version returns 400 after the closure list changes. The current pair closes only the intended issue. Changed branches block stale jobs. Recovery closes once and repeated completion leaves reopened issues open with no extra close notifications. |
| T11 | `merge_groups`, `merge_identity` | Jumping, removal, failed predecessors, timeout and revoked operators invalidate dependent speculative builds. An external target fast-forward replaces successful candidates and runs, retains the external file and publishes one ref event. Merge, squash and rebase fixtures cover tested tips and dependent sources. Interrupted publication recovers once. |
| T12 | `web/git_http/git_http`, `mr-write-locks-smoke.cjs`, `repository/content`, `pr-sha-refs-test.py` | Native Git over HTTPS and the SSH forced command can list and fetch PR head and merge refs. Internal refs stay hidden and create, force-update and delete attempts leave PR refs intact. Repository content rejects a private pipeline ref and its raw SHA. After recording PR ownership the commit survives Git GC and resolves only in the owning repository. |
| T13 | `database/native_schema`, `database/ownership_schema`, `pr-sha-refs-test.py` | Fresh initialization, historical review migration, backfill rollback, ambiguous publication rejection and pending-job retry passed. Git fixtures exercise interrupted operations and object retention. Use the [recovery runbook](../db/postgres/pr-sha-recovery.md) and the separate [rehearsal record](../db/postgres/pr-sha-rehearsal.md) for catalog equality, event counts and restoration of a consistent backup. Those checks require an offline copy. |
| T14 | `web/api/native/api`, `web/mcp/contracts`, `cli-smoke.cjs`, `pr-ux.spec.ts` and `structured-diff.spec.ts` | API review rejects numbered writes even with SHA fields. MCP rejects legacy code-version arguments with upgrade guidance. The CLI exercises JSON, invalid arguments, stale edits, discussion state and transport exit codes. Conversation, Commits, Checks and Files changed preserve scoped navigation and recovery on desktop and mobile. |

## Regression coverage for comparison publication

- `repository/publication_wbtest.mbt` exercises rollback after the Git update,
  an interrupted cleanup, a lost acknowledgement, replay after GC, an
  unexpected ref and branch verification failure. The fixture leaves the
  journal in the states a stopped writer would leave. The Pipeline attachment
  regression also verifies the original green check and candidate.
- `merge_requests_wbtest.mbt` delivers a change, a return and an equivalent
  amendment before a single worker poll. It also covers replay, deletion,
  recovery and a lost push acknowledgement. The range tests exclude commits
  already in either the selected base or the original target.
- `merge_identity_wbtest.mbt` and `merge_groups_wbtest.mbt` cover Strict
  validation before group creation and publication, including a stale
  follower, a Git failure and re-enqueue after a branch update.
- `web/views/merge_requests/workspace_wbtest.mbt` reloads a link from an
  intermediate target, submits Viewed and finishes an inline comment after
  another advance. The activity redirect retains its original target SHA.
  An explicit unretained target returns 404.
- `merge_discussions_wbtest.mbt` follows a resolved thread through reopen,
  marking ready and retargeting. `merge_checks_wbtest.mbt` compares Loose
  list results with push attempts through a failed retry and a new push.

## Performance regressions in PR #424

| Scenario | Check | Expected result |
| --- | --- | --- |
| Latest review and push | `scripts/fixtures/pr-sha-history.cjs`, `merge_requests`, `merge_checks` | Pending and comment rows leave the decision intact. Dismissal cannot expose an older approval or override requested changes. A new push by an ordinary member at the same SHA cannot inherit an administrator's authority. |
| Interrupted remap | `merge_discussions` | Reclaiming a lease, A → B → A and adding a historical comment all fence stale writes. A rollback restores the job and positions. Deferral leaves the failure budget intact. |
| Publication under load | `merge_discussions`, `gitops/diff_anchors` | A barrier pauses a 100-comment batch. The same repository can acquire its writer and another repository can publish. Unique lines move together. Ambiguous, deleted and binary content retain original context. |
| Current and historical display | `merge_discussions`, `web/views/merge_requests/workspace` | Reopen, ready and retarget preserve resolution state. Pending positions show “Updating comment positions” with manual refresh. A target-only advance preserves an unchanged range. |
| Shared and first-use checks | `merge_checks` | A linked push run survives invalidation and shows its retry. Discovery without checks creates no archive obligation. A newly required check pins before binding. A failed transaction can retry the pins. |
| History and reads | `merge_requests`, `repository/content`, `pr-sha-history.cjs` | Searches continue past the first 32 contexts. A batch with duplicates and missing IDs matches single-entry priority. Indexed reads agree with readable owners and live SHAs within the repository. Candidate, run, tree and display-only SHAs grant no access. |

The worker uses a 30-second lease and a three-second Git budget. It retries
a failed calculation up to three times. When retries run out the original
anchor remains available. Recovery uses the same schema 88 migration and
Git audit as the rest of the PR. A restored worker can reclaim expired leases.

## Schema 88 cutover regressions

| Scenario | Focused fixture | Expected result |
| --- | --- | --- |
| External refs | `collaboration/merge_requests`, `repository/repositories`, `gitops/git` | A mirror with upstream PRs accepts local PRs 1 and 2. Manual registration requires opt-in before moving refs. Retry and GC preserve the imported objects. |
| Repository state | `pr-sha-refs-test.py`, `deploy-script-test.cjs` | Missing ready repositories, transfers, running imports and damaged pins block the switch while Web and SSH are online. Empty pending and failed reservations remain retryable. |
| Git ownership | `pr-sha-refs-test.py`, `pr-sha-rehearsal.py --offline-only` | Identical and differing upstream SHAs survive archival. Pre-commit rollback restores original refs. Post-commit recovery only resumes cleanup. |
| Check policy | `pr-sha-rehearsal.py` without a baseline | Verified terminal and in-flight checks retain their runs. Earlier successes cannot mask failures. Uncertain checks release pending merge jobs and invalidate dependent queue work. |
| Real workflow | `pr-sha-rehearsal.py --workers-only` | After polling, the same run satisfies both workflow and named job requirements. A lost grant blocks merging until reapproved. Repeated approval schedules once. A source push and a target advance each schedule a fresh check. |

The two phase selectors take the path to a built schema 87 checkout. See the
[rehearsal instructions](../db/postgres/pr-sha-rehearsal.md#reproduce).

## Local run boundaries

The nine-item follow-up passed 1,165 native server tests, 255 native tests
across the other nine modules, 29 Wasm CLI tests, 115 Playwright tests and
11 Git migration tests. The offline drill on eight PRs checked the catalogs
after both direct and restored upgrades. Migration took 0.228 s and 0.235 s
respectively. Restore and verification took 4.453 s. These times describe
the small recovery fixture. See the [large history measurements](pr-sha-performance.md)
for the separate index build cost.

The seven-fix regression run passed all 1,157 native server tests and all
115 browser tests across four suites. The offline rehearsal verified schema
parity after both direct and restored upgrades from 87 to 88. The Git
migration suite passed all eleven tests.

In the earlier acceptance run, the other nine modules passed 255 native
tests. Focused reruns passed 44 collaboration and queue tests, 35 pipeline
checks, four Web route tests, one merge API test, one content test and seven
PR browser tests.
The schema pair passed six tests.
The CLI acceptance, TLS Git test and SSH forced-command fixture passed.
The workflow smoke exercised four runs including a blocked failure and a
successful gated merge.

The SSH fixture invokes the actual forced command locally without an SSH
daemon. The browser draft isolation case changes the stored owner key in one
browser session. The 100 advances use an unchanged target tree and do not
measure latency. Keep performance measurements, offline recovery and
production deployment approval separate from these functional results.
