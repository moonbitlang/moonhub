# REST API contracts and namespace policy

See the [native API migration guide](native-contract-migration.md) for CLI 0.3.0 and the corresponding server changes.

MoonHub assembles two independent REST applications. They share business
services, repository authorization and locks; they do not alias each other.

| Prefix | Contract | Credentials and errors |
| --- | --- | --- |
| `/-/api/v1` | MoonHub native API for the CLI and integrations | Bearer account tokens or explicitly delegated repository tokens where supported; `{ "error": { "code": "...", "message": "..." } }` |
| `/api/v3` | The supported GitHub Enterprise REST subset below | Account tokens for supported reads/releases, live job credentials for explicitly granted job capabilities; `{ "message": "..." }` |

Both return JSON with `Cache-Control: no-store`, including unknown routes.
Browser cookies never authenticate REST requests. Native IDs and counters use
decimal strings. GitHub metadata uses numeric IDs and GitHub field names.
Native validation errors use 400; compatibility validation errors use 422.
Authentication, permission, hidden-resource and conflict errors use 401, 403,
404 and 409 respectively. Unsupported routes return 404 rather than falling
through to the browser application.

Release lists in both protocols default to `page=1&per_page=30`. `page`
must be a canonical decimal integer from 1 through 100000; `per_page` must be
from 1 through 100. Values are validated as Int64 before conversion to Int32,
so values such as `4294967297` cannot wrap into a valid page or page size.
Invalid or overflowing inputs use each protocol's validation status and error
format above. Native release lists include `items` and `has_more`; GitHub lists retain
their array and next-page `Link` header.

## Native collaboration writes

Omitting repository visibility creates a private repository. Issue and MR
descriptions default to an empty string on creation. MRs default to ready for
review (`draft: false`). Edits preserve omitted fields. An empty description
clears the text. For issue assignment, omit `assignee` to keep the current
value, send `null` to clear it or send a positive decimal ID string to assign.

Send `version` and `body` to the MR comment action. Only the review action
accepts `decision`, and its optional `body` defaults to an empty string.
An inline comment also requires `path`, `side` and `start_line`. The end line
defaults to the start. Structured diff options require the complete tuple of
`document_id`, `file_id` and `hunk_id`.

Branch protection updates preserve an omitted `merge_queue`. Send `null` to
disable it or an object to configure it. An empty object enables the default
policy. Queue numbers accept positive integers and decimal strings.

## Native v1 route inventory

Paths below are relative to `/-/api/v1`; `R` means `/repos/OWNER/REPO`.
The named actions are the bounded operations described in [CLI](cli.md),
[deployment environments](deployment-environments.md) and related feature docs.

| Methods | Paths and operations |
| --- | --- |
| GET | `/user`; `/repos`; `R` |
| POST | `/repos` (create); `R/access-tokens` (delegate) |
| GET, POST | `/user/ssh-keys`; POST `/user/ssh-keys/ID/revoke` |
| GET | `R/branches`, `R/tree`, `R/file`, `R/commits` |
| GET, POST, DELETE | `R/branch-protection` |
| GET, POST | `R/issues`; GET `R/issues/NUMBER`; POST its edit/close/reopen/comment actions (edit includes assignee) |
| GET, POST | `R/mrs`; GET `R/mrs/NUMBER`, its checks/diff/discussions; POST its edit/close/reopen/draft/ready/comment/review/approve-checks/merge/request-review/inline-comment/reply/resolve-discussion/reopen-discussion/delete-comment/restore-comment actions |
| POST | `R/attachments` |
| GET | `/inbox`; POST `/inbox/NUMBER/read` |
| GET, POST | `R/hooks`; POST `R/hooks/ID`; POST its ping/delete; GET deliveries/detail; POST delivery redelivery |
| GET, POST | `R/mirrors`, `R/mirrors/ID`. GET `R/mirrors/ID/history`. POST `initialize-host`, `confirm-host`, `sync` or `delete` under `R/mirrors/ID` |
| GET, POST | `R/dependency-grants` |
| GET | `R/environments`; POST `R/environments/NAME`, its delete, variables/NAME and secrets/NAME |
| POST | `R/runs/NUMBER/deployments/JOB`; `R/dispatches` |
| GET | `R/variables`, `R/secrets`; POST their NAME and NAME/delete paths |
| GET, POST | `R/runs`; GET `R/runs/NUMBER`, `R/runs/NUMBER/logs/ATTEMPT`; POST cancel/rerun actions |
| GET, POST | `R/schedules` |
| GET, POST | `R/releases`; GET `R/releases/ID` |
| POST | `R/releases/ID/assets?name=FILE&label=LABEL`; `R/releases/ID/publish` |
| GET, POST | Job Git protocol: GET `R/git/info/refs?service=git-receive-pack`; POST `R/git/git-receive-pack` |

Job Git is a separate binary protocol carried on native platform paths. It
requires a live repository-bound job credential with `contents: write`, not an
account token, and retains protected-ref checks and execution reauthorization.
It is unavailable under v3.

`GET R/runs` and `GET R/runs?view=full` return full runs with `context`.
Use `view=compact` to omit that field and retain the identity, workflow,
branch, commit, creation time, status and conclusion. Both views return
`items` and `has_more` in descending run number order. Other views return 400.
`GET R/runs/NUMBER` includes context. Reruns accept an optional boolean
`failed_only` that defaults to false.

Run details expose `status`, nullable `conclusion` and, for jobs, nullable
`actual_conclusion`, `attempt_id` and `scheduling_error`. Log chunks identify
the step with `step`. [Browser polling](pipelines.md) shares these fields.

Pipeline writes use the shared v1 request types and reject unknown fields.
Manual run creation uses the shared dispatch decoder to preserve numeric literals.

| Request | Wire rules |
|---|---|
| `SetDependencyGrant` | Send `kind`, `target`, `ref` and `version`. Credential may be omitted or null. Deletion defaults to false. |
| `SetEnvironment` | Send `version` and `reviewers`. Only creation (version `"0"`) permits omitting `environment_id`. Reviewer IDs accept positive safe integers as well as canonical decimal strings and serialize as strings. |
| `DeleteEnvironment` | Send `environment_id` and a positive version string. |
| `SetEnvironmentValue` | Send `environment_id`, `version` and `value`. A null value deletes the variable or secret. |
| `DeploymentReviewRequest` | Send `environment_id`, positive `policy_version` and `decision`. |
| `RepositoryDispatch` | Send `event_type`. Omitted `client_payload` and `request_id` default to an empty object and empty string respectively. Neither accepts null. |
| `SetSchedule` | Omitted `enabled` defaults to false. |

Run lists and the `activity` in `GET R/issues/NUMBER` and `GET R/mrs/NUMBER`
accept a canonical decimal `page` from 1 through 100000, defaulting to 1.
Each page contains up to 50 entries. Follow `has_more` to continue.

Native writes reject unknown fields. Webhook creation rejects `version`.
Edits and deletes require a positive version string. Ping and redelivery
accept an empty body or `{}`. See [webhooks](webhooks.md).

Native release creation allows a 512 KiB JSON request for up to 65,536
UTF-8 bytes of release text. Secret writes allow a 128 KiB request for up to
16,384 UTF-8 bytes of value. These request limits include JSON escaping.
Neither value can contain NUL. Secret creation requires a nonempty value.
Omit it on update to keep the saved value. An explicit empty string or
`null` is invalid. Variables accept empty strings. Use version `"0"` to
create a variable or secret and a positive version to update or delete it.

Native release creation accepts `tag`, `target`, `title`, `body`, `draft`,
`prerelease`, `latest`; creation defaults to a draft. Publication accepts
`{ "latest": true }`. Metadata uses `id`, `tag`, `commit_sha`, `title`, `body`,
`draft`, `prerelease`, `revision`, `author`, timestamps, `web_url` and `assets`.
Asset metadata uses string IDs/sizes, `name`, `label`, `media_type`, `digest`
and `created_at`. Lists return `{ "items": [...] }`. These operations require
native account credentials and return the native error envelope; job credentials
cannot authenticate them. Publishing only triggers workflows when the account
token also grants execution authority.

### Push mirrors

All [push mirror](mirrors.md) requests require repository management access
and an account token with `read` for GET or `write` for POST. Delegated repository
tokens and job credentials cannot manage mirrors. GET `R/mirrors` returns
`{ "items": [...], "can_write": true }`. The boolean indicates whether the
current credential also permits writes.

Create a disabled mirror with POST `R/mirrors` and a JSON body such as
`{ "url": "git@github.com:org/demo.git", "branch": "main" }`.
Omit `branch` or set it to `null` for all branches and tags. A single branch
excludes tags and requires `force_push` and `prune` to be false. Both default to
false. POST `R/mirrors/ID` takes `version` and at least one of `url`, `branch`,
`active`, `force_push` or `prune`. Omitted settings keep their previous values.
Changing the host or port clears trust and requires `active: false`.

GET `R/mirrors/ID` and successful writes except deletion return the current
mirror with its settings, `id`, `version`, SSH `public_key`, trusted
`fingerprints`, pending `host_check` or `null`, `status`, `attempts`, `error`,
`last_success_at` and `next_attempt_at`. Private keys stay on the server.
GET `R/mirrors/ID/history` returns `items` with the ten most recent attempts,
newest first. Each has `status`, `error`, `started_at` and `completed_at`.

Every POST on an existing mirror requires its current decimal-string `version`.
Reload on a stale version (400). For a disabled mirror, POST
`R/mirrors/ID/initialize-host` with `{ "version": "1" }`. Check **all**
`host_check.fingerprints` against a trusted source. Only on a match, POST
`R/mirrors/ID/confirm-host` with that version and `host_check.challenge` in the
`challenge` field. The challenge expires after ten minutes or another scan.
Confirmation increments the version and leaves the mirror disabled. Grant the
public key write access at the destination before setting `active` to true.
POST `R/mirrors/ID/sync` with the version to queue an enabled mirror, or POST
`R/mirrors/ID/delete` with the version to remove it and receive `{ "ok": true }`.

## GitHub v3 route inventory

Paths below are relative to `/api/v3`; `R` means `/repos/OWNER/REPO`.
This is a bounded compatibility subset, not the full GitHub API.

| Methods | Paths |
| --- | --- |
| GET, POST | `R/releases` |
| GET | `R/releases/latest`, `R/releases/tags/TAG` |
| GET, PATCH, DELETE | `R/releases/ID` (deletion is draft-only) |
| POST | `R/releases/ID/assets?name=FILE&label=LABEL` |
| GET, DELETE | `R/releases/assets/ID` (octet-stream GET downloads bytes) |
| GET | `R/release-assets/ID/download` |
| POST | `R/check-runs` |
| PATCH | `R/check-runs/ID`, `R/pulls/NUMBER` (title/body only) |
| GET | `R/commits/SHA/check-runs` |
| GET | `R/actions/workflows/FILE/runs` |
| GET | `R/actions/runs/ID/jobs` |
| GET | `R/actions/runs/ID/artifacts` |
| GET | `R/actions/artifacts/ID/zip`, `R/actions/artifacts/ID/archive?sig=CAPABILITY` |

See [releases](releases.md), [job APIs](github-actions.md) and
[artifact cross-run downloads](artifact-v4.md#cross-run-downloads) for exact
fields, credentials, scope restrictions and pagination. Native settings,
collaboration, manual execution, dispatch and scheduling routes are absent.
All generated compatibility API links point to `/api/v3`.

Check writes accept optional `name`, `head_sha`, `status`, `conclusion` and
`output`. Creation requires a nonempty name and the current job commit.
Omitted fields preserve existing values on update. An explicit empty
`conclusion` can clear it when moving back to `queued` or `in_progress`, while
a nonempty conclusion completes the check.
An `output` object requires `title` and `summary`, accepts optional `text`, and
replaces the entire previous output. Check names remain immutable and output
is bounded and redacted by Runtime. Check list and artifact list responses
retain numeric `total_count` and numeric IDs. Artifact filtering and pagination
count only ready, unexpired artifacts; download capabilities remain bound to a
live authorized job credential.

The jobs endpoint takes the public run `ID` (`GITHUB_RUN_ID` inside a job).
It accepts an account token with `read` and repository access, or a live job
credential for that repository with `actions: read`. `filter` defaults to
`latest`, the only supported value. The response contains `total_count` and a
`jobs` array with `id`, `run_id`, `name`, `status` and `conclusion`. Names
include expanded matrix values. Failed jobs retain their actual `failure`
conclusion even when `continue-on-error` lets the workflow proceed. Unfinished
jobs have a null conclusion. `page` starts at 1, `per_page` defaults to 30 and
accepts 1–100, and the `Link` header supplies `rel="next"` when more jobs remain.

The runner sets `GITHUB_API_URL` and `github.api_url` to `/api/v3`. Its job Git
push URL remains `/-/api/v1/repos/OWNER/REPO/git`. `gh` uses the enterprise v3
prefix. `/api/graphql` retains only the `RepositoryReleaseByTag` lookup required
by `gh`. Actions Artifact/Cache Twirp RPC, blob capabilities, OIDC, runner
machine APIs, MCP, ordinary Git Smart HTTP and browser sessions retain their
own mounts and authentication.

## Migration from the shared mounts

Upgrade the server, native CLI and runner together. Move GitHub-shaped release,
Checks, Pull Request and Actions callers to `/api/v3`. Move native settings,
Issues/MRs, execution and schedule callers to `/-/api/v1`. The old cross-mounted
routes are removed. For native release callers, change `tag_name` to `tag`,
`target_commitish` to `target`, `name` to `title`, and PATCH publication to POST
`/releases/ID/publish`. Consume string `id` and `size`, and `web_url` instead of
`node_id` and `html_url`. Native create/upload responses use 200.

## Reserved namespaces

`domain.reserved_namespace` is the single admission policy for system-owned root
names: `-`, `assets`, `api`, `twirp`. `-` separates platform routes (`/-/` and
`/OWNER/-/`); `assets` owns browser assets; `api` owns GitHub REST/GraphQL;
`twirp` owns upstream Actions RPC. New platform routes must live under `/-/`.
Accounts and personal/organization namespaces cannot use these names.
Repository identity parsing, creation/import/registration and transfer reject
these owners before provisioning resources. The same words remain valid
repository names beneath an ordinary namespace, for example `alice/api`.
The name `-` is also prohibited as a repository name.

### Reserved namespace recovery

Database initialization and the current-schema check refuse to proceed if any
existing namespace, account (including disabled accounts), or live pending
account invitation uses a reserved name. The error lists conflicts and links
here. This check runs before upgrading an existing schema, on an already current
schema and on both database backends. It leaves identities, repository rows,
IDs and Git data intact; it does not rename or delete them automatically.

Before upgrading, back up the database and repository storage together. Finish
or cancel active provisioning, transfers and executions first, and let cleanup
and notification delivery finish. Transfer repositories out of each conflicting
namespace to an ordinary namespace using the previous release's business
transfer operation, through **Settings > Danger Zone > Transfer**.

The four colliding compatibility mounts also intercept repository settings pages.
For those repositories, use a private maintenance checkout of the previous
release: omit its four `ctx.mount` registrations for `/api/v3`, `/api/graphql`,
ArtifactService and CacheService in `web/app.mbt`. Keep the previous release's
validators and all browser authentication/CSRF/transfer handlers. Build with
`moon -C moonhub_server build --strip`, bind only to `127.0.0.1`, and keep public proxies,
SSH services and providers stopped. This makes the existing authenticated
transfer UI reachable without changing repository identities by hand. Never
deploy this temporary composition as the normal public service.

The supported transfer updates storage and
attachment/notification links while preserving repository IDs. Confirm browser,
Git, releases and attachments work at the new names. Update clone remotes and
external integrations that identify repositories by their old paths.

Stop every Web/SSH/worker process before the final database maintenance. Rename
each now-empty conflicting namespace (`team.name_key`) and each conflicting
account (`user.name_key`) to unique allowed names. For a personal namespace,
use the same new name for its account and namespace. Preserve IDs and memberships. Revoke live pending account invitations with
conflicting names, and reissue them using allowed names; update root invitation
configuration if needed. Inspect the user's remaining old personal namespace
directory and keep the backup; do not move repositories by editing only SQL.
Account usernames are normally immutable, so this offline rename is an explicit
upgrade recovery operation. Revoke affected sessions and notify affected users
of their new login name.

Run initialization again and confirm the conflict check passes before restarting
services. If a repository cannot be transferred with the previous release,
restore the backup and complete recovery before enabling the upgrade. Never
delete a populated namespace or disable this check to finish an upgrade.
