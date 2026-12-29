# Merge queue

A merge queue protects an exact target branch. To enable one, open the repository's **Branch protection** page, select **Require merge queue**, and save its required reviews and workflow results. Existing branch rules start with the queue disabled.

A manager uses **Add to merge queue** after the pull request meets the branch's admission rules. The author or a manager can remove an entry, and a manager can add an eligible pull request to the front. The branch's **Merge queue** page shows the order, temporary candidate commits and workflow runs. The native API and CLI use the same branch and pull-request rules.

## Workflows

Add `merge_group` to each required workflow that also runs on pull requests:

```yaml
on:
  pull_request:
    branches: [main]
  merge_group:
    types: [checks_requested]
    branches: [main]
```

A workflow can also use `on: merge_group` on its own. Required workflows with a `merge_group` trigger and no `pull_request` trigger are deferred until entry into the queue. Other required PR checks and all required reviews still apply at admission. API clients using a merge token must have execution approved for the source SHA through the existing check-approval process.

Each queue candidate includes the current target branch and the changes from all earlier entries. The worker reads workflow definitions from that candidate and sets `github.event_name` to `merge_group`. `github.sha` identifies the candidate, and `github.ref` identifies its temporary read-only branch under `refs/heads/gh-readonly-queue/`. The event payload includes `action: checks_requested` and `merge_group.base_sha`, `base_ref`, `head_sha` and `head_ref`. For example, `github.event.merge_group.base_sha` and `github.sha` give a changed-files workflow the exact pair to compare. Delivery of `merge_group` can also be enabled in repository webhooks.

The queue evaluates required workflow paths and `::job::` or `::check::` selectors against the exact candidate. Workflows with GitHub-style branch filters match the target branch name. When a required workflow has no matching trigger or valid run, the queued check fails. Merge-group runs use the existing untrusted-check policy for secrets and repository writes. Their cache writes are scoped to the temporary ref.

## Queue behavior

- **Concurrent builds** limits the speculative candidates waiting for required checks. **Check timeout** limits how long each candidate can wait for those results.
- **Merge method** supports merge commits, squash and rebase. The rebase worker replays up to 100 non-merge commits and verifies the resulting tree before accepting the candidate.
- **Only merge non-failing pull requests** requires every candidate to pass by default. When disabled, a passing combined candidate can carry a preceding failed candidate in the same batch. The last candidate in each batch always passes its required checks.
- **Minimum and maximum pull requests per merge** control how many entries can be published in one target-branch update. The queue can publish a smaller passing prefix after the configured wait for the minimum.

A source update removes its obsolete entry. Closing a pull request or converting it to draft also removes it from the queue. A conflict, failed requirement, timeout or removal invalidates dependent candidates, and their active workflow runs are cancelled. A target advance rebuilds candidates whose parent is no longer correct. When the target advances to an already-tested queue commit, the next candidate can retain its results. Temporary branches disappear after their groups leave the queue, while retained pipeline runs keep their immutable checkout snapshots.

Before building, reusing or publishing a candidate, the queue checks the
reviewed range against both the live target and the candidate's parent.
With stale dismissal enabled, a changed merge base requires an identical
full diff. If the live target changes the diff or equivalence cannot be
established, the queue dismisses stale approvals, removes the entry,
invalidates dependent candidates and requests a fresh comparison. Git
execution errors stop publication and leave the entry available for retry.

If only an unpublished predecessor changes the range, the affected entry
and its followers wait. The passing prefix can still publish under the
batch size and wait rules. If that predecessor fails or leaves the queue,
the follower can keep its approval. This applies to Strict, Loose and
Candidate checks. Strict also requires each source to contain the live
target. Disabling stale dismissal leaves that requirement and the latest
pusher rule in effect.

Each batch atomically verifies source refs and moves the target to the
tested tip. The tip job reserves the order of the batch's single push
event before Git updates the refs. [Receipt recovery](collaboration.md#recovery)
keeps that order even if another push reaches the branch before the worker restarts.

## CLI

Read `moonhub mr view 12 --json` and inspect the diff, branch, checks and
`closing_issue_numbers`. Both admission actions require `mr.head.sha`,
`mr.base.ref`, `mr.merge_base_sha`, `mr.check_generation` and `mr.edit_version`
from that same result. Choose either merge or jump. A conflict requires a
fresh inspection before resubmission.

```sh
moonhub mr queue --branch main --json
moonhub mr merge 12 --match-head-commit "$HEAD_SHA" --target "$TARGET" --merge-base-sha "$BASE_SHA" --check-generation "$GENERATION" --edit-version "$EDIT_VERSION"
moonhub mr jump-queue 12 --match-head-commit "$HEAD_SHA" --target "$TARGET" --merge-base-sha "$BASE_SHA" --check-generation "$GENERATION" --edit-version "$EDIT_VERSION"
moonhub mr dequeue 12 --queue-entry 42
```

`mr queue` returns the active entry IDs for `dequeue`. The `merge_queue` field in a `branch-protection set --rules-file` payload accepts `true`, `false`, or an object containing `merge_method`, `build_concurrency`, `timeout_minutes`, `minimum_batch`, `maximum_batch`, `batch_wait_minutes` and `only_passing`.

## Commit identities and recovery

Use `git show -s --format=fuller <sha>` to inspect the Git author and committer.
The authorized operator is the committer for every new merge candidate and
also the author of a two-parent merge. Squash uses the pull request author's
account. MoonHub writes the account key as the Git name and uses
`ID+key@users.noreply.moonhub.invalid`. Only the key in the email is shortened
to keep the local part within 64 bytes. Independent check snapshots keep the
system identity. A still-valid candidate from before an upgrade keeps its
original metadata until invalidation. Recovery uses the exact receipt SHA.

The noreply address is local to the installation. Two installations can issue
identical IDs and account keys. Anyone can forge an address or trailer. Never
use Git Author, Committer or Co-authored-by for authentication, permissions
or merge audits. Use the stored MoonHub merger ID for attribution. The Web
UI shows the current display name and account key, for example
`Merged by Alice (@alice)`.

Rebase preserves each source author, timestamp, time zone and message bytes.
Replay requires a single parent, a UTF-8 object up to 2 MiB without NULs and
an author header value up to 32,768 UTF-16 code units. The worker reads back
the object and rejects any change to those fields before publication. Rebuilt
commits do not inherit signatures or verification status.

## Squash contributions

MoonHub builds the contribution list once, when it creates a squash candidate.
Reuse and crash recovery preserve the tested commit. A rebuild starts with the
queue entry's expected head and excludes the candidate parent and each earlier
entry's validated original source. This excludes shared commits even if a
squash or rebase changed their IDs. Reordering and removal change that prefix.

After part of the queue publishes, the worker follows the selected merged
groups from the current target back to the entry's saved target. Each link
must match the repository, branch, successful job result and MR merged SHA.
The job’s expected head SHA identifies the original source even if its branch moved.
A gap, ambiguity, unavailable Git object or more than 100 predecessors disables
automatic attribution for that candidate and logs a diagnostic without email.
An ordinary target push can cause such a gap. No schema migration is required.

The worker scans up to 100 commits in reverse topological order and limits
Git output to 512 KiB including messages. An oversized or undecodable result
skips automatic attribution. Within each commit the author precedes Git's
parsed Co-authored-by trailers. Only addresses in the form
`<positive decimal ID>+<account key>@users.noreply.moonhub.invalid` qualify.
These are unverified Git claims. The worker never searches accounts by email
or copies registration addresses. Names containing email addresses, control
characters or angle brackets are skipped. The first occurrence of each
case-insensitive address wins, excluding the main author's address. Up to 32
complete trailers fit within 4096 UTF-8 bytes. Lines that do not fit are skipped.

The generated message quotes description lines that could supply a co-author
and protects the final trailer block from Git patch dividers. The MR description
itself stays intact. The worker checks the final list with
`git interpret-trailers --parse` before creating the commit.
