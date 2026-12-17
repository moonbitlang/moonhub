# Native API migration for CLI 0.3.0

Upgrade MoonHub Server first so it supports compact run lists, then upgrade
the CLI. The URL stays `/-/api/v1`. Refresh cached MCP tool definitions before
sending writes. The GitHub compatibility API and runner protocol keep their
existing formats.

## Reading data

A nullable response field has a key even when its value is `null`. Preserve
empty descriptions, bodies and variable values. IDs, versions, page numbers
and counts are canonical decimal strings in the signed 64-bit range. Use
positive IDs and observed versions for updates. A write version of `"0"`
requests creation where supported. MR comparison version `"0"` means that no
revision exists yet. Wait for a positive version before reviewing or merging.
Native timestamps from UTC database fields use `2026-12-16T08:00:00Z`.

| Previous representation | New representation |
| --- | --- |
| Repository pending during transfer | `state: "transferring"`, `clone_url: null`, `default_branch: null`. Wait for `ready` before pushing. |
| Issue or MR author string | `author: {id, display_name}` |
| Issue `assignee_id` and `assignee` strings | `assignee: {id, display_name}` or `null` |
| MR reviewer and candidate `name` | `display_name` |
| Implicit MR issue link | `linked_issue_number` or `null`. Only `closing_issue_numbers` lists automatic closures. |
| Empty `merged_sha`, `merge_status` or `merge_error` | `null`. A pending merge job is distinct from MR status `merged`. |
| Empty check `run_number`, `conclusion` or `error` | `null` |
| Empty run, job or actual conclusion | `null` until known. A completed run has a conclusion. Jobs may also be skipped. |
| Job `attempt` and empty `reused_from` | `attempt_id` and `reused_from`, each nullable. The latter identifies the source run number. |
| Deployment review `actor_id` encoded as an array | Read `deployments[].reviews[].actor_id` as a positive decimal string or `null` when there is no actor. This applies to REST run detail and MCP run observations. |
| Empty job scheduling error | `scheduling_error: null` |
| Empty activity or inbox references | Nullable `actor_id`, `discussion_id`, `comment_id` where applicable |
| Empty discussion `reply_id` | `null` for a state change. A reply has a positive ID. |
| MCP discussion writes returning an MR | `discussion_id`, nullable `reply_id`, `resolved` and `state_version`. REST returns the discussion object. |
| MCP historical diff lacking revision context | Both formats include version, source and target SHAs, target branch, comparison, base and head SHAs, nullable commit SHA and parent count. |
| Omitted disabled branch queue | `merge_queue: null`. An enabled queue includes all settings. |
| Environment `reviewers` and separately sorted `reviewer_names` | `reviewers` contains paired IDs and display names. |
| Environment `variables` and `variable_versions` maps | `variables` is an array of objects with `name`, `value` and `version`. |
| Webhook response code `"0"` or empty completion time | Nullable `response_code` and `completed_at` |
| Empty schedule error | `last_error: null` |

Run `number` selects a repository run. The public `run_id` survives reruns and
`run_attempt` identifies the rerun. Use a job's `attempt_id` for logs. Compare
`actual_conclusion` with `conclusion` to detect tolerated failures.

MCP MR details omit reviewer collections, source SHA and the unresolved count.
MCP run details omit event context, attempt history, deployments, job environment and
scheduling error. The watch tool includes deployment approval state. Discussion
lists contain previews. Fetch a discussion by ID for the full root and paged
replies. Use readiness status and code when waiting. On `stale_version`, reload
the MR and inspect the new comparison.

## Sending requests

| Old input | New input |
| --- | --- |
| Issue assignee `"0"` | Send `null` to clear or a positive ID string to assign. Omit to preserve. CLI `--assignee 0` still clears. |
| Arbitrary REST `assigned` ignored | Use `assigned=me` or omit the filter. |
| MR draft string | Send `"draft": true` or `false`. The default is false. |
| Structured diff flags in JSON as strings | Send booleans for `ignore_tests` and `ignore_comments`. URL query parameters remain strings. |
| Shared MR action field set | Send only the fields for the action. Metadata uses `edit_version`, reviews use `version`, and discussion resolution uses `state_version`. |
| Boolean queue switch | Omit to preserve, send `null` to disable, `{}` for enabled defaults or an options object. |
| Workflow path string | `{"kind":"workflow","workflow":".github/workflows/ci.yml"}` |
| Path followed by `::job::build` or `::check::lint` | Use `kind` equal to `job` or `check`, with separate `workflow` and `name` strings. |
| Nonboolean dependency grant deletion flag | Send a JSON boolean. |

Mirror branch updates preserve an omitted branch and clear on `null`. Secret
and variable deletion still use explicit delete actions. Token issuance returns
a credential once. The CLI writes it to the requested private file and prints
only metadata. Generic `moonhub api` still passes REST data through.

Dedicated Native v1 writes use shared request types and reject unknown fields.
Remove `version` from webhook creation files. Include a positive version
on edits and deletes. Send an empty body or `{}` for ping and redelivery.
Release notes still allow 65,536 UTF-8 bytes and secret values 16,384.
Their JSON request budgets are now 512 KiB and 128 KiB respectively.

## Pagination

Start at page `"1"` and continue while `has_more` is true. Pages stop at
`"100000"`. MCP repository listings now default to the first 50 results.
Use `issue view NUMBER --page 2` or `mr view NUMBER --page 2` for the next 50
activity entries. Both forms of `ci list` now request `view=compact`, which
omits `context`. Use `ci view NUMBER --json` for the snapshot. Existing
REST clients get full runs by default or with `view=full`.

CI lists accept `page` and return `items` and `has_more`, as do native releases
and webhook deliveries. Release `per_page` remains 1 through 100. SSH key lists
remain unpaged. Log pages use `chunks`, `next_cursor`, `has_more` and `complete`.

## MCP response variants

Refresh the tool catalog to see the required fields for each success branch
and the shared tool error object. A timed-out wait returns the last observation
or `null` if the first read did not complete. A discussion list returns preview
items with up to three replies and 512 Unicode scalars per body or anchor
context. Supply a discussion ID to page through full replies.

The compact MR detail omits `source_sha`, `reviewers`, `review_candidates` and
`unresolved_discussions`. Compact run detail omits `deployments`, `attempts`,
the run's `context` and each job's `environment` and `scheduling_error`.
Use the REST detail endpoints when those fields are needed.
