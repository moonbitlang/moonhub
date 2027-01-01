# Merge Request Pipeline Checks

Same-repository merge requests automatically discover `pull_request` workflows
from their pinned candidate merged commit for opening, source updates and
reopening. Discovery is independent of branch protection and **Run push workflows**.
These checks are
optional for merging unless their paths are required by branch protection.
Existing required `workflow_dispatch` or `push` workflows continue to run
independently of their trigger filters. No new provider credential is needed.

## Enable

1. Provision a Pipeline provider with access to the repository and labels matching
   the workflow. See [Pipelines](pipelines.md).
2. Commit a supported workflow under `.github/workflows/` on the target branch.
   Existing `workflow_dispatch` or `push` workflows can be used unchanged. The
   branch rule requests MR checks independently of those trigger filters; the
   workflow must still pass the existing bounded parser.
3. Open **Branch protection**, add or edit the exact target branch, and enter
   required results, one per line. Up to 16 unique selectors are supported.
   For example: `.github/workflows/build.yml`,
   `.github/workflows/build.yml::job::Required tests`, or
   `.github/workflows/build.yml::check::coverage`. Save the rule.
4. Create an MR or mark an existing draft ready. **Checks** in the MR’s **Conversation**
   shows preparation, approval, execution, and terminal states with links to the
   run and its step logs. **Refresh checks** reloads the current comparison and
   results without periodically replacing a review form. **View checks** opens
   `#pr-checks`. Failed job results link directly to that job’s logs. Preparation
   errors include the workflow name/path even when no run could be created.

For optional automatic CI, only steps 1, 2 and 4 are needed: declare
`on: pull_request` in the candidate workflow. `types` can select any nonempty
subset of `opened`, `synchronize`, `reopened`; omitted means all three. Other types
and
branch/path filters are rejected. Draft MRs wait until ready. Source changes
select `synchronize`; reopening selects `reopened`. Advancing only the target
reruns selected workflows against a new merged tree while retaining the last
source/lifecycle event. Changing an open MR's target branch follows the same
selection semantics: it retains the most recently observed source/lifecycle
event (or selects `synchronize` if the source also changed), creates a new
comparison even for identical target commits, and starts a new check generation.
Old execution approvals tied to the prior generation are not reused; current
manager-push authorization of the exact source still follows the normal policy.
Old runs are canceled asynchronously and their results cannot satisfy the new
comparison. Required paths are always selected from the new target's rules, and
`github.base_ref` in new runs names the new target. Historical runs keep their
saved context. At most 64 candidate workflow entries are inspected.
A workflow added by the source is discovered immediately when its candidate
trigger matches. Deleting an optional workflow, or removing its matching trigger,
omits it from the new comparison. Target-branch required paths are always
selected regardless of candidate triggers; deleting a required workflow produces
a blocking preparation error. Invalid or oversized definitions appear as per-file
preparation errors without preventing other workflows, including required
checks, from being scheduled. Reopening observes the source before the browser
or API request returns; later pushes select `synchronize` even when workflow
discovery has not run yet.

An empty required-workflow list preserves approval-only protection. Existing
rules gain no required checks automatically. Missing, invalid, or conflicting
required workflows block merging; optional failures do not. They are never
treated as successful or silently skipped.
Provider availability and label/scope blockers are explained on the run page.

## What Is Checked

Checks record the MR, source and target SHAs, target branch, generation,
candidate and workflow path. Before a new check becomes visible, MoonHub
archives its head, target and merge base even if conflicts prevent candidate
creation. A failed archive write rolls back check creation. Under the repository write lock, the worker
verifies the raw test commit against the saved tree and both parents in order
(target, source). The current candidate is available at
`refs/pull/<number>/merge`. Updating the comparison, closing, drafting or
merging removes the old candidate ref. Run snapshots retain the tested commit. Conflicted comparisons cannot produce a run. Workflow
discovery, saved YAML, the normalized plan, checkout, context and step logs all
use that exact candidate. No moving branch tip is reread to select workflow
content during execution. Source workflow edits, including shell commands and
setup actions, are therefore tested before merging together with simultaneous
target changes. Invalid proposed YAML fails preparation on its own MR.

Required paths remain controlled by the target branch's saved protection policy,
not by candidate YAML. Candidate changes can alter a required workflow's steps;
a missing or deleted required file remains a blocking error. Review proposed
workflow changes as executable code before authorizing checks.

MR checks capture `github.event_name = pull_request`, both branch names and
the candidate commit SHA at creation. Supported `env` references are resolved
against that snapshot, never current refs. Reruns retain the saved context and
env values; see [run context](pipelines.md#run-context-and-environment-references).

The candidate commit hash is distinct from the eventual merge commit hash.
Their tree contents must match for the checked comparison; the merge worker
rechecks both refs and the merge tree before its atomic Git ref transaction.
Old runs remain available for inspection. Only checks associated with the
current inputs can satisfy a candidate requirement.

## Named results

A `::job::` selector matches the exact rendered job name (the job ID is the
default name); a `::check::` selector matches the exact name published through
the job Checks API. Names are case-sensitive and may contain spaces, but not
`::` or control characters. Duplicate matrix job names and duplicate named checks
are ambiguous and block merging; choose distinct names. Missing results also
block with an explicit explanation.

A named job must finish successfully. A named check must succeed and its producing
attempt must finish without cancellation, timeout or loss; this prevents a live
writer changing the result after admission. Only the latest run for the current
MR comparison and policy generation can satisfy a rule, and checks must carry that
run's candidate SHA. Other jobs failing in that workflow do not independently
block a named requirement. A plain workflow-path requirement still requires the
whole workflow to succeed, including when it is combined with named selectors.
Reruns use their own check records; a publisher whose previous job was reused by
a failed-only rerun must be rerun explicitly to publish a new check.

## External commit statuses

Repository administrators can register external status Apps under **Branch
protection** and require a named commit status from a specific App using
`app::<app-slug>::<context>` (or `{"kind":"status","app":"<slug>","name":"<context>"}`
in the native branch protection API).

- Each external status App receives a repository-scoped Bearer token (`mha_...`)
  that authenticates `POST /repos/:owner/:repo/statuses/:sha` with
  `state` (`pending`, `success`, `failure`, `error`), `context`, and optional
  `description` and `target_url`.
- `GET /repos/:owner/:repo/commits/:sha/statuses` and
  `GET /repos/:owner/:repo/commits/:sha/status` return the recorded statuses and
  their App identity for a commit.
- A required external status only satisfies the merge gate (and merge queue) when
  the exact pinned candidate SHA, status `context`, and App identity all match
  with `state = "success"`. Results with the same name from another App, a
  workflow job check run, or an older candidate SHA leave the requirement
  unsatisfied, and the MR Checks view shows which App source the gate is waiting
  for.

## Execution Permission

The existing manager-only execution policy remains in effect:

- A repository owner/admin or site administrator creating a ready MR, marking
  it ready, or reopening it authorizes execution of that comparison.
- A durable, recovered manager push of the exact source commit also authorizes
  its checks. Recording these events is enabled when the repository has required
  checks or open MRs, independently of the **Run push workflows** setting.
- A contributor's new source revision without such authorization waits for a
  manager to use **Approve and run checks**. Read access or opening the page
  does not grant execution authority. Execution approval is not a code-review
  approval and does not count toward required reviews.
- When only the target advances, execution permission for an identical source
  may carry forward within the same ready/reopen and policy generation, provided
  its authorizing manager still has access. Check results never carry forward.
- Account and repository permissions are rechecked when publishing a run and
  throughout the existing claim/lease protocol. Providers remain explicitly
  scoped, and job containers receive no provider credential.

Execution approval is durably bound to the source SHA and policy generation
before asynchronous discovery, even when no checks exist yet. A CLI/API MR
created using a collaboration write token does not create such approval.
Use an execute token's `approve-checks` operation or an authorized browser action.

Fork pull requests follow the target repository's **Fork pull request checks**
policy (`disabled` by default, `approval_required`, or `untrusted`):

- Under `disabled`, fork pull requests do not run target-repository workflows.
- Under `approval_required`, a target-repository owner/admin must explicitly
  approve each fork head commit before checks run.
- Under `untrusted`, fork pull requests automatically run discovered
  `pull_request` workflows against a freshly fetched, pinned merge candidate in
  the target repository; pushing a new commit to the fork branch produces a new
  pinned candidate and fresh check results.
- Under both `approval_required` and `untrusted`, every fork PR check run is
  marked `untrusted_fork = TRUE` and executes with strict isolation:
  - Target-repository, organization, and deployment environment secrets are
    never delivered.
  - Workflow OIDC tokens and private dependency grants are denied.
  - Job permissions are downgraded to read-only (`contents: write`,
    `pull-requests: write`, `checks: write`, `packages: write`, and
    `id-token: write` are stripped from runner assignments and rejected by the
    job API).
  - Target-repository provider scoping and label matching remain enforced;
    providers scoped only to a fork cannot claim target-repository runs.

Approving a check permits both proposed YAML and repository code to run with the
provider's existing isolation and network policy. This includes added commands,
setup actions and changed trigger definitions; inspect these changes before
approving. A new source commit needs fresh execution authorization even when
only its workflow changes. A target-only advance can retain approval for the
same source, but always creates a fresh candidate and fresh check results.

## Checks during the schema 88 upgrade

The upgrade verifies the Git candidate, current comparison, workflow, execution
permission and latest attempt. A verified check keeps its run number and state,
including failed, cancelled and timed-out attempts. In-flight runs retain their
normal authorization and cancellation checks. An authorized unstarted check
can still run. Draft, closed and obsolete comparisons keep history only.

If the run format, attempt chain or permission cannot be verified, the original
check stays in history. The Checks tab explains why the replacement needs
**Approve and run checks**. A saved push, grant or workflow discovery cannot
approve this replacement. Affected required checks release pending merges
and invalidate dependent queue groups. Review the workflow and current SHA,
approve explicitly, then enqueue again once the required results pass.
A new comparison follows the usual source and target change rules.

## Lifecycle and Recovery

The comparison worker publishes the current comparison independently of Pipeline. The
check worker polls eligible comparisons with a persisted five-second per-MR
cursor. It resolves workflow files and path filters under the repository lifetime
lock. Publication rechecks the branch names and SHAs, check generation and execution permission
under the write lock. Source archive content that depends on live refs is frozen
at publication. Changed inputs, draft/closed state, and changed required workflow
lists invalidate old work. Claims and live attempts also verify the
current check association and generation and requirement, so known obsolete work cannot
be newly claimed while waiting for cleanup. Running processes stop through the
existing cancellation/lease protocol, not an unbounded synchronous wait.

Check creation and run linking are transactional and keyed by MR, target branch, both SHAs,
generation, and workflow path. Restarting the worker does not enqueue another
copy of a published check. A crash before publication can leave an orphan Git
pin. Check records and pins have no automatic expiry.

Use **Approve and run checks** in Conversation to retry preparation errors.
On the pipeline run page, **Rerun check** reruns all jobs in the check with the current runner routing and image
selection. It retains the immutable candidate, workflow, and reviews, and
becomes the authoritative check for merging. From the run page you can rerun
the full check from any completed attempt after the latest attempt finishes.
**Rerun failed jobs** starts from the latest attempt and reuses its successful
jobs. Reruns are unavailable while a merge is queued or running.

When current routing can select a different environment and the repository
still has access to all of the attempt's saved images, **Rerun options** offers
**Rerun with saved runner images** to reproduce that environment. Jobs without a
recorded image and newly expanded jobs with changed matrix values or runner
requirements use current routing. If a saved image is unavailable, the page
indicates that and offers the default rerun. If a run is queued waiting for an old
image, cancel it from its run page before retrying.

All required checks must succeed alongside the existing review/conflict policy.
The gate is checked both on merge submission and by the merge worker immediately
before updating Git. Failed, cancelled, lost, timed-out, missing, pending, or
approval-waiting checks block the merge. Changing the required workflow set or
closing/reopening or marking draft/ready starts a new generation.

## Upgrade and Verification

Snapshot reruns retain the saved workflow and candidate.
The latest linked run updates check status transactionally in PostgreSQL.
Use [matching runner builds](pipelines.md#runner-protocol) to execute candidate
workflows. Upgrade Web and SSH together because trusted push hooks consult
the merge policy. Keep [database and repository backups](../db/README.md)
at the same recovery point.

```sh
moon -C moonhub_server check --deny-warn
moon fmt
moon -C moonhub_server info
node scripts/test-module.cjs moonhub_server
node scripts/check-package-boundaries.cjs
npm run build --prefix js
moon -C moonhub_server build --strip --deny-warn
node scripts/merge-checks-smoke.cjs
MOONHUB_SMOKE_MOONBIT_VERSION=nightly node scripts/merge-checks-smoke.cjs
```

The smoke requires Node with the PostgreSQL test configuration, Playwright/Chromium, Git, and a C
compiler. It creates an isolated local database/repository and binds only to
loopback. A real Runner executes only the script's trusted fixture using
`--unsafe-local`; this is not a container-isolation acceptance test and must not
be used with user workloads. It verifies merged-tree workflow selection,
proposed shell commands and their persisted step logs, restart deduplication,
failed/stale results, reruns, gated merge, and desktop/mobile navigation. It
cleans up its server and data; screenshots, a receipt and per-run plans, context
and step logs remain under `_build/merge-checks-smoke/`. No production service
is touched. The optional `MOONHUB_SMOKE_MOONBIT_VERSION` run reproduces the !28
setup change on a real local Web/Runner pair: the target has no setup action,
the candidate adds `moonhub/setup-moonbit@v1`, and the run must persist and log
the requested version, execute setup successfully and select the installed
job-local toolchain in the next step. It requires outbound HTTPS to the official
MoonBit installer/toolchain endpoints; allow several minutes for installation.
