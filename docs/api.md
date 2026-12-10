# REST API contracts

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

Native release creation accepts `tag`, `target`, `title`, `body`, `draft`,
`prerelease`, `latest`; creation defaults to a draft. Publication accepts
`{ "latest": true }`. Metadata uses `id`, `tag`, `commit_sha`, `title`, `body`,
`draft`, `prerelease`, `revision`, `author`, timestamps, `web_url` and `assets`.
Asset metadata uses string IDs/sizes, `name`, `label`, `media_type`, `digest`
and `created_at`. Lists return `{ "items": [...] }`. These operations require
native account credentials and return the native error envelope; job credentials
cannot authenticate them. Publishing only triggers workflows when the account
token also grants execution authority.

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
| GET | `R/actions/runs/ID/artifacts` |
| GET | `R/actions/artifacts/ID/zip`, `R/actions/artifacts/ID/archive?sig=CAPABILITY` |

See [releases](releases.md), [job APIs](github-actions.md) and
[artifact cross-run downloads](artifact-v4.md#cross-run-downloads) for exact
fields, credentials, scope restrictions and pagination. Native settings,
collaboration, manual execution, dispatch and scheduling routes are absent.
All generated compatibility API links point to `/api/v3`.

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
