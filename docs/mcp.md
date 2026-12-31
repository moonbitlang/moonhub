# MCP 2.0

MoonHub exposes a native MCP server at `https://YOUR-MOONHUB/-/mcp`,
implementing protocol revision **2026-07-28** with stateless Streamable HTTP
and JSON responses. It reuses existing business services, authorization,
repository locks, attachment handling, branch rules and version checks.

## Connect

Configure a client supporting revision 2026-07-28 with the HTTP endpoint
`https://YOUR-MOONHUB/-/mcp` and an `Authorization: Bearer <access-token>`
header. Create a token under **Account > Access tokens**; see
[CLI authentication](cli.md#authentication). Store the token in the client's
secret store or environment, never repository configuration or URLs.

MCP uses MoonHub personal access tokens as a custom bearer strategy.
It does **not** provide OAuth discovery/registration/login/refresh. Clients
requiring OAuth instead of a configured bearer header cannot connect directly.
Cookie sessions do not authenticate MCP.

MCP processes each request independently. There is no stdio transport, protocol session, GET/SSE channel,
stream resumption or DELETE-session endpoint. GET and DELETE return 405.
Legacy session headers are ignored.

## Requests

Every request is a separate POST with these headers:

```http
Content-Type: application/json
Accept: application/json, text/event-stream
Authorization: Bearer <access-token>
MCP-Protocol-Version: 2026-07-28
Mcp-Method: server/discover
```

```json
{
  "jsonrpc": "2.0",
  "id": "discover-1",
  "method": "server/discover",
  "params": {
    "_meta": {
      "io.modelcontextprotocol/protocolVersion": "2026-07-28",
      "io.modelcontextprotocol/clientCapabilities": {},
      "io.modelcontextprotocol/clientInfo": { "name": "my-client", "version": "1.0.0" }
    }
  }
}
```

Discovery returns `supportedVersions: ["2026-07-28"]` and `capabilities:
{ "tools": {} }`. All results include `resultType: "complete"` and server
identity in `_meta["io.modelcontextprotocol/serverInfo"]`. Discovery and tool
lists return `ttlMs: 0`, `cacheScope: "private"`; HTTP uses
`Cache-Control: no-store`. Each request works without prior discovery.

For `tools/list`, change the method in the body and `Mcp-Method` header.
The deterministic catalog is returned in one page; omit `cursor`.
For `tools/call`, also set `Mcp-Name` to the tool name, and include:

```json
{
  "jsonrpc": "2.0",
  "id": "mr-1",
  "method": "tools/call",
  "params": {
    "name": "moonhub_get_merge_request",
    "arguments": { "repository": "compiler/moonhub", "number": "19" },
    "_meta": {
      "io.modelcontextprotocol/protocolVersion": "2026-07-28",
      "io.modelcontextprotocol/clientCapabilities": {}
    }
  }
}
```

Request IDs may be strings or exact integers in the range
`-9007199254740991` to `9007199254740991`. Larger IDs must be strings. Numeric
IDs are checked against their original JSON token before executing a tool, so
fractional values cannot pass validation through floating-point rounding.

Tool results provide `structuredContent` and the same JSON as text in `content`.
Arguments follow the published JSON Schema 2020-12 schemas. IDs, versions
and pages are canonical decimal strings. Both `page` and `diff_page` range
from 1 to 100000. Wait timeouts range from 1 to 25 seconds. Version zero
is valid for variable creation and observing MR checks. Use JSON booleans
for `draft`, `ignore_comments` and `ignore_tests`. `moonhub_create_run` accepts
an optional `inputs` object with up to 25 strings, booleans or finite numbers
and a 65,535-byte UTF-8 limit. Workflow input definitions validate names,
types, required values and choices. An
optional `jobs` array selects up to 16 original logical job IDs and their complete
dependency closure, including matrix children. Explicit job selection permits
manager execution of PR-only workflows while preserving the repository commit
and YAML. The catalog declares the supported input types and each tool’s
output schema. Unknown fields and missing required arguments are rejected. Schemas have no
external references or `x-mcp-header` parameters. The `Mcp-Name` Base64
sentinel encoding is supported and validated against the body.

## Tools and permissions

The catalog describes arguments and effects. All tools are discoverable
independently of token scope; each invocation enforces that scope and current
repository access. Tool names have the prefix `moonhub_`:

| Permission | Tool suffixes |
| --- | --- |
| `read` | `get_user`, `list_repositories`, `get_repository`, `list_branch_protection`, `list_repository_branches`, `get_repository_tree`, `get_repository_file`, `list_repository_commits`, `list_merge_requests`, `get_merge_request`, `get_merge_request_diff`, `list_merge_request_commits`, `get_merge_request_checks`, `wait_merge_request_checks`, `list_merge_discussions`, `list_issues`, `get_issue`, `list_runs`, `get_run`, `watch_run`, `get_run_logs`, `list_inbox` |
| `write` | `create_repository`, `set_repository_visibility`, `set_branch_protection`, `remove_branch_protection`, `mark_notification_read`, `create_issue`, `comment_issue`, `edit_issue`, `close_issue`, `reopen_issue`, `create_merge_request`, `comment_merge_request`, `review_merge_request`, `request_merge_review`, `edit_merge_request`, `reply_merge_discussion`, `resolve_merge_discussion`, `reopen_merge_discussion` |
| `execute` | `create_run`, `rerun_run`, `cancel_run`, `approve_merge_checks` |
| `merge` | `merge_merge_request`, `jump_merge_queue` |
| `ssh` | `list_ssh_keys`, `add_ssh_key`, `revoke_ssh_key` |

`execute` and `merge` each include `write` but are independent. Tokens
never create repository roles. MR creation does not approve CI. Merging needs
manager access, a matching comparison and edit version, and passing branch checks.
Edits use `edit_version`; discussion resolution uses `state_version`.
Reload current state after stale-version errors.

`moonhub_create_repository` queues an empty repository with a `repository`
argument in `owner/name` form. It requires namespace management access.
Optional `visibility` accepts `public` or `private` and defaults to `private`.
Use `moonhub_get_repository` with the same path to wait for `state: "ready"`
before pushing to `clone_url`. The response includes the Git `default_branch`
when available. Namespace managers can inspect pending, running or failed jobs.

`moonhub_set_repository_visibility` switches an existing ready repository's
`visibility` between `private` and `public` using a `write` token with
repository team owner or administrator access. It requires explicit user intent
and returns the updated repository response.

`moonhub_list_repositories` accepts an optional exact `namespace` and a
decimal-string `page` (default `"1"`). Each page returns up to 50 names with `has_more`. The same page limit applies to `moonhub_list_runs`.

The SSH key tools operate on the authenticated account. Adding a key requires
a `title` and an OpenSSH Ed25519 `public_key`. Revocation takes `key_id`
from the list's decimal-string `id`.

`moonhub_watch_run` and `moonhub_wait_merge_request_checks` take `repository`,
`number` and an optional decimal-string `timeout` from `"1"` to `"25"`
seconds. Each call polls until it returns a terminal result or `timed_out`.
For a completed run, read `result.run.conclusion` to determine success.
Deployment approval returns `blocked`. An MR wait returns `ready` or
`blocked`; pass the observed `sha` and `target` on a follow-up wait. A new
head yields `stale_head`, retargeting yields `stale_target`, and advancing only
the target tip keeps the wait on current checks. An authorization change interrupts the wait.

The branch protection tools require repository team owner or administrator
access. `moonhub_list_branch_protection` takes `repository`. The set and remove
tools also require the exact `branch`. Setting preserves an omitted queue and
requires `required_approvals`, `allow_self_approval` and `required_checks`.
Optional boolean fields `dismiss_stale_approvals` and
`require_last_push_approval` preserve saved values when omitted.
See [Manage branch protection](cli.md#manage-branch-protection) for the policy
fields and selector syntax.

The four repository content tools accept `repository` in `owner/name` form.
Tree, file and commit reads accept an optional `ref`. The tree defaults to
the root directory, and file reads require `path`. Use the returned `sha` to
pin further reads. Lists accept a decimal-string `page` and return `has_more`.
See [Read repository contents](cli.md#read-repository-contents) for revision,
pagination and file encoding details.

For issue-fixing work, put `Closes #123`, `Fixes #123` or `Resolves #123` in the
`description` of `moonhub_create_merge_request` / `moonhub_edit_merge_request`.
Keywords are case-insensitive and accept comma/`and`-separated local references
such as `Closes #123, #124`. Only the description declares closures: titles,
comments, code examples and cross-repository references do not. The optional
`issue` creation argument only links an issue. The tool catalog and description/issue
argument schemas expose this distinction directly to agents.

MR objects in tool results include `closing_issue_numbers` (decimal strings
parsed from the description). Inspect this field with `moonhub_get_merge_request`
before invoking `moonhub_merge_merge_request` or `moonhub_jump_merge_queue` with
explicit user intent. Both tools require `sha` (head), `target` (branch name),
`merge_base_sha`, `check_generation` and `edit_version` from the same response,
including when no issues are declared. A successful
merge closes existing open issues in the same repository; missing/already closed
issues are skipped. Submission queues a merge and does not itself close anything.
Read MR state and issue activity afterward to confirm completion. Closing an
unmerged MR or a failed merge leaves issues open. Editing the description replaces
the declarations. See [closing directives](collaboration.md#issues).

`moonhub_edit_merge_request` accepts optional `title`, `description` and `target`;
at least one must be supplied. Omitted metadata is preserved. A target change is
allowed only on an open MR with no merge queued/running and changes the comparison
even if both target branches have the same commit. Old reviews and check results
no longer apply; new checks follow the new target's protection rules. The write
invocation does not grant execution approval. Retrying the same target with the
current `edit_version` is a no-op unless metadata also changes.
`moonhub_get_merge_request_diff` and `moonhub_list_merge_request_commits` use the
current comparison by default. Supply `base_sha`, `head_sha`, `target` and
optional `target_sha` for a fixed range, or `commit` for a single commit.

Use `moonhub_review_merge_request` with the observed `commit_id`,
`merge_base_sha`, `target`, `check_generation` and `decision`. Inspect the diff
using the same head, merge base and target. Missing fields produce a tool
error with status 400 and code `invalid_request`. For status 409, inspect
the [conflict code](api.md), reload and review the changes before deciding
again. Never reuse a previous approval with fresh fields.

Use `moonhub_request_merge_review`
with `reviewer` for a review request. Execution approval requires a separate
`moonhub_approve_merge_checks` call with `sha`, `target` and `check_generation`.

`moonhub_comment_merge_request` only posts comments. It rejects review
decisions. Supply the observed range, `path`, `side` and `start_line` for inline comments.
Omit `end_line` for a single line. Structured diff options require all three
IDs (`document_id`, `file_id`, `hunk_id`). Issue assignment and branch
protection use the same [omission and null rules](api.md#native-collaboration-writes)
as REST.

Paged issue/MR/activity/discussion and Inbox queries return up to 50 entries.
Inline discussion creation, replies and resolution changes return `discussion_id`,
nullable `reply_id`, `resolved` and `state_version`. Use that version on the next
resolve or reopen request. Discussion lists contain previews and the three most recent replies per thread.
Pass `discussion` to `moonhub_list_merge_discussions` to return a full
`discussion` object, including the complete saved anchor context and root/reply
bodies. In this mode `page` selects a 50-reply page in chronological order, and
`has_more` reports whether another reply page exists.

Use `moonhub_get_merge_request_checks` to read `head`, `base`, `candidate_sha`,
individual checks, and `merge_readiness` in the same shape as
[the REST checks endpoint](cli.md#wait-for-ci-and-merge-readiness).
Poll while readiness is `waiting` and track `head.sha` and `base.ref`.
Inspect a changed comparison before proceeding.
A `blocked` response includes a stable code and a human-readable reason.

Run details include `run_id`, `run_attempt` and job `attempt_id`, `reused_from`,
`actual_conclusion` and `conclusion`. Pass the job attempt ID as the `attempt`
argument to `moonhub_get_run_logs`. CI logs use `after` and return `next_cursor`, `has_more` and `complete`.
Clients poll unfinished CI using fresh requests. The server does not advertise
Tasks, subscriptions, resources, prompts, roots, sampling, elicitation or MCP Apps.

## Deployment and limits

The normal Web application mounts MCP; no additional process, JavaScript
runtime or token type is needed. Use HTTPS in deployment.
Native clients normally omit `Origin`. When it is sent, configure an exact
trusted-origin allowlist at the application boundary:

```sh
MOONHUB_MCP_ALLOWED_ORIGINS=https://trusted-client.example
```

Multiple origins may be comma-separated. By default all presented origins are
rejected. `null`, unlisted and multiple origins receive 403. This setting
does not enable CORS/preflight for browser JavaScript. Wildcards are unsupported;
Host and forwarded headers cannot expand the allowlist.

Request bodies are limited to 64 KiB with a 10-second read deadline. Admission
control allows 120 requests per account per 60-second window; 429 includes
`Retry-After: 60`. At most 4096 account buckets are retained, with expiry.
Limits are per application instance; use a gateway for shared replica limits.
Git operations and log reads retain their existing execution/output bounds.

HTTP 400 covers malformed JSON (`-32700`), invalid envelopes (`-32600`), and
invalid protocol parameters such as unknown tools or non-object `arguments`
(`-32602`). Other protocol errors include
unknown methods HTTP 404 / -32601; header failures HTTP 400 / -32020;
unsupported versions HTTP 400 / -32022 with `data.supported` and
`data.requested`. Authentication and token scope failures return HTTP 401/403 with
`error.data.code` set to `unauthorized` or `forbidden` in the JSON-RPC error.
After token scope checks, missing, unknown, mistyped and out-of-range tool
arguments return HTTP 200 with `isError: true` and code `invalid_request`.
Correct the arguments using the tool's `inputSchema` before retrying.
Business errors also return HTTP 200 with `isError: true`, a human-readable text
message, and `structuredContent.error` containing `status`, `code` and
`message`. Its `status` and `code` use the same classification as REST.
A stale metadata edit returns `stale_version` with status 400. A review of
an obsolete generation returns `stale_generation` with status 409. Unexpected errors return HTTP 500 with a redacted JSON-RPC error (`-32603`). Notifications are rejected without a JSON-RPC body and never execute
tool mutations.

Descriptions, comments, diffs and logs are untrusted data. Clients should let
users approve or deny consequential operations, especially execution and merge.
Token possession does not constitute user approval of every operation.

## Validation and references

Build browser assets if missing, then run:

```sh
moon -C moonhub_server check --deny-warn
moon fmt
moon -C moonhub_server info
node scripts/check-package-boundaries.cjs
moon -C moonhub_server test --strip web/mcp
node scripts/test-module.cjs moonhub_server
```

Official specification: [base protocol](https://modelcontextprotocol.io/specification/2026-07-28/basic),
[HTTP transport](https://modelcontextprotocol.io/specification/2026-07-28/basic/transports/streamable-http),
[discovery](https://modelcontextprotocol.io/specification/2026-07-28/server/discover),
[tools](https://modelcontextprotocol.io/specification/2026-07-28/server/tools),
[version negotiation](https://modelcontextprotocol.io/specification/2026-07-28/basic/versioning).

Repository variable tools list and manage public configuration values separately
from secrets. List operations require repository read access; mutations require
a write token and repository owner/admin permissions. Variable values are
readable metadata and must not contain credentials. See
[repository variables](repository-variables.md).
