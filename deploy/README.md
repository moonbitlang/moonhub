# Docker Deployment

For the current production deployment on `moonhub-web`, use
[Git checkout + SSM + standalone ASG](production.md) and `deploy/production.sh`.
Production deployment uses the Web/controller Compose profile. Legacy deployment overlays were retired.

The Compose deployment runs the same image in two services:

- `web`: MoonBit HTTP server, running as the unprivileged `git` user.
- `ssh`: OpenSSH, with a privileged listener and unprivileged Git sessions.

Both services require the same dedicated PostgreSQL 16+ database. Follow the
[database setup](../db/postgres/README.md) and set `MOONHUB_POSTGRES_CONFIG_DIR`
to the absolute path of a private directory containing `postgres.json` and an
optional `root.crt`. Compose mounts this directory read-only into Web and SSH.
The provider and job containers have no access to it.

The `data` volume contains repositories, attachment files and file-transport
invitation emails. The separate `ssh-host-keys` volume contains
the SSH server identity. Neither volume is replaced by an image rebuild.

## Server Git

Web and SSH use Git 2.55.1 from `/opt/moonhub-git` through the standard
`/usr/bin/git` and pack command paths. Queue rebase needs an explicit
`git merge-tree --write-tree --merge-base`. The shared base, runner, controller
and provider keep distribution Git. Debian continues to supply Git LFS.

On a cold build the `server-git` stage needs Debian package mirrors and
[Git release archives](https://www.kernel.org/pub/software/scm/git/).
The SHA-256 of `git-2.55.1.tar.xz` is
`7bc345dba23c9089fa71bcf4e793d13d204fdc99b96abc118b3a29c18159eb16`.
Git compilation runs offline and its cache is independent of application sources.

Release maintainers must monitor upstream Git security advisories and update
this installation explicitly. Debian Git package updates do not patch it.
Verify the new archive against the [signed checksums](https://www.kernel.org/pub/software/scm/git/sha256sums.asc),
then update the version and digest in `deploy/install-server-git.sh`,
`scripts/apt-config-test.cjs`, the version checks in `scripts/docker-smoke.sh`
and this section. Run the APT regression tests and Docker smoke suite before
releasing the rebuilt Web and SSH image through the normal deployment process.
This change needs no database migration or runner rollout.

## Prepared Local Preview

The local preview uses `deploy/compose.preview.yaml`, project `moonhub-preview`,
and separate persistent volumes. It binds only to loopback: HTTP on port `18080`
and Git SSH on port `12222`. Its `preview` account password is stored in the
Git-ignored `deploy/secrets/preview_password` file.

For first startup with the preview image built and writers stopped, run the following.
For a restart on the same schema, only the `up` step is needed.

```sh
export MOONHUB_POSTGRES_CONFIG_DIR=/private/preview/postgres
docker compose --env-file /dev/null -f compose.yaml -f deploy/compose.preview.yaml run --rm --no-deps web python3 scripts/pr-sha-refs.py upgrade
docker compose --env-file /dev/null -f compose.yaml -f deploy/compose.preview.yaml up -d --wait
```

The prepared `Workshop` team contains `empty` and `example`. The latter was
imported from the sample source repository. To try another import in this team,
use `ssh://git@127.0.0.1:12222/preview/source.git` in the SSH import form. The
server maps this instance's public address to `ssh:2222` inside the Compose
network. Host clients can use the same public address after registering their
public key in the preview account. In **Site settings > SSH access**, the
prepared preview uses hostname `127.0.0.1` and port `12222`.

The overlay requires the provisioned preview password and credential directory
under `deploy/secrets`; these are deliberately not committed. It does not use
the production database or repository volumes.

## Start

Requirements: Docker Engine/Desktop with Docker Compose v2 or later. The optional
smoke test requires Compose 2.24.4 or later for its port overrides, plus Bash,
Python 3, curl, Git, and OpenSSH client tools on the host.

From the repository root, create a bootstrap secret **once**:

```sh
export MOONHUB_POSTGRES_CONFIG_DIR=/private/moonhub/postgres
mkdir -p deploy/secrets
(umask 077; openssl rand -base64 32 > deploy/secrets/root_password)
./deploy/deploy.sh build-base
docker compose build web
docker compose run --rm --no-deps web python3 scripts/pr-sha-refs.py upgrade
docker compose up -d --no-build --wait
```

Open `http://localhost:8080`, sign in as `root` using the contents of
`deploy/secrets/root_password`, and set a new password. This activates the account
and creates its personal `root` namespace. The bootstrap password is not a Docker
build argument, is not included in the image, and is passed to the application
through a restricted runtime file rather than a command-line argument.

The secret file is ignored by Git and excluded from the Docker build context.
Keep it available for subsequent Compose starts. Replacing it does not reset an
already activated administrator account.

The base installs dependencies with `npm ci`; the application image builds browser
assets and compiles the native executable on Linux, without running tests. No
host MoonBit or Node installation is needed. The default `MOONBIT_VERSION`
is `1.0.0-rc3+59b6157b9`. Set it explicitly for `deploy.sh` to select another
archived release. Upgrade the dependency base and Runner together with the
application. Dependency resolution checks the downloaded packages without
modifying their manifests or tracked application inputs.

### Dependency Base Image

`deploy.sh` builds one local dependency base image before application images.
The base contains the Debian packages, MoonBit toolchain, Mooncakes dependencies,
and npm dependencies needed by the build. Its tag is derived from the target
platform, dependency manifests, toolchain version and mirror mode. A normal
source-code upgrade therefore reuses the existing base and does not repeat the
long network steps. The application build runs its compile and frontend build
with networking disabled. Dependencies and toolchain binaries remain in this
single shared base for all roles, so runtime images are intentionally larger.

The base is local to the production Docker daemon; it is not a registry and does
not need to be published. `upgrade` and `build` create it automatically only if
the derived tag is missing:

```sh
./deploy/deploy.sh build-base
./deploy/deploy.sh build
```

Use `MOONHUB_BASE_REBUILD=1 ./deploy/deploy.sh build-base` to force a refresh,
for example to pick up newer Debian security packages or a refreshed Mooncakes
index. A cached base does not acquire security updates automatically: refresh it
on the operator's regular patch schedule, then run `upgrade`.
`MOONHUB_BASE_IMAGE` can select an operator-built **local** image instead; it is
checked, never downloaded or rebuilt. Do not combine it with `MOONHUB_BASE_REBUILD`.
An explicit base must match this checkout's dependencies and target architecture;
its source configuration is already baked in, so the CN switch cannot change it.

`MOONHUB_PULL=1` applies to the base's parent only when creating or forcing the
base. Application
builds never use `--pull` for the locally generated base. Use Docker's local
daemon builder; a remote builder with a separate image store cannot see these
local images. No registry is introduced by this workflow.

`build-base` also creates the convenience tag `moonhub-base:local` for direct
Docker/Compose builds. Run it first (with the desired mirror settings) before
manual `docker build` or `docker compose ... --build`; `deploy.sh build/upgrade`
select the dependency-specific tag themselves. `MOONHUB_BUILD_IMAGES=0` continues
to use only the prebuilt application images and does not require the base image.

### Build Download Sources

`deploy.sh` uses official sources by default. Set `MOONHUB_USE_CN_MIRRORS=1`
to switch both Debian packages and MoonBit toolchain downloads to domestic
endpoints with one environment variable:

```sh
env MOONHUB_USE_CN_MIRRORS=1 ./deploy/deploy.sh upgrade
```

| Setting | Debian packages and security updates | MoonBit installation | Mooncakes index/packages |
| --- | --- | --- | --- |
| Unset or `0` | `deb.debian.org` | `cli.moonbitlang.com` | Official defaults |
| `1` | `mirrors.ustc.edu.cn` | `cli.moonbitlang.cn` | USTC mirror |

For persistent settings, add `MOONHUB_USE_CN_MIRRORS=1` to `deploy/deploy.env`
(or the file selected by `MOONHUB_DEPLOY_ENV_FILE`). As with other deployment
settings, the settings file overrides the inherited shell environment. Only
`0` and `1` are accepted; invalid values fail before any service is stopped.
`deploy.sh` includes the switch in the base image identity used by all roles;
operators do not need to pass Docker build arguments themselves.

The `.cn` installer is the official installer linked from the MoonBit Chinese
download page. It downloads both the version-pinned toolchain and core from
`cli.moonbitlang.cn`, rather than fetching only the script there and downloading
archives from `.com`. Failed script downloads are not executed. The installer
also writes the image's Mooncakes `config.json`: domestic mode uses
`https://mirrors.ustc.edu.cn/mooncakes.git` for the index and
`https://mirrors.ustc.edu.cn/mooncakes` for downloads, with the API remaining
`https://mooncakes.io`. Runner jobs inherit this configuration into their private
Moon homes. Do not set `MOONCAKES_REGISTRY` to the mirror: its inferred index URL
would be incorrect. The switch does not change Docker Hub or npm, and no public
mirror guarantees every network path.

HTTP is used to bootstrap `ca-certificates` in the slim base image. Package
authenticity remains verified against Debian's bundled archive signing keys;
signature checks and Release expiry checks are not disabled. Mirrored security
updates can lag upstream. APT uses a 30-second connection/data timeout and at
most two retries per download; any failed index fetch fails the build. These
limits are not a total build timeout.

With domestic sources enabled, `DEBIAN_MIRROR` and `DEBIAN_SECURITY_MIRROR`
can override the two APT URLs in `deploy/deploy.env`. Their defaults are:

```sh
DEBIAN_MIRROR=http://mirrors.ustc.edu.cn/debian
DEBIAN_SECURITY_MIRROR=http://mirrors.ustc.edu.cn/debian-security
```

`MOONHUB_USE_CN_MIRRORS=0` ignores these overrides and uses the official sources.
HTTPS mirrors
require CA certificates to already be available in the base image; do not disable
certificate verification to work around bootstrap failures. Failed builds leave
the running deployment untouched. Verify the configuration with
`node scripts/apt-config-test.cjs`, `node scripts/moonbit-install-test.cjs`,
`node scripts/base-image-test.cjs` and `node scripts/deploy-script-test.cjs`.

## Bind a Public Key

MoonHub accepts OpenSSH **Ed25519** user keys. Private keys remain on
the client. Users must have activated their account by accepting their invitation
before a key can be registered.

Signed-in users can open **SSH keys** in the site header (or visit
`/-/settings/ssh-keys`) to add and revoke their own keys. The page shows each key's
SHA256 fingerprint, creation time, last use, and revocation status. Revoking a key
requires confirmation. These pages never expose another user's keys, including
when the signed-in user is a site administrator. Mutations require a session-bound
CSRF token.

Accounts change their own display name under **Profile** in the site header (or
`/-/settings/profile`). The username is read-only there because it names the
account's personal repository namespace.

Operators can still administer keys through the container CLI:

```sh
docker compose exec -T --user git web moonhub ssh-key-add root \
  --title laptop < ~/.ssh/id_ed25519.pub
docker compose exec --user git web moonhub ssh-key-list --user root
```

The add command prints the numeric key ID, username, and SHA256 fingerprint.
Revoke a key by its ID:

```sh
docker compose exec --user git web moonhub ssh-key-revoke 1
```

Revocation and account disabling reject new SSH connections and new Git commands
on an existing multiplexed connection. They do not forcibly terminate a transfer
that is already running. Revoked keys remain reserved in the database; register
a newly generated key rather than reusing a revoked one.

SSH reads have two configurable limits, in integer seconds from 1 to 2147483:

| Environment variable | Default | Behavior |
| --- | --- | --- |
| `MOONHUB_SSH_READ_IDLE_TIMEOUT_SECONDS` | `120` | Passed to Git `upload-pack --timeout` |
| `MOONHUB_SSH_READ_MAX_SECONDS` | `3600` | Total read deadline, starting before Git startup |

Compose passes these settings to the SSH container. Its entrypoint rejects empty,
zero, malformed or overflowing values and writes a private runtime sshd config
at `/run/moonhub-sshd/sshd_config`. Server `SetEnv` supplies the values to every
session; `AcceptEnv` still allows only `GIT_PROTOCOL`, so clients cannot override
the limits. For direct `moonhub ssh-serve` invocations, explicit
`--read-idle-timeout-seconds` and `--read-max-seconds` options override environment
values. Changing the Compose values requires recreating the SSH service.

An admitted read no longer blocks pushes, secret saves, visibility changes or
logical deletion. Privatization rejects new unauthorized reads while admitted
reads may finish. Reads check the original repository identity every second and
initiate cancellation when it is deleted. Cancellation requests termination, waits up
to five seconds, then force-kills Git. Cleanup retains the files and name
reservation until every reader's Git process has exited. A busy repository does
not delay cleanup of other repositories; its cleanup retries after one second.

Upgrades and rollbacks of this lock protocol must switch Web and SSH together.
First stop accepting SSH connections and terminate all existing SSH sessions,
then stop remaining old Web workers and management commands. Switch both
services to matching versions before reopening SSH.

## Create or Import a Repository

On a namespace page (`/<name>`), **New repository** creates an empty repository
and **Import via SSH** copies a remote repository. Team owners/admins and site
administrators may create repositories in a team; ordinary members may access
existing repositories but not create them there. Activating an account also
creates a personal namespace named after the username, and its owner creates
repositories there from **New repository** on the repositories page. Names are
reserved immediately, and a background worker prepares the
Git data before making it available through the browser or SSH. The status page
refreshes while work is queued or running. Failed operations can be retried or
discarded to release their reserved name.

Create a private bare repository in an existing namespace:

```sh
docker compose exec --user git web moonhub repo-create root/demo
git clone ssh://git@localhost:2222/root/demo.git
```

New repositories use `main` as their initial branch. Push an existing repository:

```sh
git remote add origin ssh://git@localhost:2222/root/demo.git
git push -u origin main
```

For an organization repository, first create the team in the web UI. For another
user's personal repository, first activate that user's account. The owner segment
must match the corresponding team's `name_key`.

Use `--visibility public` to allow anonymous Web browsing and Git over HTTPS
reads once the repository is ready. SSH uses registered keys. Team `owner`,
`admin`, and `member` roles may fetch and push. Site administrators may access
all registered repositories.

To import an existing bare repository, place it at
`/data/repos/<owner>/<name>.git`, owned by UID/GID `10001:10001`, then register it:

```sh
docker compose exec --user git web mkdir -p /data/repos/root
docker compose cp /absolute/path/existing.git web:/data/repos/root/existing.git
docker compose exec --user root web chown -R git:git /data/repos/root/existing.git
docker compose exec --user git web moonhub repo-create root/existing --import
```

Plain `--import` refuses reserved refs without changing Git. To archive them,
repeat the command with `--import --archive-imported-refs`. Automatic imports
do this before publication. Upstream `refs/pull/*` and `refs/moonhub/*` move
under `refs/moonhub/imported/pull/*` and `refs/moonhub/imported/moonhub/*`.
These hidden pins survive PR archive cleanup and garbage collection. A retry
recognizes archived refs. Resolve symbolic refs, missing objects or occupied
archive destinations before retrying. Branches and tags keep their names.

Import does not rewrite the Git history or default branch. It rejects non-bare
repositories and symbolic-link namespace aliases. Only import repositories from
trusted administrators: Git configuration and server-side hooks are executable
server configuration, not ordinary Git objects.

Register repositories with a team to make them available through Web and SSH.
Both Web and SSH require the [current database schema](../db/README.md).
SSH waits for Web readiness.

## SSH Import

Push mirrors have independent database-backed credentials and destination trust.
Repository managers initialize the destination and confirm its displayed SSH
host fingerprint in the mirror settings;
no import directory or credential files are needed. Authorize each mirror's
public key as a write-enabled deploy key at the destination. See
[push mirrors](../docs/mirrors.md).

An import is a one-time mirror of Git refs and objects, including branches and
tags. It preserves Git's cloned default branch and does not keep synchronizing
with the source. The upstream remote is removed after cloning. Submodule
repositories and Git LFS object storage are not imported.

Incoming user keys and outbound import identities are separate. Configure one
read-only import identity per team, using the team's `name_key` as the directory
name. For a team named `acme`:

```sh
mkdir -p deploy/ssh-import/acme
ssh-keygen -t ed25519 -N '' -f deploy/ssh-import/acme/id_ed25519
printf '%s\n' 'git.example.com:22' > deploy/ssh-import/acme/allowed_hosts
ssh-keyscan -t ed25519 git.example.com > deploy/ssh-import/acme/known_hosts.candidate
ssh-keygen -lf deploy/ssh-import/acme/known_hosts.candidate
```

Verify the candidate host-key fingerprint against the source server's trusted
console or administrator before renaming `known_hosts.candidate` to `known_hosts`.
Do not trust a key solely because `ssh-keyscan` returned it. Add
`id_ed25519.pub` to the source repository as a **read-only deploy key**, then run:

```sh
mv deploy/ssh-import/acme/known_hosts.candidate deploy/ssh-import/acme/known_hosts
chmod 600 deploy/ssh-import/acme/id_ed25519 deploy/ssh-import/acme/known_hosts deploy/ssh-import/acme/allowed_hosts
docker compose up -d --build --wait
```

Enter a source such as `git@git.example.com:group/repo.git` or
`ssh://git@git.example.com:2222/group/repo.git` in the team's import form. DNS
hostnames, IPv4, and bracketed IPv6 URI addresses are supported. Usernames and repository path
segments must use ASCII letters, digits, dots, underscores, and hyphens (the SSH
username does not accept dots); spaces, URL passwords, shell expressions,
parent-directory segments, and other transport protocols are rejected.

`allowed_hosts` contains one exact, lowercase `hostname:port` per line, including
`:22` for the default port. Blank lines and `#` comments are ignored; wildcard
hosts are not supported. A non-default port also requires a corresponding
`[hostname]:port` entry in `known_hosts`. This allowlist controls outbound network
access, including access to any internal Git servers you explicitly allow.
IPv6 allowlist entries use `[address]:port`.

When a source's normalized host and port exactly match this instance's configured
public or internal SSH endpoint, Moonhub treats it as a local repository import.
The requester must be able to read the source and manage the destination team.
The queued job records the source repository ID, then connects using
`MOONHUB_SSH_INTERNAL_URL`. The destination team's credentials, `allowed_hosts`,
and `known_hosts` must authorize that **internal** host and port, such as
`ssh:2222` and `[ssh]:2222`. This does not bypass SSH authentication or host-key
verification. Source permission is checked again before cloning and publishing.
Deleting a source fails the job even if another repository later reuses its name.
Changing the public address does not redirect already queued local or external
jobs. Other source endpoints are
used unchanged; configure the canonical address rather than unconfigured aliases.

Compose mounts `${MOONHUB_SSH_IMPORT_DIR:-./deploy/ssh-import}` read-only. At web
startup, the policy files and optional import key are copied into a private
runtime directory owned by the unprivileged service user. Symlink credentials are rejected. Private import keys
are never uploaded through the web UI, stored in Git, or included in the Docker
build context. Keep custom credential directories outside the checkout. Back up
this directory separately and protect it as a secret.
After changing credentials or host pins, run `docker compose restart web` and
retry a failed operation. User login keys are never used implicitly for imports.

### Self-service SSH import setup in the web UI

Personal namespace owners and organization owners/admins can also configure SSH
imports directly from `/<owner>/-/repositories/import/setup` without operator
directory mounts or restarting `web`:

1. Initialize a namespace-scoped Ed25519 import identity (kept separate from
   personal login keys and push mirror identities; private keys are generated on
   the server and never exposed for viewing or download).
2. Add the displayed public key as a read-only deploy key on the source repository.
3. Scan the source SSH URL's host key, verify the displayed `SHA256:` fingerprint,
   and explicitly confirm trust for that `(host, port)` scope.
4. Check connectivity/read access, then submit the import job. Key rotation,
   per-host trust revocation, and disabling self-service imports are available on
   the same page and persist in PostgreSQL across service restarts.

Self-service host scans and imports enforce the instance outbound network policy
(public IPv4 addresses only unless explicitly allowlisted in
`MOONHUB_MIRROR_ALLOWED_HOSTS`). When both self-service and deployment-managed
credentials exist for a namespace, enabled self-service credentials take
precedence for hosts explicitly confirmed in the web UI, and other allowed hosts
continue to fall back to deployment-managed credentials under
`MOONHUB_SSH_IMPORT_ROOT`. To migrate away from deployment-managed files, confirm
the source hosts and authorize the self-service public key, then remove the
namespace directory on the next restart.

Imports use strict host-key verification, no SSH agent or forwarding, and only
the selected team's identity. One repository operation runs at a time per shared
repository root. The timeout defaults to 300 seconds; set
`MOONHUB_IMPORT_TIMEOUT_SECONDS` to a value from 1 to 3600 if needed. Use volume
quotas when untrusted team administrators can import large repositories. Git
diagnostics are bounded, and failed attempts are cleaned out of staging. A shared
filesystem lock and publication marker let interrupted jobs recover after a
restart without exposing partially cloned repositories or replacing existing
repository data.

## Network and Operations

Default published endpoints:

- HTTP: `127.0.0.1:8080`, intended for a local reverse proxy.
- SSH: `0.0.0.0:2222`, using the single system login name `git`.

Set Compose interpolation variables in your shell or in the project's `.env`:
`MOONHUB_HTTP_BIND`, `MOONHUB_HTTP_PORT`, `MOONHUB_SSH_BIND`,
`MOONHUB_SSH_PORT`, and `MOONHUB_ROOT_USER`. For example:

```sh
MOONHUB_HTTP_PORT=8090 MOONHUB_SSH_PORT=2223 docker compose up -d --wait
```

### Git over HTTPS

Set `MOONHUB_GIT_HTTPS_ORIGIN=https://moonhub.example.com` in the Compose
environment and recreate the web container to show HTTPS clone URLs in the
repository **Code** menu. Keep the HTTP upstream bound to loopback or a
trusted private network. Terminate TLS at the reverse proxy and forward each repository's Git smart HTTP
routes to the web service, both with and without the `.git` suffix:
`/<owner>/<repo>.git/{info/refs,git-upload-pack,git-receive-pack}` and
`/<owner>/<repo>/{info/refs,git-upload-pack,git-receive-pack}`.

```sh
git clone https://moonhub.example.com/team/repository.git
git clone https://moonhub.example.com/team/repository
```

Anyone can clone a public, ready repository. For a private repository, enter
your MoonHub username and use a personal access token as the password when Git
prompts. For pushes, create a token with **Git over HTTPS read and push**
permission in **Access tokens**. Your account also needs write access to the
repository. Branch protection applies to HTTPS and SSH pushes.

Forward the `Authorization` and `Git-Protocol` headers and disable caching for
these routes. Support chunked uploads and streamed download responses. Align the
proxy body limit with the application limit of 1 GiB per push request and allow
enough time for the upload and Git processing. The Web service uses temporary
disk space for up to four simultaneous push uploads.

### Public SSH Address

Site administrators can open **Site settings** from the **Administration**
group in the sidebar, or from the account menu (`/-/admin/settings/ssh`),
and save the hostname/IP and port that clients can reach. The SSH username is
fixed to `git`. Repository pages expose this address in a **Clone** menu with a
copy button. Without a configured public address, the menu reports that it is
not configured; it never guesses from HTTP headers or exposes a container name.

The effective endpoint uses `MOONHUB_SSH_PUBLIC_URL` when nonempty, otherwise the
database setting. An environment override must be a complete endpoint such as
`ssh://git@git.example.com:2222` (no repository path). It makes the admin form
read-only; removing it restores the saved database setting. Database edits apply
on the next request. Environment changes require recreating the web container.

The deployment-only `MOONHUB_SSH_INTERNAL_URL` defaults in Compose to
`ssh://git@ssh:2222`. It is shown read-only to administrators and is used only
for same-instance imports. It is separate from the public address and from
`MOONHUB_SSH_BIND` / `MOONHUB_SSH_PORT`, which control Docker port publishing.
Editing the website setting does not change listeners, DNS, firewall rules, or
Docker port mappings. For host-side preview use `127.0.0.1:12222`; remote clients
need a reachable domain/IP instead of loopback.

Use a TLS reverse proxy for public HTTP access and publish only the intended SSH
port through the host firewall. Port 22 also permits the usual
`git@host:owner/repository.git` form.

Verify the server fingerprint through the deployment's trusted console before
accepting it on a client:

```sh
docker compose exec ssh ssh-keygen -lf /var/lib/moonhub/ssh/ssh_host_ed25519_key.pub
docker compose ps
docker compose logs -f web ssh
```

OpenSSH permits public-key authentication only. User commands are restricted to
Git fetch and push, and shell access, PTYs, SFTP, forwarding, user startup scripts,
and arbitrary client environment variables are disabled. Git protocol v2 is
supported through `GIT_PROTOCOL`. Each push has a 1 GiB input limit and incoming
objects are checked by Git. Git LFS, upload-archive, deploy keys, and
per-repository role overrides are not part of this version.

Repository pages include **Issues** and **Merge Requests**. Team administrators
configure exact-name branch protection from the MR list. Protection is enforced
by MoonHub's receive hooks, including for administrator pushes.
Use the same image version for web and SSH when upgrading. See
[collaboration behavior and architecture](../docs/collaboration.md) for review,
merge recovery, limits and permissions.

Configure SMTP in **Site settings > Email delivery**; saved settings apply to
subsequent deliveries without restarting Web. The default file transport writes
messages under `/data/mail_outbox`. See [email delivery](../README.md#email-delivery).

For manual Compose builds, refresh/check the dependency base with
`./deploy/deploy.sh build-base` before `docker compose build web`.
Before upgrading, drain work, stop writers and take a complete backup of
PostgreSQL and both named volumes at the same recovery point. The wrapper
archives volumes and images. Arrange PostgreSQL backup independently, or use
tested point-in-time recovery covering the interval with writers stopped.
For manual upgrades run `docker compose run --rm --no-deps web python3 scripts/pr-sha-refs.py upgrade`
with the new image after backup. Once [schema verification](../db/README.md)
succeeds, run `docker compose up -d --no-build --wait`. Restore the
pre-upgrade PostgreSQL backup when reverting to an older image.
Preserve the SSH host-key volume on restore to keep the server identity. **`docker compose down -v`
deletes the repositories, local files and SSH host keys**.

For production, use the tracked deployment wrapper after pulling a clean Git
revision. It builds all images while services remain up. For an existing
Compose project, keep Web running for the preflight. The wrapper compares the
database and schema seen by the running and candidate images and checks the
PostgreSQL directory and volume names against the current mounts. Run
`./deploy/deploy.sh check-upgrade` with a locally prepared candidate to repeat
these checks without switching. The candidate also reads the live data volume
through a read-only mount and checks Git objects, repository jobs and pending
transfers. Production runs this probe before pausing providers and again after
draining. Failure at either probe leaves Web and SSH running. The offline
upgrade inventories the frozen data again after backup. A new project with no containers can still
bootstrap through `upgrade`. After successful checks the wrapper stops the
target services and creates a consistent volume backup. A one-off Web container
runs the [PR ref and database upgrade](../db/postgres/pr-sha-recovery.md#automated-upgrade).
Web and SSH start only after verification succeeds. Set
`MOONHUB_MIGRATION_TIMEOUT` in seconds (default 600) to adjust the budget for
each inventory query and the database command independently of Git and service health checks.
Restore uses the archived image and its matching database backup. It skips
the candidate image’s initialization command.

```sh
./deploy/deploy.sh upgrade
```

Pipeline execution uses Linux, Windows and macOS VM providers. Linux VM guests run the Runner directly and use their local Docker Engine for workflow containers, services and Docker actions. Configure VM providers through the pipeline administration UI or the native `moonhub-runner` executable. Legacy provider overlays and image release paths were retired.

For production Web/controller upgrades use `deploy/production.sh` and the SSM workflow described in [production deployment](production.md). Preserve the Compose project, PostgreSQL configuration, repository volume and SSH host-key volume. Runner AMI updates use the independent VM bundle release path in [runner releases](runner-releases.md).

## Webhook destinations

Web sends signed repository Webhooks over HTTPS to public IPv4 receivers.
For trusted internal endpoints, configure comma-separated exact origins in
MOONHUB_WEBHOOK_ALLOWED_ORIGINS and restart Web. See
[Webhook policy and upgrade requirements](../docs/webhooks.md).

## Verification

For deployment clones, use [repository-scoped deploy keys](../docs/deploy-keys.md)
instead of a root/user SSH key. The guide covers server-side generation, strict
host verification, read-only registration and rotation. Upgrade Web and SSH
together so trusted receive hooks use matching executables. Rollback restores the matching backup.

```sh
node scripts/test-module.cjs moonhub_server
node scripts/test-module.cjs moonhub_shared_types
node scripts/test-module.cjs moonhub_domain
node scripts/test-module.cjs moonhub_api
node scripts/test-module.cjs moonhub_diff_protocol
node scripts/test-module.cjs moonhub_io
node scripts/test-module.cjs moonhub_runner_protocol
node scripts/test-module.cjs moonhub_runner_runtime
node scripts/test-module.cjs moonhub_runner
node scripts/test-module.cjs moonhub
bash scripts/docker-smoke.sh
node scripts/deploy-script-test.cjs
```

Tests run separately from Docker image builds, through the commands above or
[GitHub CI](../docs/github-ci.md). Build browser assets before local Web tests
as described in the root README. Run checks before deploying a revision. A
successful image build is not a test result.
Production image builds retain module-scoped `moon -C moonhub_server build --target native --release --deny-warn`
and the C launcher's compiler warnings as errors.

The smoke test builds the image and uses a uniquely named Compose project,
a private PostgreSQL 16 container, temporary bootstrap secret, dynamic
loopback ports and disposable volumes. It
checks activation, self-service web key binding, team repository creation,
SSH import with a rejected host key followed by a successful retry, branch/tag
preservation, push/clone/fetch with binary data, forbidden commands and forwarding,
unknown keys, restart persistence, trusted timeout values in actual SSH sessions,
rejection of client environment overrides, idle and total read deadlines, and revocation on
both new and existing SSH connections after web revocation. Its cleanup removes only its own test
containers and volumes. Set `MOONHUB_SMOKE_SKIP_BUILD=1` to test an already built
`moonhub:local` image.

Recovery drills restore Web/controller Compose images and PostgreSQL data. Runner VM state is recreated from the tested AMI and bundle release.
