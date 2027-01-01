# Collaboration CLI

The published `moonhub` executable is a remote collaboration client.
`auth`, `repo`, `ssh-key`, `mirror`, `mr`, `issue`, `ci`, `secret` and `inbox` connect to the Web
service through `/-/api/v1`. They do not open the server database. Existing Web startup,
Runner/provider and administration commands belong to the separate
`moonhub_server` executable.

These commands document the MoonHub product. Development and CI for this source
repository use GitHub; see [repository CI](github-ci.md). Workflow
examples below refer to files in the repository being operated on.

## Command options

Use `--server`, `--token-file`, `--allow-http` and `--json` before the command
group, between the group and action, or after the action. Put all other
options after their action, as in `moonhub --json mr list -R owner/demo --status open`.

Use `moonhub --version` or `moonhub -V` to print the CLI version. See the
[client upgrade table](api.md#upgrading-merge-request-clients-for-schema-88)
for MR commands. Use `--commit` to select a commit within an MR.

Run `moonhub help mr merge` or `moonhub mr merge --help` to see the action’s
options and an example. Invalid syntax exits with code 2 before credential
lookup or HTTP requests. For structured parse errors, pass `--json` as a
separate argument before the `--` separator.

## Authentication

With a current MoonBit toolchain installed, run the published Wasm client directly:

```sh
moonx hackwaly/moonhub/cmd/moonhub@latest --help
moonx hackwaly/moonhub/cmd/moonhub@latest auth setup --server https://moonhub.example
moonx hackwaly/moonhub/cmd/moonhub@latest auth login \
  --server https://moonhub.example --token-file /path/to/moonhub.token
moonx hackwaly/moonhub/cmd/moonhub@latest auth status --json
moonx hackwaly/moonhub/cmd/moonhub@latest mr list --repo OWNER/NAME
```

For the shorter commands below, Bash and Zsh users can define:

```sh
alias moonhub='moonx hackwaly/moonhub/cmd/moonhub@latest'
```

`@latest` refreshes the registry version; use `@0.3.0` for a reproducible version.
Running without arguments or with `--help` shows setup instructions. When the
server or token is missing, the client explains how to create an access token,
sign in and verify the saved credentials; a configured server supplies the
concrete token-settings URL.
For a trusted local HTTP server, pass `--allow-http` to `auth setup`; the
generated login and verification commands retain that option. HTTPS setup
does not suggest enabling HTTP.
The native executable published by the `moonhub` module uses the same
credentials, environment variables, commands and exit codes as the Wasm client.
Git must be installed when inferring `--repo` from the current repository. For `--repo` and
`MOONHUB_REPOSITORY`, use the exact `OWNER/NAME`, such as the `full_name` from
`repo view --json`. When copying a path from a Git clone URL, remove its final
transport `.git` suffix. The published entry point is a remote client;
server and administration commands use `moonhub_server`.

To build and check the client from source:

```sh
moon -C moonhub build --target wasm --strip --deny-warn cmd/moonhub
moon -C moonhub test --target wasm --strip --deny-warn cli
moon -C moonhub_domain test --target wasm --strip --deny-warn
moon -C moonhub_diff_protocol test --target wasm --strip --deny-warn
node scripts/cli-wasm-smoke.cjs
```

### Interactive Device Code login (RFC 8628)

For interactive local, SSH, container or WSL sessions, sign in without creating
or copying a token file manually:

```sh
moonhub auth login --server https://moonhub.example
```

By default, Device Code login requests least-privilege `read,write` permissions
with a 30-day expiry. To request additional permissions or customize the expiry
(1–90 days) and device label:

```sh
moonhub auth login --server https://moonhub.example \
  --scopes read,write,execute \
  --expires-days 14 \
  --device-name workstation
```

The CLI prints a verification URL (`/-/device`) and an 8-character code
(`XXXX-XXXX`). Open the URL in your browser, sign in if needed, review the
client name, device label, requested permissions and lifetime, and click
**Approve** (or **Deny**). The server never auto-approves on `GET` and enforces
CSRF protection, the 20-token per-account quota and rate limits. Once approved,
the server mints a standard `mh_...` access token stored in **Account > Access
tokens** (`/-/settings/tokens`), and the CLI saves it to `auth.json` with the
same atomic `0600` credential storage used by `--token-file`.

### Token-file login and automation

Create an access token in **Account menu > Access tokens** (`/-/settings/tokens`).
Give it a name, permission and an expiry of 1–365 days (default 30). The secret
is displayed only in the creation response; list pages never display it again.
The database stores its SHA-256 hash. Each account supports up to 20 active tokens.
Token authentication rechecks active account state, expiry, revocation and current
repository permissions on every request. Revoke a token from the same settings page.
Successful password recovery revokes every access token for that account alongside
its existing sessions. Other accounts' tokens remain valid.

| Permission | Allows |
| --- | --- |
| `read` | View MR/Issue/run/Inbox data and CI logs |
| `write` | Read plus collaboration mutations, reviews and marking notifications read |
| `execute` | Write plus starting/rerunning/cancelling CI and approving MR check execution |
| `merge` | Write plus submitting an MR merge |
| `ssh` | Read plus registering, listing and revoking your account's SSH keys |

Execution and merge permissions are independent. Tokens do not grant repository
roles: a contributor with a merge token still cannot merge without existing
manager authorization. Required approvals and SHA-bound checks still apply.
MR creation through a write token does not implicitly approve execution; use an
execute token for **approve-checks**. Existing authorization from an actual manager
Git push remains valid under the MR check policy.

Save the token to a private file, then sign in:

```sh
chmod 600 /path/to/moonhub.token
moonhub auth login --server https://moonhub.example --token-file /path/to/moonhub.token
moonhub auth status
moonhub auth logout
```

Login checks the destination before contacting the server. After verifying the
token, it creates the credential directory if needed, checks it again and
replaces the credential file atomically. Login, saved credential reads and
logout reject symlinks, Windows junctions and regular files at the `moonhub`
directory path. This includes dangling links. Keep the configuration root
private. The Wasm filesystem API cannot prevent another process from replacing
the directory between a check and the next file operation.

On Linux and macOS the CLI uses `$XDG_CONFIG_HOME/moonhub/auth.json`, falling back
to `$HOME/.config/moonhub/auth.json` when `XDG_CONFIG_HOME` is unset or empty.
The filesystem resolves symlinks in the parent path before any following `..`.
The `moonhub` directory uses mode `0700` and the file uses `0600`.
Explicit server and token credentials bypass saved state, so login can repair a
damaged credential file without first reading it.
Logout removes the local plaintext file and succeeds if the directory or file
is already missing. Revoke the token separately on the server.

For automation, use `MOONHUB_SERVER` and `MOONHUB_TOKEN`, or `--token-file`, without
saving credentials. Both `auth login` and `auth status` report the presenting
token's granted permissions and expiry (as text and under `token` in `--json`),
never echoing the token itself. Pass `--require merge,ssh` to fail up front if
the token lacks any required permission before saving credentials or starting a
workflow. Tokens are never accepted as command-line values. Saved tokens
are used only for their saved server origin. HTTPS is required by default;
`--allow-http` explicitly enables trusted local development. Redirects are rejected,
not followed with credentials. Requests have a 30-second deadline and bounded
responses. Browser session cookies cannot authenticate the JSON API.

### Windows

Use the native executable or run the Wasm client with `moonx` from Command
Prompt or PowerShell. Neither requires WSL, Git Bash or an additional shell.
Both clients share one login. Save the token to a private UTF-8 file.
This PowerShell example signs in with `moonx` and uses the same login with
the native executable.

```powershell
moonx hackwaly/moonhub/cmd/moonhub@latest auth login --server https://moonhub.example --token-file .\moonhub.token
moonx hackwaly/moonhub/cmd/moonhub@latest auth status --json
moonhub auth status --json
moonhub attachment upload -R owner/demo --file ".\项目 文档\报告.pdf"
```

Windows uses `moonhub\auth.json` under the first available root below.
Empty variables are skipped. Use an absolute path such as `C:\Users\alice\config`
or `\\server\share\config`. A relative path, `C:config`, `\config` or an
incomplete UNC path stops the command.

1. `%XDG_CONFIG_HOME%`
2. `%LOCALAPPDATA%`
3. `%USERPROFILE%\AppData\Local`
4. `%APPDATA%`
5. `%HOME%\.config`

On Windows, both `auth.json` and files created by `auth token create --output`
inherit their parent directory's access control list (ACL). The CLI stores
tokens in plaintext. Check who can read the destination directory before
saving a token, especially on a shared drive.

```powershell
$env:XDG_CONFIG_HOME = "$env:USERPROFILE\My Config"
moonhub auth login --server https://moonhub.example --token-file .\moonhub.token
moonhub auth token create -R owner/demo --name review --permission read `
  --minutes 60 --output .\review.token
```

If you use Git Bash, prevent it from converting API paths into Windows paths
with `MSYS_NO_PATHCONV=1 moonhub api GET /user`. Repository paths, Git refs
and API URLs always use forward slashes.

### Input files

Save text as UTF-8. CRLF is supported. Convert UTF-16 files to UTF-8 before
using them. Size limits include any byte order mark (BOM).

| Input | Handling |
| --- | --- |
| Token and SSH public key | Remove one leading UTF-8 BOM and trim surrounding whitespace |
| API, CI inputs, webhook and branch protection JSON | Remove one leading UTF-8 BOM before parsing |
| MR, issue and release bodies, secret and variable values | Preserve the BOM, whitespace and line endings |
| Attachment and release asset uploads | Send the original bytes and use the local filename by default |

## Issue a short-lived repository token

Use an account token on a trusted runner to issue a token for a single
repository. Pass only the new file to the agent.

```sh
moonhub auth token create --repo OWNER/NAME --name review \
  --permission read --minutes 60 --output /private/agent.token --json
moonhub repo file README.md --repo OWNER/NAME --token-file /private/agent.token
```

The CLI reports metadata on stdout. New files use mode `0600` on Unix.
On [Windows](#windows), the file inherits the destination directory's ACL.
The output path must not already exist. The token expires after 1–1440
minutes, capped by its parent's expiry. Revoking the parent or deleting the
repository invalidates the token. The token can also be revoked in
**Account > Access tokens**. Its repository access still depends on the
issuing account's current access.

If the CLI cannot create the output file, it exits 2 (`invalid_input`) before
requesting a token. If the server issues a token and the write fails, the CLI
exits 1 (`token_write_failed`) and tries to remove the incomplete file. The
error gives the token ID without revealing the token. Revoke that ID in
**Account > Access tokens** before trying again. The CLI never retries issuance
automatically.

Repository tokens start with `mhr_`. They support repository metadata and
content reads, MR reads, and issue reads. The `write` permission additionally
allows issue mutations, with inline image uploads available only to account
tokens. Use a repository token directly through `--token-file` or
`MOONHUB_TOKEN`. Account sign-in, token issuance, MR mutations, repository
administration, CI execution, HTTPS Git and MCP require their usual account
credentials.

`POST /-/api/v1/repos/OWNER/NAME/access-tokens` accepts `name`,
`permission` (`"read"` or `"write"`), and `minutes` as a decimal string.
It returns `id`, `repository`, `permission`, `expires_at` (UTC), and the
one-time `token` value. Store that value privately.

## Repository and output

| Command | Repository selection |
| --- | --- |
| `repo create OWNER/NAME` | Required positional argument, even inside a checkout |
| `repo view [OWNER/NAME]` | Optional positional argument, with inference |
| `repo branches`, `tree`, `file`, `log` and other repository actions such as `mr list` | `-R OWNER/NAME` or `--repo OWNER/NAME`, with inference |
| `auth token create` | Requires `-R`, `--repo` or `MOONHUB_REPOSITORY`. Git inference is disabled |
| `repo list`, other account commands, `inbox`, `api` | No repository argument |

An explicit name takes precedence over `MOONHUB_REPOSITORY`. Empty or invalid
names are errors. For commands that support inference, if neither is set, the client checks
`origin` push URLs first, then the fetch URL, and accepts only a remote whose host
matches the configured server. It supports SSH URLs, SCP-style Git URLs and HTTP
Git URLs. It does not infer another server from a Git remote or change remotes.
Use Git or explicitly pass `mr create --push` to publish the source branch
before creating an MR. Git uses its own credentials for the configured remote. Development of MoonHub itself uses
the GitHub remote described in [repository CI](github-ci.md).

Add `--json` for machine-readable output. Dedicated commands validate known
response fields and retain additional fields, including nested fields and
variable values. Secret commands return only metadata or a deletion
acknowledgement. Token creation prints public metadata and writes the token
to the requested private file. Mirror and webhook output excludes fields
named `secret`, `private_key` or `token`. Mirror public-key output contains
only the public key. The general `api` command passes through dynamic JSON.

Resource IDs, versions and cursors use canonical decimal strings. Use
`--page` with a number from 1 through 100000, without leading zeros.
Issue and MR activity, inbox and CI results start on page 1 with up to
50 entries. When `has_more` is true, request the next page.

```sh
moonhub issue view 2 --page 2 --json
moonhub mr view 4 --page 2 --json
moonhub ci list --page 2 --json
```

Both text and JSON output for `ci list` use the compact view. Run
`moonhub ci view 42 --json` to read the full context, including variables.
Text output for `issue list` requests `view=compact` (omitting descriptions),
while `issue list --json` keeps the full issue payload.
The client limits each response to 8 MiB. Human-readable lists strip
terminal control characters from repository content.

Webhook settings and branch protection files reject unknown fields before
sending a request. Omit `version` when creating a webhook and include its
current positive version string when editing. See [webhooks](webhooks.md).

Use `ci run --inputs-file FILE` for a UTF-8 JSON object containing up to 25
strings, booleans or finite numbers. The file, the encoded inputs object and
the resolved inputs after workflow defaults each have a 65,535-byte limit.

`ci run --jobs build,test` selects up to 16 logical job IDs and their complete dependency
closure, including all matrix children. Use `--jobs 'build[1],build[3]'` to select
exact rows of a static matrix in their original expansion order, starting at 1.
A logical dependency on `build` still includes every row. Giving both `build`
and `build[1]` explicitly is an error. Dynamic matrices use logical selection.
Explicit selection lets a repository manager run a PR-only workflow without
adding `workflow_dispatch` or changing Git refs. Omitting `--jobs` retains the
normal dispatch requirement.
The saved source YAML and commit are unchanged; reruns retain the selected plan.
The REST run request accepts the same selection as a `jobs` array. Browser Run
workflow offers a Job selector. Existing execute-token and manager authorization
remain required; selecting jobs never satisfies or reruns an MR's required check.

Use `ci run --jobs build --runner-group trusted-linux` to limit the selected
jobs and all their prerequisites to a runner group granted to the repository.
The REST run request accepts the group as the `runner_group` string. Jobs keep
their runner label requirements and any group already set in the workflow must
match the requested group. This option accepts static job plans. A selection
that includes a dynamic matrix or reusable workflow fails before the run is
created. Reruns keep the saved group.

## Call the REST API

```sh
moonhub api GET /repos/OWNER/NAME/schedules
moonhub api GET '/repos/OWNER/NAME/issues?status=open&page=2'
moonhub api POST /repos/OWNER/NAME/dispatches --input event.json --json
```

`moonhub api METHOD PATH` uses the saved login or the same server and token
options as other commands. Pass a path starting with `/` relative to the
`/-/api/v1` prefix. Put the full repository name in repository paths. Quote
paths containing query parameters and percent-encode spaces and other URL
characters.

The command supports `GET`, `POST`, `PATCH`, and `DELETE`. For a request
body, use `--input FILE` with a regular UTF-8 JSON file up to 16 MiB. The
request sends the file as written except for a leading UTF-8 BOM. For
string-valued JSON fields, repeat `--field KEY=VALUE` in place of `--input`.
Use `--input` for arrays, objects,
numbers, or booleans. For GET requests, include query parameters in PATH.
Authorization and endpoint body limits come from the server.

Success prints JSON to stdout and preserves the precision of JSON numbers.
An empty successful response produces no output. Use `--json` for structured
errors on stderr. Requests have a 30-second deadline and responses are
limited to 8 MiB. The command accepts JSON responses and uses the configured
origin for each request.

## Wait for CI and merge readiness

```sh
moonhub ci watch 42 --timeout 120 --json
moonhub mr checks 17 --wait --timeout 120 --json
```

`ci watch` follows the specified run number and exits 0 for a successful
conclusion or 1 for any other terminal conclusion. It also exits 1 if a
deployment is waiting for approval, with the deployment listed in the JSON
payload. `mr checks --wait` follows
the first observed head SHA and target branch and exits 0 when it is ready or 1 when
merge readiness reports a blocker. Review requirements, a draft, and required
checks awaiting execution approval stop the wait so the caller can act.
An optional check does not block merging. When only the target tip moves, the
command waits for the current checks. A source change returns `stale_head`
and a target branch change returns `stale_target`. If the branches cannot be
compared, the command returns `comparison_unavailable` immediately.

Both commands poll every two seconds and accept a total `--timeout` in seconds
from 1 to 86400 (default 300). With `--json` the final run or checks payload
goes to stdout when the watch stops on success, failure, or a blocker. A wait deadline returns a
`watch_timeout` error on stderr. The wait sends only read requests.

`GET /-/api/v1/repos/OWNER/REPO/mrs/NUMBER/checks` reports `head`, `base`,
`candidate_sha`, the individual `checks`, and `merge_readiness`. Its `status` is
`ready`, `waiting`, or `blocked`. Waiting and blocked responses include a
stable `code` and a human-readable `message`. Wait codes are
`comparison_pending` and `checks_pending`. Blocker codes include
`review_required`, `changes_requested`, `draft`,
`comparison_blocked`, `comparison_unavailable`, `checks_failed`,
`checks_approval_required`, `merge_in_progress`, `mr_closed`,
and `mr_merged`. The merge endpoint still checks authorization
and the observed head, target, merge base, check generation and edit version.

## Repositories

```sh
moonhub repo list --json
moonhub repo list --namespace OWNER --page 2 --json
```

The list returns ready repositories visible to the authenticated account,
including public repositories. `--namespace` selects an exact namespace.
Each page contains up to 50 repository names and reports `has_more`. The REST
equivalent is `GET /-/api/v1/repos?namespace=OWNER&page=2`.

`repo create` makes an empty repository in a namespace you own or administer,
using the same provisioner as the Web form. It requires a `write` token and an
`OWNER/NAME` positional argument. Visibility defaults to `private`.
The client polls for up to 30 seconds after the server accepts the request. If
provisioning is still pending or running, use `repo view` to check again before
pushing. A failed provisioning job makes `repo create` exit with status 1.

`repo view --json` reports `state` as `ready`, `pending`, `running`, `transferring` or `failed`.
Only namespace managers can see unprovisioned repositories. The response also
includes `default_branch`, which is `null` during provisioning or when Git HEAD
is detached, and `clone_url`, which is `null` until a site
administrator configures the public SSH address. During transfer both fields are
`null`. Wait for `ready` and confirm the current repository path before pushing.

Create a `write` token and an `ssh` token in account settings. With a local
`main` and `feature` branch ready to push, the rest of the flow runs in the terminal.

```sh
moonhub auth login --server https://moonhub.example --token-file /path/to/moonhub.token
moonhub ssh-key add --title Laptop --key-file ~/.ssh/id_ed25519.pub --server https://moonhub.example --token-file /path/to/ssh.token
moonhub repo create OWNER/NAME --visibility private
git remote add origin 'CLONE_URL'
git push -u origin main feature
moonhub mr create --repo OWNER/NAME --source feature --target main --title 'Add feature'
```

Use the `CLONE_URL` printed by `repo create`. The REST endpoints are
`POST /-/api/v1/repos` with `owner`, `name` and optional `visibility`, and
`GET /-/api/v1/repos/OWNER/NAME`.

```sh
moonhub repo edit OWNER/NAME --visibility public --accept-visibility-change-consequences
moonhub repo edit --visibility private --accept-visibility-change-consequences --json
```

`repo edit` requires an account `write` token with repository team owner/admin
(or site admin) access and `--accept-visibility-change-consequences` when
changing `--visibility` (matching `gh repo edit`). `OWNER/NAME` defaults to
`MOONHUB_REPOSITORY` or a matching Git origin. The REST endpoint is
`POST /-/api/v1/repos/OWNER/NAME/visibility` with `{"visibility": "public"|"private"}`.

## Read repository contents

```sh
moonhub repo branches --repo OWNER/NAME --json
moonhub repo tree --repo OWNER/NAME --ref release/stable --path src --json
moonhub repo file src/main.mbt --repo OWNER/NAME --ref SHA --json
moonhub repo log --repo OWNER/NAME --ref SHA --page 2 --json
```

All four commands accept a read token with access to the repository. Tree, file,
and log default to the repository HEAD. They accept a branch, a tag, or a full
commit SHA reachable from a branch or tag, or authorized for historical reads
in the same repository. Use the returned `sha` to pin subsequent
reads. List commands return up to 50 entries per page and report `has_more`.
Positive page numbers start at 1.

File reads accept UTF-8 repository-relative paths and return up to 256 KiB. Read the
JSON `encoding` field before interpreting `content`. It is `utf-8` for text or
`base64` for binary data. JSON mode preserves the full text, including control
characters that the terminal display strips.

The REST equivalents are `GET /repos/OWNER/NAME/branches`,
`GET /repos/OWNER/NAME/tree`, `GET /repos/OWNER/NAME/file`, and
`GET /repos/OWNER/NAME/commits`, relative to `/-/api/v1`. Pass `ref`, `path`,
and `page` as applicable query parameters. `path` is required for file reads.
Omit it for a root tree listing.

## Manage branch protection

```sh
moonhub branch-protection list --repo OWNER/NAME --json
moonhub branch-protection set release/stable --repo OWNER/NAME --rules-file rules.json
moonhub branch-protection remove release/stable --repo OWNER/NAME
```

Only a repository team owner or administrator can use these commands. Listing
requires a read token. Setting and removing require a write token. The branch
name is exact and can contain slashes. Rule changes use the same repository lock,
required checks and audit history as the Web settings.

The rules file requires `required_approvals`, `allow_self_approval` and
`required_checks`. Omit either optional review policy to keep its saved value. Approvals
must be the decimal string `"0"` or `"1"`. Use an empty `required_checks` array
to clear checks. Use `kind: "workflow"` for an entire workflow. A `job` or `check` also requires a name. Omit `merge_queue` to preserve it, pass `null` to disable it or an object to enable it.

```json
{
  "required_approvals": "1",
  "allow_self_approval": false,
  "dismiss_stale_approvals": true,
  "require_last_push_approval": false,
  "required_checks": [{"kind":"job","workflow":".github/workflows/ci.yml","name":"tests"}]
}
```

Use `GET /repos/OWNER/NAME/branch-protection` to list rules and `POST` or
`DELETE` on the same endpoint to set or remove one. For writes, pass the exact
branch as the URL-encoded `branch` query parameter. `POST` takes the JSON policy
above. These paths are relative to `/-/api/v1`.

## Push mirrors

A repository owner or administrator can manage [push mirrors](mirrors.md)
with the native or Wasm client. Use an account token with read permission for
queries and write permission for changes. Every command supports `--json`.

Create a disabled mirror and use the returned ID in subsequent commands.
This example assumes ID `1`. Register the output of `public-key` as a writable
deploy key at the destination. Obtain the destination's Ed25519 host fingerprint
from a trusted source and set `FINGERPRINT` to its complete `SHA256:...` value.

```sh
export MOONHUB_REPOSITORY=OWNER/NAME
moonhub mirror list --json
moonhub mirror create --url git@github.com:OWNER/NAME.git --branch main --json
moonhub mirror public-key 1
moonhub mirror verify-host 1 --fingerprint "$FINGERPRINT"
moonhub mirror enable 1
moonhub mirror status 1 --json
moonhub mirror history 1
```

`verify-host` scans a disabled mirror and confirms the challenge only when
the scan returns exactly the expected fingerprint. Enabling queues the first
sync. Use `sync` to queue another transfer and `history` for the last ten
attempts. The JSON output of `list` includes `items` and `can_write`.
`public-key --json` returns a `public_key` field.

Every change to an existing mirror uses a version check. By default the CLI
reads the version just before the change. In scripts, pass the `--version`
observed by `view` or `list` to guard decisions based on an earlier read.
Review the current settings after a conflict.

```sh
moonhub mirror view 1 --json
moonhub mirror edit 1 --branch release/stable --version 3
moonhub mirror sync 1
moonhub mirror disable 1
moonhub mirror delete 1
```

Omit `--branch` on creation to sync all branches and tags. Edits preserve
omitted fields. Use `edit --all-branches` to return to full sync. Full mirrors
also accept `--force-push true|false` and `--prune true|false`. Set both to
`false` when switching to a single branch. Deleting a mirror removes its
configuration and local key pair. Remove its deploy key separately at the
destination.

## Account SSH keys

The `ssh-key` commands require a token with `ssh` permission and manage keys
for that account. `add` reads one OpenSSH Ed25519 public key file. `list` shows
key IDs, fingerprints and revocation status. `delete` revokes the selected key
by ID.

```sh
moonhub ssh-key list --server https://moonhub.example --token-file /path/to/ssh.token --json
moonhub ssh-key delete 12 --server https://moonhub.example --token-file /path/to/ssh.token
```

Revoke any keys enrolled by a compromised SSH token separately from the token.
The REST endpoints are `GET /-/api/v1/user/ssh-keys`,
`POST /-/api/v1/user/ssh-keys` with `title` and `public_key`, and
`POST /-/api/v1/user/ssh-keys/ID/revoke` with an empty JSON object. Key IDs are
decimal strings.

## Create and check out merge requests

```sh
moonhub mr create --title 'Add checks' --body 'Describe the change' --push --json
moonhub mr checkout 4 --branch review-4 --json
```

`mr create` defaults the source to the checked-out Git branch and the target
to the MoonHub repository's default branch. Pass `--source` and `--target`
to override them. Choose either `--body` or `--body-file` for the description.
The response includes the MR's web `url`. `--push` explicitly pushes the checked-out
source branch to the matching Git origin before creating the MR. If the SSH
endpoint uses a separate host, use its advertised clone URL and pass
`--repo OWNER/NAME` or set `MOONHUB_REPOSITORY`.

`mr checkout` fetches the source branch from the matching origin in a clean
Git checkout, verifies the fetched commit against the MR's recorded head SHA,
and creates a local branch at that commit. The default branch name is
`mr-NUMBER`. If the source branch moved, wait for MoonHub to update the
comparison and rerun the command. Any fixes can be pushed explicitly to the
MR source branch using Git.

When editing an MR, supply at least one of `--title`, `--body-file` or `--target`.
Issue edits accept `--assignee` in place of `--target`. Both require the observed
`--edit-version`. To clear a description, supply an empty file.

## Publish a release

```sh
moonhub release create v1.2.3 --title 'Version 1.2.3' --body-file notes.md --json
moonhub release upload 12 --file dist.tar.gz --json
moonhub release publish 12 --json
```

Release notes must be valid UTF-8 without NUL and fit in 65,536 bytes.
The CLI checks the file before sending it. The server accepts up to 512 KiB
of JSON for release creation and 128 KiB for secret writes to allow for
escaping. Secret values remain limited to 16,384 UTF-8 bytes.

`release create` creates a draft and prints its ID. Use that ID for uploads
and publication. `--target` selects an existing branch or commit, and defaults
to the repository HEAD. Pass `--prerelease` when creating a prerelease. Asset
uploads stream a regular file up to 2 GiB. `--name` overrides the basename,
and `--label` sets an optional label. Publishing a draft makes its contents
immutable and marks a stable release as latest. Account permissions apply.
These commands use the MoonHub-only v1 contract: `tag`, `target`, `title`,
string IDs and sizes, and POST `/releases/ID/publish`. JSON output includes
`web_url` for releases. See the [API reference](api.md).
GitHub-shaped API requests use `/api/v3`; `moonhub api` always uses native v1.

## Commands

Run `moonhub_server --help` for server and administrative commands. The
published `moonhub --help` shows remote client commands.
`moonhub inbox` defaults to `inbox list`, including its filter and page options.

```sh
moonhub mr list --repo compiler/moonhub
moonhub mr create --source feature --target master --title 'Add checks' --body-file description.md
moonhub mr view 4 --json
moonhub mr diff 4 --json
moonhub mr commits 4 --json
moonhub mr checks 4 --json
moonhub mr comment 4 --body-file comment.md
moonhub mr discussions 4 --filter unresolved --json
moonhub mr reply 4 --discussion 42 --body-file reply.md
moonhub mr resolve-discussion 4 --discussion 42 --state-version 1
moonhub mr reopen-discussion 4 --discussion 42 --state-version 2
moonhub mr edit 4 --edit-version 1 --title 'Updated title' --body-file description.md
moonhub mr edit 4 --edit-version 2 --target release/stable
moonhub mr delete-comment 4 --comment 42 --version 1
moonhub mr restore-comment 4 --comment 42 --version 1
moonhub mr review 4 --commit "$HEAD_SHA" --target "$TARGET" --merge-base-sha "$BASE_SHA" --check-generation "$GENERATION" --decision approved
moonhub mr request-review 4 --reviewer 12
moonhub mr approve-checks 4 --match-head-commit "$HEAD_SHA" --target "$TARGET" --check-generation "$GENERATION"
moonhub mr merge 4 --match-head-commit "$HEAD_SHA" --target "$TARGET" --merge-base-sha "$BASE_SHA" --check-generation "$GENERATION" --edit-version "$EDIT_VERSION"
moonhub mr close 4 --edit-version 1

moonhub issue list --status open
moonhub issue create --title 'Track work' --body-file issue.md --assignee 12
moonhub issue view 2 --json
moonhub issue comment 2 --body-file reply.md
moonhub issue close 2 --edit-version 1
moonhub issue reopen 2 --edit-version 2
moonhub issue edit 2 --edit-version 3 --title 'Updated' --body-file issue.md --assignee 12

moonhub ci list
moonhub ci run --branch master --workflow .github/workflows/build.yml
moonhub ci run --branch main --workflow .github/workflows/ci.yml --jobs tui-windows
moonhub ci run --branch master --workflow .github/workflows/release.yml \
  --inputs-file /absolute/path/inputs.json
moonhub ci view 9 --json
moonhub ci list --page 2 --json
moonhub ci logs 9 --attempt 14 --after 0 --json
moonhub ci cancel 9
moonhub ci rerun 9

moonhub secret list --repo compiler/moonback --json
moonhub secret set MOONCAKES_MOONBITLANG_TOKEN --repo compiler/moonback \
  --branch master --workflow .github/workflows/publish.yml \
  --body-file /private/path/credentials.json --version 0
moonhub secret set MOONCAKES_MOONBITLANG_TOKEN --repo compiler/moonback \
  --branch master --workflow .github/workflows/publish.yml \
  --body-file /private/path/replacement.json --version <current-version>
moonhub secret delete MOONCAKES_MOONBITLANG_TOKEN --repo compiler/moonback \
  --version <current-version>

moonhub inbox --filter reviews --json
moonhub inbox list --filter assigned
moonhub inbox read 25
```

The job page and `moonhub ci logs` include diagnostic lines from the runner,
worker and coordinator. On Windows, the runner shows a failed process's signed
exit code and its eight-digit hexadecimal value. If the executor loses contact,
the coordinator records the last known step and lease information when available.
A lease expiry alone cannot establish why the executor stopped responding.
Use the log page’s `next_cursor` for `--after` to include diagnostics between
ordinary log chunks.

MR review decisions are `approved`, `changes_requested`, `withdrawn` or `comment`.
`mr edit` requires `--edit-version` and at least one of `--title`, `--body-file`
or `--target`. Omitted fields are preserved; an empty body file explicitly clears
the description. Editing only title/description does not refresh branches
or reset approvals and checks. The author or a repository team
administrator with repository write access may edit.

Changing `--target` is allowed only for open MRs (including drafts), while no merge
is queued or running. The branch must exist, differ from the source and leave new
source commits; another open MR must not already use the same source/target pair.
Retargeting invalidates old approvals and check results even when both
branches point to the same commit. Requested reviews become pending and checks
are selected using the new target's protection rules. Plain write requests do not
grant CI execution permission. Repeating the current target is a no-op unless
metadata changes. Combined metadata and target edits commit atomically.

The API accepts `target` on `POST /-/api/v1/repos/:owner/:repo/mrs/:number/edit`
with the observed `edit_version`. Historical diff responses include `target`,
the branch name saved with that comparison.

`mr view --json` activity entries include stable decimal-string `id` and `actor_id`
(empty for system activity). Use a plain comment's `id` as `--comment`, and its
own `version` as `--version`, including for a comment on an earlier commit.
Delete/restore requires a write token and either comment authorship or team
administrator permission. Other members cannot delete another author's comment.
Review decisions and lifecycle events cannot be deleted with these commands.
Deletion replaces the public body with an empty `comment_deleted` tombstone;
the original body is retained in the private repository audit for explicit restore.
Repeated delete or restore requests are idempotent. These operations do not
change approvals, checks, or the MR's metadata edit version.

The MR diff command accepts an optional full lowercase commit SHA:

```sh
moonhub mr diff 4 --commit "$HEAD_SHA" --json
moonhub mr diff 4 --base-sha "$BASE_SHA" --head-sha "$HEAD_SHA" --target main --json
```

The default comparison runs from the merge base to the head. To revisit an
observed range, supply its endpoints and original target name. Include
`--target-sha` to identify the target tip. With `--commit`, the diff compares
a commit in the selected comparison to its first parent. A parentless commit
compares with the empty tree. Use a commit object directly. JSON includes
`comparison`, `base_sha`, `head_sha`, nullable `commit_sha` and `parent_count`.

Create an inline discussion on a displayed line or range in an MR comparison:

```sh
moonhub mr inline-comment 4 --base-sha "$BASE_SHA" --head-sha "$HEAD_SHA" --target main --path src/main.mbt \
  --side new --start-line 12 --body-file comment.md
moonhub mr inline-comment 4 --base-sha "$BASE_SHA" --head-sha "$HEAD_SHA" --target main --commit "$HEAD_SHA" \
  --path src/main.mbt --side old --start-line 12 --end-line 16 \
  --body-file comment.md
```

Omit `--commit` for All changes, or pass the full
lowercase SHA of a commit in the selected comparison. `--side` is `old` or `new`;
`--path` must match that side's path. `--end-line` defaults to `--start-line`.
The inclusive range must contain 1–100 consecutive displayed lines within one
hunk on one side. Binary files, pure renames and absent diff positions are
rejected. Creation requires a write token and repository contributor access.

The API endpoint is `POST /-/api/v1/repos/:owner/:repo/mrs/:number/inline-comment`.
Use JSON strings for `base_sha`, `head_sha`, `target`, optional `commit`, `path`, `side`,
`start_line`, `end_line` and `body`. The end line defaults to the start. Structured selection flags `ignore_comments` and
`ignore_tests` are booleans. Omitted or empty `commit` selects All changes.

Inline discussions retain their original comparison, base/head object IDs,
old/new paths, side, line range and code context after source updates. They use
the same reply, resolve/reopen and delete/restore commands as other discussions.
Discussion JSON has a nullable `anchor`; anchored lists preview up to 512 Unicode
scalars of saved `context` with `context_truncated`. A single-discussion read
returns the complete saved snippet, whose code lines are capped at 120 scalars
plus an ellipsis when truncated. Notification links restore the anchored
historical Changes view. Reviews still apply to the reviewed comparison.

MR discussions have stable decimal-string IDs. A discussion is rooted in an
existing comment or review body and keeps the comparison where it was opened.
Replies may be added to an older comparison and do not reopen a resolved discussion.
The `mr discussions` command accepts `--filter all|unresolved|resolved`;
pass `--discussion <id>` to inspect one thread. Resolving and reopening require
`--state-version`, which is checked atomically so stale UI actions fail instead
of overwriting a newer state. Discussion authors, MR authors and team
administrators may resolve or reopen; repository contributors may reply.
Discussion state changes and replies follow existing MR notification subscriptions. Resolve does not withdraw a
changes-requested review and unresolved discussions do not block merging.

Lists return 50 discussions plus a has-more flag; each list item previews up to
three recent replies. List bodies are previews of at most 512 Unicode scalar
values, with `body_truncated` indicating omitted content. Inspect one discussion
with `--discussion` and use `--page` to read all replies chronologically,
50 at a time. The reply response includes the new decimal-string `reply_id`. State changes return the new `state_version`. Deleting
or restoring a root/reply keeps discussion membership, reply history and resolve
state intact. Closed and merged MRs remain available for discussion.
Inbox entries expose `discussion_id`/`comment_id` when present; their URLs locate
the exact discussion/comment even after it moves beyond the first page.

MR state actions also include `draft`, `ready` and `reopen`, each requiring
`--edit-version`. Before a review, merge or queue jump, run
`moonhub mr view 4 --json`. Take `HEAD_SHA` from `mr.head.sha`, `TARGET` from
`mr.base.ref`, `BASE_SHA` from `mr.merge_base_sha`, `GENERATION` from
`mr.check_generation` and `EDIT_VERSION` from `mr.edit_version` in that result.
Inspect the full range with
`moonhub mr diff 4 --base-sha "$BASE_SHA" --head-sha "$HEAD_SHA" --target "$TARGET" --json`.
Use those same values for your decision. All four review decisions require
`--commit`, `--target`, `--merge-base-sha` and `--check-generation`.
Merge and `jump-queue` use `--match-head-commit` for the head and additionally
require `--edit-version`. Missing flags cause exit 2 before any HTTP request.
After a conflict, inspect the new comparison and metadata and make a fresh
decision. Never combine a prior approval with newly fetched fields.

For merged requests, `moonhub mr view 4` and `moonhub mr list --status merged`
show the merging user's display name and ID when the server can verify them.
Read `mr.merged_by` in the JSON detail or `items[].merged_by` in the list.
A null value or an omitted field on older servers means the merger is unknown.
See [merge records](collaboration.md#merge-requests) for the evidence used.

To close issues when an MR successfully merges, include `Closes #123`,
`Fixes #123` or `Resolves #123` in the description passed via `--body-file` to
`mr create` or `mr edit`. Example `description.md`:

```text
Fix the save failure.

Closes #123, #124
```

Inspect `moonhub mr view 4 --json` before merging: `mr.closing_issue_numbers`
lists the parsed issue numbers as decimal strings. Create/edit/list responses
also include `closing_issue_numbers` on each MR object. Adding/removing directives
through `mr edit --body-file description.md --edit-version N` changes the eventual
closures. Keywords are case-insensitive; only same-repository `#N` references in
the description count. Titles, comments and code examples do not count. A related
issue link alone does not close an issue. Missing/already closed issues are skipped,
and failed merges or closing an unmerged MR leave issues open. Check issue
status/activity after the merge worker completes; submitting a merge only queues
it. Always confirm the metadata you inspected with `--edit-version`, even
when the declaration is empty. See
[closing directives](collaboration.md#issues) for full syntax and lifecycle.

Descriptions/comments use `--body-file` (regular UTF-8 file, at most 16 MiB).
Inline Markdown images using `data:image/png;base64,...` (also JPEG, GIF and WebP)
are stored by the server and rewritten to managed image URLs. Each image is at
most 5 MiB, inline images total at most 10 MiB per field, and the final Markdown
must fit 20,000 characters with at most eight managed attachments.
Use `moonhub attachment upload --file /path/to/file --repo compiler/moonhub`
for standalone uploads (images up to 5 MiB; other files up to 25 MiB). It prints
Markdown to insert into a body file; `--json` returns metadata and the same
`markdown` field. Files become download links and recognized images become
embedded images. See [attachments](attachments.md) for permissions and retention.
Reviewer and assignee values are account IDs, not display names. `auth status`
shows your account ID; `mr view --json` includes eligible reviewer IDs. `issue edit`
requires at least one of `--title`, `--body-file` or `--assignee`, and preserves
omitted fields. Use an empty body file to clear the description and `--assignee 0`
to remove the assignee. Log responses expose `next_cursor`, `has_more`
and `complete`. Request subsequent pages with `--after`.

Exit codes are 0 for success/help, 1 for failed operations and waits, and 2 for
invalid CLI input. With `--json`, input and request errors
emit one JSON object on stderr, for example
`{"error":{"status":400,"code":"stale_version","message":"merge request changed; reload before saving"}}`.
API responses supply the HTTP status and error code. For non-JSON errors or
older servers that omit the code, the CLI uses a status-based fallback.
If a successful HTTP response exceeds the CLI limit of 8 MiB, the CLI exits
with code 1 and reports `response_too_large` with the original HTTP status.
For write requests, check whether the change took effect before retrying.
Local errors omit `status` and use `invalid_input`, `token_write_failed`, `timeout`,
`invalid_response` or `request_failed`. Stale metadata edits, lifecycle
changes and discussion updates return HTTP 400 with `stale_version`.
Review, merge and queue jump conflicts return HTTP 409 with a
[specific conflict code](api.md). Inspect the latest MR before retrying. The API sends no-store responses
and redacts unexpected server/Git errors. Creating/reviewing/merging through the API
uses the same business services and per-repository write locks as the browser.

## Repository secrets

Secret operations additionally require repository owner/admin access. A read
token can list metadata; a write token can save or delete. Values are never
returned. `secret set` accepts a regular UTF-8 `--body-file` of at most 16 KiB,
preserving its exact contents. Never pass the value directly as an argument.
Version `0` creates a secret; update/delete use its current decimal-string
version from `secret list`. Omitting the body file preserves an existing value.
Both `--branch` and `--workflow` are required when saving. See
[repository secrets](pipelines.md#repository-secrets) for execution and masking.

The JSON API uses `GET /repos/:owner/:repo/secrets` for metadata,
`POST /repos/:owner/:repo/secrets/:name` with string fields `branch`, `workflow`,
`version` and optional `value`, and
`POST /repos/:owner/:repo/secrets/:name/delete` with string `version`.
All paths are relative to `/-/api/v1`; responses have `Cache-Control: no-store`.

## Webhooks

The webhook subcommands manage signed repository integrations, test events,
delivery history and retries. See [Webhook CLI/API](webhooks.md#cli-and-api) for
the private JSON configuration format and full command list. Repository manager
access is required in addition to token permission.

## Upgrade and verification

The baseline schema includes access tokens, accounts, sessions and jobs. The
Build/Runner compiler pin is defined in `deploy/base.Dockerfile`; see the
[current toolchain requirements](../README.md#moonbit-toolchain). Rebuild the
dependency base and Runner when changing that deployment pin. Upgrade matching
Web/SSH executables together. Preserve credentials through complete deployment
backups; see [database compatibility](../db/README.md).

```sh
moon -C moonhub check --deny-warn
moon -C moonhub_shared_types check --deny-warn
moon -C moonhub_domain check --deny-warn
moon -C moonhub_api check --deny-warn
moon -C moonhub_diff_protocol check --deny-warn
moon -C moonhub_io check --deny-warn
moon fmt
moon -C moonhub info
moon -C moonhub_shared_types info
moon -C moonhub_domain info
moon -C moonhub_api info
moon -C moonhub_diff_protocol info
moon -C moonhub_io info
node scripts/test-module.cjs moonhub
node scripts/check-package-boundaries.cjs
moon -C moonhub build --strip cmd/moonhub
npm run build --prefix js
moon -C moonhub_server build --strip cmd/moonhub-diff-worker
moon -C moonhub_server build --strip .
node scripts/cli-wasm-smoke.cjs --native
node scripts/cli-smoke.cjs --repository-only
node scripts/cli-smoke.cjs
```

The smoke uses a disposable local service, repository/database, private token
files and a file mail outbox. It tests real CLI login, token revocation, MR/Issue
mutations, review/merge permissions, CI controls and Inbox, and captures desktop
and mobile token settings. It requires Node with the PostgreSQL test configuration and Playwright in
the project’s `js` dependencies. Evidence remains under `_build/cli-smoke`; it never uses
production accounts or runs submitted workflow scripts.

Run `node scripts/cli-smoke.cjs --repository-only` to verify SSH key enrollment
and revocation, repository provisioning, Git push and MR creation without
launching a browser.

## Repository variables

The `variable list/set/delete` commands manage readable, non-secret string
configuration. Values are supplied through a regular UTF-8 `--body-file` (up to
48 KiB; empty files are allowed). Create with `--version 0`; updates/deletes use
the current version. See [repository variables](repository-variables.md) for
permissions, limits, API routes and immutable execution snapshots.
