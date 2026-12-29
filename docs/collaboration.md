# Repository Collaboration

Moonhub supports issues and merge requests within one repository. It uses the
existing PostgreSQL database and bare Git repositories. The Web and SSH processes
never execute submitted code; optional MR checks use the separately provisioned
Pipeline provider and Runner. Run [`moonhub migrate`](../db/README.md) before starting Web.
Upgrade both Web and SSH to the same image.

## Modules

- `gitops/`: independent MoonBit package for bounded Git subprocesses, branch
  validation, comparisons and cross-process write locks. No database or HTTP dependency.
- `repository/repository_scope.mbt`: shared repository authorization and write coordination.
- `collaboration/merge_store.mbt`, `collaboration/issue_store.mbt`: persistence models and scoped reads.
- `collaboration/merge_requests.mbt`, `collaboration/issues.mbt`: creation, transitions, reviews and validation.
- `collaboration/merge_worker.mbt`: durable merge execution and recovery.
- `collaboration/branch_protection.mbt`: branch rules and receive-side enforcement.
- `ssh/branch_protection.mbt`: authenticated pre-receive entry point.
- `web/views/merge_requests/`, `web/views/issues/`: independent page packages containing
  authenticated HTTP/CSRF handlers, escaped rendering and HTTP regression tests.

See [package architecture](architecture.md) for dependency direction and tests.

## Issues

Repository readers can view issues. Contributors can open issues and comment.
Authors and team owners/admins can edit, assign, close and reopen issues.
Assignees must be active team members. Issue numbers are repository-local and
allocated in the creation transaction. Filters support literal title matching,
status and assignment to the current user.

Edits and state changes carry an optimistic version. Stale forms cannot overwrite
newer changes. Comments and transitions are recorded in an activity log. Lists
and discussions are paginated at 50 entries. Titles are limited to 200 characters;
descriptions, comments and replies to 20,000. Content is plain text, never trusted
HTML.

An issue can be linked when creating an MR, including through the issue's
"Create merge request" link. Only issues in the same repository can be linked.
Linking alone does not close an issue. To close issues when an MR successfully
merges, add closing directives to the MR **description**, for example:

```text
Closes #123
Fixes #124, #125 and #126
Resolves: #127
```

The case-insensitive keywords are `close`, `closes`, `closed`, `fix`, `fixes`,
`fixed`, `resolve`, `resolves` and `resolved`. Use canonical positive issue
numbers from the same repository, immediately after the keyword (with optional
colon and spaces/tabs). Commas, `and`, or spaces can separate multiple numbers
on the same line. Repeat a keyword on a new line. Titles, comments, commit
messages, cross-repository references and bare `#123` mentions do not close
issues. Inline/fenced/indented code, quoted lines, escaped text and HTML comments
are ignored. An issue linked through the related-issue field is still only linked.

Closures run only after a successful merge into the MR's target branch, in the
same database transaction as merge completion. Closing/declining an MR or a
failed merge leaves issues open. Missing or already closed issues are skipped;
duplicates and recovery retries do not close or notify twice. Each closure
increments the issue's edit version, records `Closed by merge request !N.` with
the merging user, and uses the existing close notifications and webhooks.
Editing the MR description updates the directives used by the eventual merge.

MR JSON returned by the API, CLI and MCP includes `closing_issue_numbers`, an
array of canonical decimal strings parsed from the description. This is the
declaration, not a record of actual closures: entries may be missing or already
closed. Read issue status/activity to confirm completion.

When the declaration is nonempty, merge submission requires the MR's observed
`edit_version` as well as its code `version`. Description edits do not change
the code version; stale/missing metadata confirmation must not silently close
newly declared issues. Browser merge forms send both values. CLI callers pass
`--edit-version`, and API/MCP callers pass `edit_version`. MRs without closing
directives retain the existing version-only merge interface; a supplied stale
`edit_version` is always rejected.

## Merge Requests

Contributors create MRs between existing local branches with a single common
ancestor. There is at most one open MR per source/target pair. MRs support draft,
ready, closed, reopened and merged states, versioned comparison, discussion
threads, replies, resolve/reopen state, approval, requests for changes and review
withdrawal. Authors cannot approve their own work unless the target branch
explicitly permits self-approval; see [branch protection](#protection-and-concurrency).
Only team owners/admins or site administrators can merge.

MR responses from the API and MCP include `merged_by`, either an object with
a stable decimal-string `id` and current `display_name`, or `null`. Merge completion
records the authorized user in the same transaction that marks the MR merged.
The publication intent transaction rechecks each operator's permissions.
Its commit authorizes the Git update. Recovery uses the recorded operator
for a published receipt and rechecks permissions before an unpublished retry.
Readers use the stored user ID even if activity history changes. Schema 87
[backfills historical merges](../db/README.md) from unambiguous evidence.
A disabled account keeps its attribution. Missing or conflicting records leave
the merger unknown. A source revision can link a commit to an MR, but only the
exact merged SHA carries the MR's merger. Git signatures, messages and email
addresses cannot establish who authorized a merge.

Older servers omit `merged_by`. The MoonBit v1 client exposes
`MergeRequestResponse.merged_by` as `Nullable[UserSummary]?` to distinguish
omission from an explicit null. Code constructing this public struct directly
must add the field. Use `None` for legacy data, `Some(Nullable(None))` for an
unknown merger and `Some(Nullable(Some(user)))` for a known merger. Existing
clients ignore the additional JSON key.

Source and target commit IDs identify each comparison version. Branch updates
schedule a background comparison for each affected open MR. The page keeps the
saved comparison, discussion and checks available while the worker compares the
latest branch tips. Reviews apply only to the saved version and require its SHAs
to match the live branches. Inactive users and former contributors do not count
toward approval. Internal refs under `refs/moonhub/` retain reviewed objects and
are hidden from SSH clients. Draft and reopen transitions clear prior approvals.

Diffs compare the merge base to the source. Mergeability is cached per version
using Git's native merge algorithm. The worker prepares a commit from the saved
tree and verifies the live branch tips and merge gate before publishing it. Resolve conflicts locally and push again.
Required Pipeline
checks are available through opt-in branch protection, with optional automatic
`pull_request` workflows discovered from the pinned candidate merged commit; see
[MR checks](merge-checks.md). Repository managers can enable a [merge queue](merge-queue.md)
for a protected branch and choose merge commits, squash or rebase.

Each comment starts a discussion; review decisions with a nonempty body also
start one, without changing review semantics. Contributors can reply to current
or historical revisions, including after an MR closes or merges. Replies remain
on the original revision. Discussion authors, MR authors and team administrators
can resolve/reopen with an independent optimistic state version. Resolve state
records its last actor/time and survives replies, source updates and comment
deletion/restoration. Resolve never clears a changes-requested review, and
unresolved discussions do not add a merge gate.

Discussion filters and the unresolved count cover all MR revisions. Resolved
threads are collapsed in the overview with a root-text preview and stable ID;
selecting a thread opens it. Deleted roots keep an explicit placeholder. Reply
drafts are isolated by discussion and revision. The Web view uses native
disclosures and separator-based threads, with replies indented one level. Reply
and resolve/reopen actions use CSRF-protected POST forms. Overview pages show
at most 50 threads and the latest three replies per thread. Thread detail pages
show every reply in chronological pages of 50.
The database preserves original comment IDs, review decisions and deletion
tombstones. The existing activity history remains available as a secondary
disclosure. Replies and resolve/reopen events use the existing MR subscription
and delivery authorization rules. Notification links retain the discussion and
stable comment ID; the server resolves the actual reply page, including
deleted-comment placeholders. Delete/restore actions return to that same page
and comment anchor. Discussion targets and read state persist without replaying
notifications or mail at initialization.

Inline code comments start the same discussions with an immutable anchor to a
saved MR version and comparison: All changes or one commit, base/head object IDs,
old/new file paths, side, inclusive line range and saved code context. Select
1–100 consecutive displayed lines on one side within one diff hunk, using the
path on that side. Binary files, pure renames and positions without a displayed
text diff cannot accept anchors. Source updates and force pushes never relocate
an existing anchor. Replies, resolve/reopen and comment delete/restore retain
the anchor and use the existing permissions and notification rules. Review and
merge policy is unchanged.

The Changes view shows code discussions for the exact selected version and
comparison; the Discussion overview includes discussions across all revisions
and comparisons. Notification and discussion links restore the historical
Changes version and commit selection. The code-location link highlights the
anchored range. Saved context remains readable even after source updates; each
selected code line is saved with up to 120 Unicode scalars plus an ellipsis
when truncated.

Contributors can use the gutter + beside a diff line, or click, Shift-click or
drag line numbers and choose Comment on selected lines, to open the native
comment form directly below that line or range. Start discussion submits the
form; Ctrl/Command+Enter also submits from the inline editor. Cancel or Escape
closes the editor without clearing the draft. Nonempty drafts remain bound to
their original location when another range is selected and survive file
collapse. When session storage is available, drafts also survive reloads in the
same browser tab for up to 24 hours, isolated by revision and comparison.
Discard draft explicitly clears the body before a different location can be
used. The form submits the path, side, start line and end line. Validation
errors retain the submitted location and body. Discussion threads appear below
their anchored lines with replies, links to further replies and permitted
resolve/reopen controls. Repository readers can inspect discussions without a
create action. Small diffs retain their natural height. Larger diffs use
bounded scrolling.

Discussion list API responses contain 512-scalar body previews with an explicit
`body_truncated` flag. Inline anchors also preview at most 512 context scalars,
with `context_truncated` indicating omitted saved context. Single-discussion
reads retain complete root/reply bodies and the complete saved code snippet;
this keeps overview responses within the CLI response budget without losing
content.

Git output is bounded to 2 MiB with a 60-second operation timeout. Oversized diffs
require local inspection instead of exhausting the server. The Commits view and
Changes commit selector page through 100 commits at a time. Changes defaults to
the entire selected version (merge base to source); selecting a commit compares
it with its first parent. Merge commits explicitly identify
this first-parent comparison; parentless imported commits compare with the empty
tree. Commit links from the MR remain in its Changes view, preserving the
selected MR version and review context. A separate Commit details link opens the
repository commit page. Selecting another MR version
resets the commit selection to All changes.

The labeled Changes selector uses a URL-backed GET form. Long selected commit
titles wrap within the existing workspace, including on mobile.

Commit selection uses a full lowercase SHA and is validated against the saved
version's source-minus-target ancestry, including commits beyond the first page.
Commits outside that version are rejected even if they exist in the repository.
Object IDs must name commits directly; annotated tag, tree and blob IDs are not
accepted. Commit selectors and selected-commit headings use bounded previews
(2048 UTF-8 bytes for subjects and 512 for author names, plus an ellipsis when
truncated). Previews end at a complete Unicode scalar; stored Git data is unchanged.
Metadata is drained as a stream, so large subjects do not block a small diff.
Historical comparison URLs remain tied to the saved objects after branch updates
or force pushes. Reviews still apply to the entire MR version, not the selected
commit. Diffs use the existing renderer, with large files initially collapsed.

## Review Requests and Notifications

Authors and administrators can request version-bound reviews from active
contributors. Inbox combines unread updates, pending reviews and assigned Issues.
Participants may unsubscribe from ordinary updates and opt in to email. See
[notification behavior and upgrade requirements](notifications.md).

## Protection and Concurrency

Use the repository MR list's Branch protection link to protect exact branch
names. Protected branches reject all direct SSH updates, creation, force-push
and deletion, including administrator pushes. Seed a branch before protecting
it. Rules require zero or one approval. By default, authors cannot approve their
own MRs. A team owner or administrator can enable **Allow authors to approve
their own merge requests** for an exact protected target branch. Author approvals
then count toward that branch's requirement, subject to the same current-version
and contributor-access checks as other approvals. Disabling the option immediately
excludes existing author approvals, including from queued merges. Authors can
still only comment or approve; requests for changes and review withdrawal remain
available only to other reviewers. This does not grant merge or CI execution
permission, and has no effect on other branches. Existing rules remain disabled
when upgrading. Unprotected branches require no approval, but current requests
for changes still block merging. Existing branches are not protected
automatically. Protection rule changes are recorded in `repository_audit`.

Rules can also name required workflow paths. The target branch's protection
policy selects required paths; workflow content and execution use the pinned
merged source/target candidate. Every required check must
succeed for the current MR version and policy generation before merging.
Execution authorization is separate from code-review approval; ordinary
contributors cannot automatically execute new source revisions.

SSH uses a deployment-owned pre-receive hook, never a repository hook. It
revalidates key, account and repository access and rejects internal-ref updates.
SSH pushes, merges and MR state changes share a per-repository filesystem lock.
Writes wait up to 15 seconds for an existing writer. This requires local shared
storage and is not a multi-host HA deployment.

Git receive-pack skips automatic maintenance while handling a push. Before
running maintenance, stop admitting repository operations and let active reads
and writes finish. For routine compaction, disable the push hooks for the
command and retain unreachable objects:

```sh
git -C /path/to/repository.git -c core.hooksPath=/dev/null gc --cruft --no-prune
```

After an interrupted force-push, ref-event recovery may still need the old
branch tip. Wait for recovery before expiring unreachable objects, and retain
release tags and MoonHub's internal refs under `refs/moonhub/`.

For non-Docker SSH deployments, install `deploy/hooks/pre-receive` and
`deploy/hooks/reference-transaction` as executable files in a trusted directory
and supply `MOONHUB_HOOKS_PATH` and `MOONHUB_BIN` to SSH sessions.
Missing or non-executable hooks fail closed. Docker installs both automatically.

## Recovery

Before modifying Git, the job records its actor, selected version and proposed
commit. One Git ref transaction verifies the source, compares-and-swaps the
target and creates a receipt under `refs/moonhub/merges/`. PostgreSQL is then marked
merged. On restart the receipt reconciles the job even if later pushes moved the
target. A receipt mismatch fails closed for operator inspection. Stale refs,
conflicts, deleted branches and revoked merge/review permissions fail without
advancing the target. Failed jobs can be retried after refreshing and addressing
the cause; duplicate merge submissions are rejected.

Back up the database and repositories together before upgrades. Restoring only
one side can invalidate recovery receipts and review history. No destructive
cleanup or automatic repair is applied to existing data.

## Verification

The MoonBit suite covers review invalidation, competing
merges, recovery after a later target push, branch deletion, permission revocation,
repository isolation, CSRF, escaping and stale edits. The Docker/browser smoke
test runs real SSH pushes and verifies desktop/mobile layout geometry using
disposable test volumes.

```sh
moon -C moonhub_server test --target native --strip
docker build -t moonhub:collaboration .
node scripts/collaboration-smoke.cjs
```

The browser smoke requires Playwright and its Chromium browser in the host Node
module search path. `MOONHUB_COLLABORATION_IMAGE` selects an alternate image.
Its Compose project uses unique names, dynamic loopback ports and disposable
volumes; it never connects to the prepared preview's data.

Native tests use the available runner CPU capacity for parallel execution.
