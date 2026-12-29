# MoonHub

Run the remote collaboration CLI from Mooncakes with a current MoonBit toolchain:

```sh
moonx hackwaly/moonhub/cmd/moonhub@latest --help
```

The client supports `auth`, `repo`, `ssh-key`, `mr`, `issue`, `ci`, `inbox`, `attachment`, `webhook`,
`secret` and `variable`. Create an access token in Account settings and see
[CLI setup and commands](docs/cli.md). The server and CLI are separate modules.

AI clients can use the native [MCP 2.0 endpoint](docs/mcp.md) at `/-/mcp`
(protocol revision 2026-07-28), authenticated with the same scoped access tokens.

Repository collaboration includes Issues and same-repository Merge Requests.
Branch protection can require existing Pipeline workflows to pass against the
merged source/target tree. See [MR Pipeline checks](docs/merge-checks.md) for
setup, execution approval, SHA-bound results, and upgrade requirements.
See [collaboration architecture and supported behavior](docs/collaboration.md).
Descriptions and comments support [managed Markdown image attachments](docs/attachments.md),
including browser uploads and CLI inline image conversion.
Repository managers can configure [push mirrors](docs/mirrors.md) to sync
one branch or all branches and tags to an SSH remote such as GitHub. Each
mirror uses a separate generated SSH key.
Repository managers can configure [signed Webhooks](docs/webhooks.md) for Push,
Issue, MR, review and Pipeline events, with retry and delivery history.
Request reviewers from an MR discussion and use **Inbox** for pending reviews,
assigned Issues and collaboration updates. Email reminders are optional. See
[review requests and notifications](docs/notifications.md).
See [package boundaries, dependency injection and tests](docs/architecture.md)
for the source layout and module initialization rules.

## Use MoonHub with an AI agent

Install the MoonHub skill from Mooncakes, then paste this prompt into your
agent. The agent should install the complete skill directory in the skill
location supported by its host and verify that it can load the skill.

```text
Install and enable the MoonHub skill `hackwaly/moonhub@0.3.0` from Mooncakes.

Use the Mooncakes Skills CLI to download the complete release with
`moonx moonbit-community/skills download hackwaly/moonhub@0.3.0 --extract <new-skill-directory>`.
Choose a new destination under a personal or workspace skill directory that
this agent actually loads, and replace `<new-skill-directory>` with that path.
Preserve all files in the downloaded directory. If the release is already
installed, verify its version and leave the matching installation in place.

Read the installed `SKILL.md`, follow the host's normal skill reload procedure,
and verify that the MoonHub skill is available. Report the installed version
and path. Do not ask me to paste MoonHub access tokens into chat. If Mooncakes
CLI access or this agent's skill support is unavailable, explain what is needed
instead of claiming the skill is installed.
```

The skill uses the published MoonHub client at
`moonx hackwaly/moonhub/cmd/moonhub@latest` and the development MCP endpoint at
`https://moonhub-dev.mooncakes.io/-/mcp`. See [MoonHub skill source](skills/moonhub/SKILL.md)
and [CLI setup and commands](docs/cli.md).

Pipelines provide immutable run snapshots, DAG scheduling, Docker/ASG providers,
bounded source checkout and MR checks. Downloaded JavaScript/composite actions,
runtime expressions and file commands are supported within a bounded GitHub
Actions subset. See [the workflow and runner contract](docs/pipelines.md) and
[GitHub Action execution](docs/github-actions.md) for supported behavior and gaps.

## Browser frontend

The browser uses Rabbita with native server-side rendering and client hydration.
Direct URLs return a complete page; subsequent same-origin page navigation and
ordinary forms update the Rabbita view without replacing the document.
See [SSR, hydration and browser tests](docs/frontend.md) for the rendering
boundary and development workflow.

## Docker and Git access

Set `MOONHUB_POSTGRES_CONFIG_DIR` to a private directory containing
[`postgres.json`](db/postgres/README.md) for both Web and Git-over-SSH in Compose. The Web service
also serves Git Smart HTTP behind the TLS proxy. See
[Docker deployment](deploy/README.md) for bootstrap secrets, key registration,
repository creation/import, persistence, and the end-to-end smoke test.

Repositories must be registered in the database before they can be accessed.
Public, ready repositories can be browsed without signing in: files, directories,
commit history and diffs, plus repository listings on the home and namespace pages.
Private repositories stay hidden from anonymous visitors. Repository writes,
collaboration features, account settings and team administration require login.
SSH access continues to require an authenticated identity and repository permission.
Git over HTTPS allows anonymous clones of public repositories and accepts access
tokens for private reads and pushes. See [Git over HTTPS](deploy/README.md#git-over-https).
Signed-in users can add, inspect, and revoke their own SSH keys from the
**SSH keys** link in the site header (`/-/settings/ssh-keys`), and change their
display name from **Profile** (`/-/settings/profile`). Usernames identify
repository namespaces, so they are fixed for the life of the account.
Site administrators reach **Site settings** (`/-/admin/settings/ssh`) from the
**Administration** group in the sidebar of any page, or from the site header
account menu, and configure the client-facing hostname and port there.
In **Site settings > Users**, a site administrator can look up an active account
by username and grant it site administrator access.

SSH reads use a short admission lock and a separate repository-ID lifetime lock,
so stalled reads do not block pushes or repository settings. Deletion cancels
existing reads before cleaning their files; privatization applies to new reads.
The default idle and total read limits are 120 and 3600 seconds. See
[SSH limits and coordinated upgrades](deploy/README.md#bind-a-public-key) for deployment
configuration and the required Web/SSH version switch.
Repository pages provide a
**Clone** menu with the public SSH URL and a copy button; container-internal
transport addresses remain separate.
If the configured default branch has no commit, file and history pages fall
back to an available branch (`main`, `master`, then name order), or a commit
tag when no branch is available. Browsing never changes Git HEAD or selects
private pipeline/merge retention refs. An explicitly requested missing revision
still returns 404; repositories without a browsable commit show empty pages.
Every repository belongs to a namespace, and every namespace has its own page at
`/<name>`: a user's personal namespace, or an organization team. Team owners and
admins create or import repositories there, and the page lists the existing
ones. Pages that are not repositories live under the reserved `/-/` prefix, so
any name is available to a namespace.
Activating an account creates its personal namespace, so **New repository** on
the repositories page creates a repository under the user's own name. Creation
runs in the background, with status and retry controls;
[configure a team's import identity and trusted source hosts](deploy/README.md#ssh-import)
before importing private repositories.

## Continuous deployment

Development, PRs, merge checks and CI for this repository use
[GitHub](https://github.com/moonbitlang/moonhub). Daily PRs target `development`
and require the Linux `Development required` check. Full CI runs for release
candidates. A protected fast-forward to `production` deploys the verified SHA
through SSM. See [CI and release operations](docs/github-ci.md).

## MoonBit toolchain

Use `moonc v1.0.0-rc3+59b6157b9` (December 22, 2026), the exact version
pinned in `deploy/base.Dockerfile`. Local self-checks install it into a
project-local directory when necessary. GitHub CI installs and verifies the
same version. Run `moon version --all` to check your local installation.

Use the pinned toolchain for `moon fmt` and `moon info`. RC2 moves SQL language
comments above the binding and generates different interface files.

## Browser Assets

The rich code views are built from the JavaScript project under `js/` and
emitted into the repository `assets/` directory. Build them from the module
root after cloning, before running the local server or the MoonBit Web tests:

```sh
npm ci --prefix js
npm run build --prefix js
```

`assets/` (including its Vite manifest) and `js/src/icons.generated.css` are
generated files ignored by Git. Keep the frontend sources, icon generator and
`js/package-lock.json` in version control; `npm run build` regenerates both
outputs. CI and Docker build the assets from source before tests or packaging.

Run the build again after changing frontend sources or dependencies. The MoonBit
server reads the configured assets directory's `.vite/manifest.json` to load the hashed
`custom-elements` bundle. The manifest is required; public files served from
`/assets/` are treated as immutable build artifacts, and `.vite/manifest.json`
is not served publicly.

The namespace names `-`, `assets`, `api` and `twirp` are reserved for system
routes. Account, namespace and repository admission share this policy. Existing
conflicts stop startup with a recovery diagnostic; see the
[API contracts and namespace recovery guide](docs/api.md).

## Manual Testing

The full local test suite requires Git 2.40 or newer for
`git merge-tree --write-tree --merge-base` and Git LFS with
`git lfs ls-files --json` support (tested with Git LFS 3.3.0).

### Native Development

Server tests require a [disposable PostgreSQL database](db/postgres/README.md#tests)
and an absolute `MOONHUB_TEST_POSTGRES_CONFIG` path. Install Node database
dependencies with `npm ci --prefix deploy` before self-check or browser tests.

MoonBit supports ordinary native debug builds and tests.
MoonBit schedules test executables using the CPU capacity available to the
process. `--strip` is optional and removes source-level debugger information
while keeping the normal debug build's `-O0`. On this workstation, a cold full
server build with MoonBit RC2 took 22.95 seconds and peaked at 2.43 GB
RSS without `--strip`, and 20.25 seconds and 1.81 GB with it. Choose it as a
local resource/performance setting. The build outputs were placed in separate
temporary target directories.

```sh
moon -C moonhub_server build . cmd/moonhub-diff-worker
node scripts/test-module.cjs moonhub_server
moon -C moonhub build --target wasm cmd/moonhub
moon -C moonhub_runner build cmd/moonhub-runner
```

### Local Server

The server requires PostgreSQL 16 or later. Create a dedicated database and
[configure the connection](db/postgres/README.md) before starting the server.

```sh
export MOONHUB_POSTGRES_CONFIG=/absolute/path/to/postgres.json
```

Before first startup, initialize the empty database from the checkout root.
Web and SSH require [schema 88](db/README.md). To upgrade a site on schemas
84 through 87, stop writers, back up PostgreSQL and Git together and follow the
[combined Git and database upgrade](db/postgres/pr-sha-recovery.md#automated-upgrade).
The following command only initializes or migrates the database.

```sh
moon run moonhub_server -- migrate
```

Use the tracked test fixture under `testdata/repos`:

```sh
MOONHUB_DIFF_WORKER="$PWD/_build/native/debug/build/hackwaly/moonhub_server/cmd/moonhub-diff-worker/moonhub-diff-worker.exe" moon run moonhub_server -- testdata/repos --assets ./assets --host 127.0.0.1 --port 8080 --root-password change-me
```

After activating the root account, create an `alice` team and register the fixture:

```sh
moon run moonhub_server -- repo-create alice/demo --root testdata/repos --import
```

For existing mirrors, plain `--import` leaves Git untouched and rejects reserved
refs. To preserve upstream PRs under hidden refs and free their numbers, use
`moonhub repo-create alice/demo --import --archive-imported-refs`. The SSH
import worker archives them automatically before publication.

Then open these pages in a browser:

- <http://127.0.0.1:8080/>
- <http://127.0.0.1:8080/alice/demo>
- <http://127.0.0.1:8080/alice/demo/tree/master>
- <http://127.0.0.1:8080/alice/demo/blob/master/README.md>
- <http://127.0.0.1:8080/alice/demo/blob/master/src/main.mbt>
- <http://127.0.0.1:8080/alice/demo/commits>

To inspect a commit page, get the fixture commit hash first:

```sh
git --git-dir=testdata/repos/alice/demo.git rev-parse master
```

Then open:

```text
http://127.0.0.1:8080/alice/demo/commit/<commit-hash>
```

Press `Ctrl-C` in the terminal running `moon run` to stop the server.

## Registration and invitations

Any signed-in user can create an organization from **Teams > New team** and
becomes its owner. Team owners and admins can invite people from **Members**.
Enter the username or email address of an active MoonHub account. The recipient
signs in and accepts under **Teams > Pending invitations**, including when they
already belong to another team.

New users choose **Create an account** on the sign-in page and enter an invitation
code from a site administrator. After verifying their email address, they choose
their own username, display name, and password. The username becomes the
account's personal repository namespace.

In **Site settings > Registration codes**, site administrators can generate
1–100 codes at once. Each code expires after seven days and can be redeemed once.
The list shows each code, its optional editable mnemonic, its status, and the
account that used it. Administrators can revoke available codes.

## Email Delivery

Sign in using either your username or full account email address. Email matching
ignores case and surrounding whitespace; passwords remain case-sensitive and are
not trimmed.

For a team account invitation sent before registration codes were introduced,
the recipient can still use the original one-time password and enter a registration
code at activation. A site administrator can
open **Teams > team > Invitations > View sign-in details** to retrieve the
original invitation email, including its one-time password and expiry time.
Team owners, team admins, and members cannot view these credentials. Only
unaccepted, unrevoked, unexpired invitations with a stored email are available;
users' permanent passwords are never shown. Details are fetched only on an
explicit, CSRF-protected action and are returned with `Cache-Control: no-store`.

### Password Recovery

Choose **Forgot password?** on the sign-in page (`/-/forgot-password`) and enter
the email associated with an active account. Enter the emailed reset code and a
new password at `/-/reset-password`. Codes are single-use and expire after 30
minutes; successful recovery revokes all existing login sessions and reset codes.
The account also receives a password-change notification.
Requests return the same message for unknown, disabled, and throttled accounts.
Each account can receive at most one code per minute and five per hour. Pending
invitations must still use their invitation credentials; accounts without a
deliverable email cannot use email recovery.

Recovery uses the configured mail transport below, not a separate email service.
Only code hashes are kept in `password_reset`; queued mail necessarily contains
the code until delivery, when it is removed from the database outbox body. The
file transport retains its `.eml` files, so protect those files like credentials.

### Transport

Invitation and password recovery emails are queued in `email_outbox` and delivered
by the background mail worker. The default transport writes `.eml` files to
`_build/mail_outbox`:

```sh
MAIL_OUTBOX_DIR=_build/mail_outbox
```

To send real email, open **Site settings > Email delivery** in the sidebar as a
site administrator and select **SMTP**. Configure the host, port, security mode,
authentication,
credentials, and sender address there. The password is stored in the database,
is never rendered back into the form, and can be retained by leaving the
password field blank when saving changes.

Saved settings take effect for subsequent deliveries without restarting the
server. `MAIL_TRANSPORT` and `SMTP_*` environment variables are no longer read;
existing deployments must enter their SMTP settings in the web UI after
upgrading. Until then, delivery defaults to the file outbox. Protect the PostgreSQL
database and its backups: SMTP credentials are stored as plaintext, not hashed,
because the mail worker needs them for authentication.

SMTP security supports `plain`, `starttls`, and `tls`. Authentication supports
`none`, `plain`, `login`, and `xoauth2`.
