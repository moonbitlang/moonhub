# Package Architecture

The workspace contains ten modules. `moonhub` publishes the standalone client,
`moonhub_server` contains the server and administration entry point,
five libraries provide domain, API, shared types, I/O and diff types, `moonhub_runner_protocol`
contains runner wire/data protocols, `moonhub_runner_runtime` executes leased
jobs, and `moonhub_runner` contains provider/controller services and the runner
executable. The CLI does not depend on server or runner modules.

## Responsibilities

| Package | Owns |
| --- | --- |
| `moonhub_shared_types/ids` | Positive database identifiers and edit versions tagged by resource type (Core only) |
| `moonhub_shared_types/dispatch` | Manual run requests and bounded dispatch inputs and jobs shared by CLI, Native API, MCP and pipeline forms (Core only) |
| `moonhub_api/v1` | Versioned CLI, REST and MCP requests and responses |
| `moonhub_shared_types/environment` | Linux environment definition, effective labels and system matching (Core only) |
| `moonhub_domain` | Shared account/repository identities, name and path validation, public errors and diagnostic redaction |
| `moonhub_diff_protocol` | Shared versioned diff worker/data protocol and resource limits |
| `moonhub_runner_protocol/pipeline/*` | Action, environment and runner wire protocols shared with server services |
| `moonhub_runner_runtime/runner` | Single-job process execution, downloaded JavaScript/composite actions, bounded streaming logs, lease watchdog, cancellation and HTTP protocol client |
| `moonhub_runner_runtime/runner/cli` | Single-assignment execution CLI used by the runner executable and server administration commands |
| `moonhub_runner_runtime/runner/platform` | OS detection, safe paths, minimal OS environment and private Windows directory ACLs |
| `moonhub_runner/cmd/moonhub-runner` | Standalone provider/controller and worker executable |
| `moonhub_runner/provider` | Standalone Docker/ASG controllers, local Tart VM workers, config synchronization and execution cleanup |
| `moonhub/cli` | Remote collaboration commands, HTTP client, private credential storage and terminal output; no database or Web dependency |
| `moonhub/cmd/moonhub` | Standalone remote CLI entry point for native builds and Wasm execution through `moonx` |
| `config` | Environment loading and primitive configuration parsing |
| `releases` | Repository versions, immutable published assets, fs/S3 locations and cleanup journals; no Pipeline or Web dependency |
| `storage` | Backend-neutral object storage, filesystem and S3 adapters, bounded streams and integrity checks; no business, database or Web dependency |
| `database` | PostgreSQL connection/transaction adapter, schema initialization |
| `database/<domain>` | Typed queries, parameter binding, storage formats and row decoding |
| `moonhub_io/filelock` | Ownership of open lock files, shared/exclusive acquisition, timeout/cancellation cleanup and explicit idempotent release; only async filesystem dependencies |
| `gitops` | Git reads, bounded merge operations, revision parsing and safe lock paths with repository timeout policy |
| `git_transport` | Shared Git process protections, receive hook input, and authenticated user HTTP receive hooks |
| `diff/compute` | Pure MoonDiff calculation and original-file coordinate projection |
| `moonhub_server/cmd/moonhub-diff-worker` | One-request isolated diff executable; protocol IO and pure calculation only |
| `identity` | Login sessions, accounts, personal namespaces, teams, invitations and profiles |
| `mail` | Delivery settings, transactional outbox claiming and delivery worker |
| `repository` | Repository authorization, registration, provisioning/import jobs, SSH endpoint configuration, durable ref-update events, recovery, outbound push mirrors, settings and repository file cleanup |
| `attachments` | Repository-scoped image/file metadata, filesystem storage, inline image conversion, transactional references and durable attachment file cleanup |
| `webhooks` | Repository webhook configuration, signed delivery, leased retries and history; push capture belongs to repository and event projections to database triggers |
| `collaboration` | Issues, merge requests, reviews, scoped queries, branch rules, SHA-bound check requirements, review requests, transactional notifications and workers |
| `moonhub_runner_protocol/pipeline/actions` | Shared action-reference, path and input-name validation; no execution, database or Web dependency |
| `moonhub_runner_protocol/pipeline/environment` | Runner profiles, probes and validation of shared environment definitions |
| `pipeline/workflow` | Bounded GitHub Actions workflow subset, normalized definitions and validation; no database or Web dependency |
| `pipeline` | Manual creation/reruns, workflow discovery, push/release/schedule trigger consumption and MR check orchestration, trusted job Git receive transport; composes atomic Runtime and Results snapshots |
| `pipeline/runtime` | Run records and queries, transactional snapshots, providers, scheduling, leases, steps, logs, bounded job reports, source delivery and dependency grants, secrets/variables, owned named checks and live Job API authorization |
| `pipeline/results` | Artifact/Cache credentials, RPCs, capabilities, block/object storage, quotas, downloads and cleanup |
| `pipeline/oidc` | Optional issuer configuration, live execution credentials, claims, bounded signing, discovery and JWKS |
| `moonhub_runner_protocol/pipeline/protocol` | Versioned runner request/response types and limits; no database or HTTP dependency |
| `ssh` | SSH keys, authentication, Git transport and trusted receive hook entry points |
| `web` | Application composition, dependency providers and server lifecycle |
| `web/api/native` | Native v1 routes, credentials, typed request decoding, body limits and HTTP tests |
| `web/api/github` | Complete GitHub v3 REST module and bounded GraphQL module, compatibility credentials, DTOs, URLs and HTTP tests |
| `web/api/common` | Bounded JSON reads, field/number/header parsing, response commitment tracking and bare router misses; protocol policy is injected |
| `web/git_http` | Git Smart HTTP discovery and RPC, Basic token authentication, and bounded transfers |
| `web/commands` | Typed repository, protection, issue and MR writes shared by REST and MCP |
| `web/dto` | Shared REST, MCP and browser pipeline serialization; no direct Moonback, HTTP or database dependency |
| `web/pipeline_api` | Runner machine API, Artifact/Cache RPC, Blob and OIDC HTTP endpoints and execution integration tests |
| `web/mcp` | Stateless MCP 2026-07-28 HTTP transport, tool catalog, business-service adapters and HTTP tests |
| `web/context` | Typed dependency keys, request/session context, authentication, CSRF and request validation |
| `web/ui` | Shared page layout, navigation, reusable presentation and HTML/page-response negotiation |
| `moonhub_server/web/spa` | Serializable authorized page trees, trusted-template adapter and shared Rabbita document view; native and JS |
| `moonhub_server/web/client` | Browser-only Rabbita state, page subscriptions and hydration entry point |
| `web/assets` | Asset manifest, asset tags and static file serving |
| `web/views/*` | Feature-specific routes, request handling, rendering and HTTP tests |
| `database/test_support` | Disposable PostgreSQL databases, typed test data and database error simulation |
| `test_support` | Git fixtures, mock import transport, SMTP server and cross-component setup |
| `web/assembly` | HTTP middleware order, asset providers and repository authorization policy |
| `web/testkit` | Per-test PostgreSQL, named sessions, listener and application lifetime |
| `web/testkit/http` | HTTP clients, form tokens, headers and response parsing |
| `web/testkit/page` | Explicit page modules with production middleware |
| `web/testkit/repository` | Disposable Git clones and optional Git, Diff, Release and machine API services |
| `web/testkit/browser` | Read-only public repository catalog with an explicit access policy |

The page packages are grouped by feature, not by individual URL:

```text
web/
  app.mbt
  dependencies.mbt
  server.mbt
  context/
  api/
    native/
    github/
    common/
  commands/
  dto/
  pipeline_api/
  ui/
  assets/
  views/
    auth/
    account/
    namespaces/
    repositories/
    issues/
    merge_requests/
    settings/
    pipelines/
    releases/
    notifications/
  assembly/
  testkit/
    http/
    page/
    repository/
    browser/
```

Each `views/*` directory has its own `moon.pkg` and tests. Related list, detail,
creation and editing pages live together. Repository browsing and management
share one page package. `views` means the entire page feature, not only its HTML
template. Business services remain outside `web/`.

The PostgreSQL initialization scripts live in `db/`. Run commands from the module root so
schema and fixture paths resolve. See [database
initialization](../db/README.md).

Workflow reads persisted run contexts into the shared v1
`RunContext` and applies snapshot defaults at the read boundary. It imports
the runner protocol for matrix strategy and job dependencies. The coordinator
builds a typed execution context, and the runner protocol owns its
string encoding. The runtime and providers exchange the same completion
record. The runtime builds push, release, dispatch and pull request snapshots
from one `RunEvent` and reuses stored events on reruns.
See [JSON contracts](typed-json.md) for compatibility rules.

## Dependency Direction

The `domain`, `api/v1`, `environment`, `dispatch` and `diff/protocol` packages support native,
Wasm, Wasm GC and JavaScript. Only `filelock` requires native. The browser's
`web/client` ESM entry exports attachment rules from `domain` and diff settings
from `diff/protocol`. The server checks image signatures independently of the
browser's MIME hint.

The CLI uses the five libraries listed in `scripts/workspace-modules.cjs`. `moonhub_server` uses shared types, runner protocols and
`moonhub_runner` provider services. The server launches the standalone runner
for job execution instead of embedding its runtime commands.
`moonhub_runner_runtime` depends on `moonhub_runner_protocol`, while
`moonhub_runner` depends on runtime, protocol and I/O. `moonhub_runner_protocol`
depends on `moonhub_shared_types/environment`, which also supplies the v1 job
environment type. Publish shared types, domain, API, diff protocol, I/O, runner protocol, runner runtime, runner/provider
and CLI in that order. `config`
and `filelock` have no local package dependencies. `database` and `gitops`
depend on shared `domain`; `gitops` also uses `filelock`. `identity` and
`mail` use `database` and `domain`.
`repository` composes identity, database, Git and configuration services;
`collaboration` builds on repository authorization. `ssh` uses repository and
collaboration services. `web` is the outer application adapter.

`pipeline/workflow` depends only on `dispatch`, `pipeline/actions`, `pipeline/environment`,
`moonbit-community/yaml` and core packages. Protocol, provider and runtime share
the environment package without Web dependencies. The runner runtime owns task
execution. The runner module owns provider/controller lifecycle and composes the
runtime for standalone operation.
`pipeline → pipeline/results → pipeline/runtime` is the production service
direction. Orchestration may also call Runtime directly; OIDC depends on Runtime.
None of the three service packages may import orchestration, even in tests.
Runtime never imports Results or OIDC. The `database/runtime` queries own the
shared attempt join. The read-only `LiveAttempt` validates lease, execution identity,
cancellation and current authorization within the caller's transaction. Job
permission consumers decode the workflow on demand; Artifact validation does not.
Runtime provides the transactional snapshot writer and shared cancellation logic.
Orchestration calls Results to capture (or copy on rerun) Cache scope in that same
transaction, so a failure rolls back the entire snapshot.

Results uses `storage` for object bytes and owns authorization, quotas and cleanup
intent metadata. Results and OIDC each hold the database and an injectable clock;
Results also owns storage configuration and download concurrency, while OIDC owns
the optional issuer. Runtime's coordinator holds only the database and clock.
Tests compose all services with the same controllable clock. File, network and
signing operations stay outside database transactions.

`web/pipeline_api` owns the machine API and its HTTP tests. It is mounted
independently of browser authentication, with the existing paths and middleware
order. `web/dependencies.mbt` publishes three app-scoped typed dependencies;
feature modules obtain Runtime, Results and OIDC during initialization with
`ctx.require`. `web/server.mbt` owns lease reconciliation and Results cleanup.
The Pipeline page package retains list/detail/polling, provider management,
secrets/variables forms and authorized durable downloads. Artifact and Cache RPC
and signed blob routes remain independent of browser authentication, while
durable download links require repository read access; see
[Artifact v4](artifact-v4.md). The independent
`moonhub_runner_runtime/runner` package executes assigned shell steps and
JavaScript/composite actions. `moonhub_runner/provider` owns Docker/ASG
controllers and workers plus the local Tart backend.
`moonhub_runner/cmd/moonhub-runner` is the standalone runner and provider entry
point. Server administration retains local runner and provider commands.
`moonhub_server` owns the server and administration command entry point. The default Web/SSH services do not include a
provider; use the dedicated Compose overlay or standalone controller. See
[Pipeline operation](pipelines.md).

MR checks add a one-way dependency from `pipeline` to `collaboration`.
Collaboration owns required workflow policies, execution approval, SHA-bound
check records and the merge gate; it does not import Pipeline or the workflow
parser. Pipeline prepares workflows from pinned candidate commits and publishes eligible
immutable merged-tree runs under the repository write lock. The schema links
each run to its check and propagates the latest linked run's state
transactionally through a PostgreSQL trigger. Web owns the check worker lifetime.
The two feature page packages use business APIs and link to each other by URL,
never importing one another. See [MR checks](merge-checks.md) for trust and
lifecycle semantics.

Only packages under `web/` import Moonback. Business packages take explicit domain values and
database handles, never HTTP requests, HTML or module contexts. The database's
driver and row representation are opaque outside `database`. Collaboration
queries return typed results; routes and views do not construct SQL or decode
database rows. SQL select fragments and row decoders remain package-private.

Page packages depend on business services and shared Web infrastructure.
They cannot depend on sibling pages or the full application, including through
test helpers. Shared rendering belongs in `web/ui`. API adapters are likewise
independent. Cross-page and cross-protocol HTTP tests live in `web/*_wbtest.mbt`.
Only those tests assemble the production `app_module`.

Production packages never import `database/test_support`, `test_support` or any
`web/testkit` package. Use test imports for fixtures. Within fixture source,
only `test_support` and the root `web/testkit` may use `database/test_support`
as `@db_test`. Business tests do not import Web packages or start an HTTP server.

Feature tests pass a Moonback module to `@page_test.with_test_app`. Its callback
receives the port, database and a fresh `TestSessions` with `alice`, `bob` and
`admin` cookies. The page fixture installs the same metrics, security headers,
error handling, authentication, login gate and repository authorization policy
as production. Use the seeded database alone for ordinary issue operations.
For writes to Git, pass `@page_test.pages(feature)` or a protocol module to
`@repo_test.with_repository_test_app`. It owns one private clone per invocation.
The read-only browser fixture is limited to a seeded public catalog. Permission
tests use authenticated fixtures and exercise the actual access policy.
See [Web test measurement and migration](web-testing.md) for the inventory,
resource guard and focused validation commands.

Check the compiler-resolved graph (including test import kinds) with:

```sh
node scripts/check-package-boundaries.cjs
```

The allowlist in that script makes dependency direction explicit. Update it
deliberately when introducing a package or changing an architectural boundary.

## Git object reads

Every server Git process uses `gitops.git_command_args`, which sets
`--no-replace-objects`. Commands targeting a bare repository go through
`gitops.git_args`, which also sets the Git directory and disables paging.
`git_transport` applies the same policy to SSH and Smart HTTP. CI source
preparation, archives, imports, outbound mirrors and maintenance use these
builders too. A commit ID and path therefore identify the same content during
review, browsing, download, testing and merge, even with packed replacement refs.

This policy leaves authorization, ref visibility and write rules in their
respective services. Ordinary pushes cannot write `refs/replace/*`. Authorized
mirror imports preserve existing replacement refs, and outbound mirrors push
only permitted branches and tags. No read needs to enumerate replacement refs
or rewrite history. The [upgrade preflight](../db/postgres/pr-sha-recovery.md#replacement-refs-and-git-locks)
still blocks affected repositories on schemas 84–87 until an operator
reconciles the historical review and check results.

## Web Initialization

Web features are `Module` values, not factories accepting shared parameters.
The main app initializes `browser_resources_module` and `services_module`
before installing feature modules:

1. Bootstrap configuration supplies repository/assets roots, the existing
   database handle and optional SSH/import settings.
2. Providers load the asset manifest once per main app and publish dependencies
   with `ModuleContext::provide`.
3. Each feature calls `require` during initialization and captures the resulting
   dependencies in its handlers. Only optional import settings use `resolve`.
4. `BrowserAccess` groups the repository visibility and authorization policies.
   Production providers enforce the database-backed policy; browser fixtures
   explicitly inject a test policy. There is no permissive production default.

Dependencies are app-scoped. Mounted static assets and the main application
have separate Moonback containers, so their composition roots initialize their
own resources. Only these composition roots read custom bootstrap config.
The server owns database and worker lifetimes; providers borrow the database
and never close it.

Structured diff uses an application-scoped `gitops.DiffExecutor`, registered at
the Web composition boundary and required by feature/API/MCP modules. Gitops
loads fixed comparison manifests and bounded blobs, and runs the standalone
worker under deadlines and cancellation. It imports only `diff/protocol`;
MoonDiff calculation stays out of the server process. Shared rendering lives
in `web/ui`; session endpoints remain in the MR/repository feature packages.
Inline comment preparation happens before repository locking, then the write
section rechecks authorization and the observed SHA range. See
[Structured diff](moondiff.md) for the protocol, limits and runtime configuration.

Repository ref-update events are below Pipeline in the dependency graph. SSH and
HTTP hooks and the merge worker record them without importing Pipeline. The Pipeline
worker consumes their immutable commit IDs under the repository write lock and
creates deduplicated workflow runs. Recovery of prepared Git updates happens
before subsequent managed writes, independently of workflow parsing. Web owns
the push worker lifecycle and the repository-level opt-in form.

Push mirror configuration, ref intents, snapshotting and delivery workers belong
to `repository`; `web/views/repositories` owns the authorized settings forms.
The source write lock covers only the local snapshot; a separate per-mirror lock
serializes external transfers and configuration changes. Per-mirror keys and the
per-mirror destination host-key pins and pending fingerprint confirmations live
in the database. Repository managers initialize and explicitly confirm each
destination before enabling sync. Mirror transport
settings are independent of SSH import configuration; transfer-only credential
files are generated and cleaned by the worker. See [push mirrors](mirrors.md).

SSH reads, repository writes, creation, publication and Git cleanup share a
permanent control file at `<root>/.locks/repositories/<sha256>.lock`, where the
digest is SHA256 of the UTF-8 normalized `owner/repository` name. Mirror
operations use `<root>/.locks/mirrors/<id>.lock`. Control directories use mode
`0700` and files with `0600`; symlinks and unexpected file types are rejected.
Keep these files for the lifetime of the storage root, including after deleting
or rebuilding a repository. Removing a control file can split queued writers
between different inodes. SSH reads hold the name's shared control lock only
during admission; pushes, deletion and other mutations hold its exclusive lock.
Each admitted read also holds a shared lock at
`<root>/.locks/repository-readers/<repository-id>.lock` until its Git process has
exited. These positive-ID reader controls follow the same permissions, path
validation and permanent-inode rules. Reads can overlap without delaying writes.
Blocking lock acquisition retains the 15-second timeout.

Requests capture the repository ID, team ID and name before asynchronous work.
After acquiring the control lock they recheck access and that exact identity,
before resolving the Git path. SSH reads additionally acquire the original ID's
reader lock before path resolution, recheck authorization once more, start the
managed Git process, and then release the name lock. SSH writes retain the
exclusive name lock through Git exit and ref-event recovery. A read's task group
checks the original scope immediately and every
1000 ms; deletion, identity changes and validation errors cancel the process.
Visibility and credential permissions are admission checks: an authorized read
may finish after privatization. It never rebinds to a same-name replacement.
Cancellation sends a termination signal, waits up to 5000 ms, then force-kills
Git. The group waits for process exit on success, failure, timeout and external
cancellation before releasing the reader lock. The application entry point
supplies an upload-pack idle timeout (120 seconds) and total deadline (3600
seconds, starting before process startup); both accept 1..2147483 integer seconds.
Secret form and JSON handlers capture the original scope before reading the
request body and pass it to `pipeline.save_secret`. The business service
validates that identity under the write lock, rechecks account, write and
management permissions, and uses the original ID for secret storage and audit
records.
Creation and import publication use the same name lock; imports transfer data
in private staging, then verify the running job and staging token
before publishing. Deletion locks the repository name and row, rechecks
identity, access and busy resources, and atomically journals files with the
cascading database deletion. Logical deletion does not wait for reader locks;
its journal reserves the name until physical cleanup finishes. Git cleanup tries
the exclusive name lock and then the exclusive original-ID reader lock without
waiting, before checking the journal, live owners and paths, even when files are
already gone. Mirror cleanup also tries its resource lock without waiting. A
busy resource releases acquired handles and retries one second later without
incrementing failures; real errors retain failure history and the existing
backoff. Batches of 100 are ordered by `next_attempt_at, id` so repeatedly busy
resources cannot starve later work. An interrupted cleanup safely resumes its
journal on restart.

Repository owners and administrators can transfer a repository from
**Settings > Danger Zone** to another namespace they manage. Transfer preserves
the name, visibility, repository ID and repository-scoped data, including deploy
keys and Actions secrets. Membership permissions follow the new namespace, and
mirrors and webhooks continue to check their creator's access there. Old Web
and SSH paths do not redirect; existing clones need the new remote URL.

Transfer takes both exclusive name locks in namespace order, then an exclusive
reader lifetime lock. Git reads through SSH, the Web UI, and the API hold a
shared lifetime lock on the authorized repository ID so a paused read cannot
follow the name to a different repository. Transfer refuses unfinished Actions,
queued or running merges, active mirror syncs and sending webhooks. A database
journal reserves the new name and temporarily marks the source unavailable
while its bare Git directory is renamed without replacing an existing path.
A final transaction commits the new namespace, rewrites referenced attachment
links in issues and pull requests and queued email, restores availability,
audits the move and clears the journal.
The cleanup worker rolls back interrupted transfers under the same
locks; if both or neither directory exists it keeps the journal for operator
inspection rather than choosing a directory. Pending webhook deliveries and
collaboration email claims wait for the journal to clear before evaluating the
current namespace permissions. Queued email links are retargeted in the final
transaction; a transfer waits for an already claimed collaboration email.
Mutations using captured repository scopes validate that identity inside their
database transaction, so reusing the old path cannot redirect stale writes.

When locks nest, acquire the mirror lock, then the repository name lock, then
the reader lifetime lock if needed, then a short database transaction.
Filesystem operations stay outside database transactions.

`filelock.acquire` and `filelock.try_acquire` take ownership of an already open
file, including when acquisition fails, times out or is cancelled. Callers must
not use the original file after handing it over. The opaque `FileLock` exposes
only synchronous, idempotent `close()`, which explicitly unlocks before closing
the file so inherited or duplicated descriptors cannot extend the lock lifetime.
Callers retain path validation, permissions and business error mapping. Git
locks wait up to 15 seconds; attachment uploads wait until acquired or cancelled;
attachment cleanup and import workers skip contended locks; Tart waits one second.
Attachments, repository workers and the standalone provider use `filelock`
directly, without adding Git or business dependencies to the provider. Early
close followed by deferred close is supported, including SSH reader admission.

A mirror worker selects an ID, locks it, locks the repository and mirror rows, and
only then creates its data directory. A failed claim creates no data directory.
Deletion holds only the repository lock and rejects a syncing mirror through
its transactional busy check; it never waits for a mirror lock while holding
the repository lock. Mirror network transfers release the repository lock after
taking their local snapshot.

The browser rendering boundary is described in [frontend architecture](frontend.md).
`moonhub_server/web/spa` has no business or HTTP dependency. It holds only presentation data;
`moonhub_server/web/client` never imports business service packages. Existing feature templates
remain server-owned and both initial rendering and later
navigation use the same Rabbita document view. Both targets use the published
Rabbita version declared in `moonhub_server/moon.mod`, including its public attribute escape hatch.

Rendering functions retain explicit page data arguments. DI is confined to
initialization, not used as a global service locator inside business code.

## Tests

For package subsets, run `moon -C <module> test --strip <package paths>`.
Package paths are relative to the selected module, so runner protocol packages
are tested from `moonhub_runner_protocol` and server orchestration packages
from `moonhub_server`.

The `filelock` suite runs on Linux, macOS and Windows. Unix tests retain a libc
`dup()` descriptor and require immediate independent acquisition after the lock
handle closes. Other tests cover ownership on contention, timeout, cancellation
and errors, plus repeated close through aliases.

The Linux self-check runs `node scripts/repository-deletion-smoke.cjs` after
the native build. It uses separate Web and SSH processes, pipe/FD barriers and
a disposable PostgreSQL/Git fixture to verify parallel SSH reads, writes and secret
saves during stalled reads, privatization, deletion cancellation, process reaping,
idle/total timeouts, private replacement ref isolation and rejection of stale SSH
readers and writers after a same-name rebuild. HTTP tests hold the last request body
byte, signal when the handler has claimed its stream, and then delete or rebuild
the repository before completing secret form and JSON submissions. Python 3
supplies the fixture's control-lock holder; no external SSH server or service is
required.

Each production package owns its tests. Run a module's native suite with:

```sh
npm ci --prefix moonhub_runner_runtime/runner/actions --ignore-scripts
node --test moonhub_runner_runtime/runner/actions/runtime.test.mjs
npm ci --prefix js
npm run build --prefix js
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
```

The frontend build generates the ignored `assets/` directory and icon CSS.
Web tests need these assets; build them after cloning and rebuild after changing
frontend sources or dependencies. Business package tests do not need them.

The shared fixtures use disposable PostgreSQL databases and create temporary Git repositories on demand.
Service tests do not need a configured deployment. HTTP tests use ephemeral
loopback ports. Tests retain existing authorization, initialization, concurrency,
recovery and error-redaction coverage, plus DI failure/isolation checks and
typed query pagination coverage.

Before committing, run `moon check --deny-warn` in each workspace module, then
`moon fmt`, followed by `moon info` in each module. Review the generated `.mbti`
and formatting changes, then run the tests and the package-boundary check. The
tracked pre-commit hook enforces this sequence; see
[hook setup and index safety](../.githooks/README.md).

Collaboration owns review requests, subscriptions, event fan-out and Inbox
queries. Database triggers create notifications and optional email outbox rows
transactionally with activity; the mail worker rechecks current
access/preferences at claim time. `web/views/notifications` owns Inbox routes
and HTTP tests. Web starts the comparison worker independently of Pipeline.
Repository ref transactions schedule comparisons for affected open MRs, including
drafts. Collaboration captures and pins branch tips under the write lock, compares
them under the repository lifetime lock and publishes only the current generation.
Shared subscription rendering lives in `web/ui`.

The two REST adapters are separate packages and cannot import each other,
including in tests. `web/api/common` depends in production only on `domain`,
Moonback, async and core. It takes callbacks for protocol error policy and
parameters for accepted authorization headers; credential acceptance, DTOs,
error mapping and URL generation remain in each adapter. Response tracking
prevents rewriting a response after its headers have been committed. Native
attachment Markdown preparation stays in the native package, and Job Git
uses common header parsing without depending on GitHub Release helpers.

`web/dependencies.mbt` assembles each application separately. Native requires
its repository, diff, SSH, webhook, Runtime and Release resources. GitHub REST
requires only database, repository root, Runtime, Results, Release service and
public origin; GraphQL requires only database, Runtime and Release service.
An injected Release service lets GraphQL initialize without a repository root.
MCP has its own assembly. Configured service instances retain their clocks and
storage settings; adapter initialization obtains resources through `ctx.require`.
Cross-protocol integration tests live in `web`; shared HTTP test requests in
`web/testkit/http` always specify the prefix.

Runtime's Checks interface accepts `CheckRunWrite` and returns `CheckRun` or
`CheckRunPage`, with an Int64 total. Results returns `ArtifactSummary` values
inside `ArtifactPage`, without a public base URL. The GitHub adapter parses and
serializes their protocol fields and constructs download links. Runtime still
owns check validation, limits, ownership and secret redaction; Results owns
artifact authorization, filtering, pagination and capabilities.

The remote CLI uses `/-/api/v1`, mounted separately from browser cookie/login
middleware and Runner credentials. Identity owns scoped, expiring access tokens;
`web/views/account` owns their CSRF-protected creation/revocation pages. API
mutations reuse business services and repository locks. The API never implicitly
authorizes code execution when creating an MR with a collaboration write token.

The CLI and Native handlers use `moonhub_api/v1` for JSON write types,
allowed fields and protocol validation. Manual CI dispatch uses
`moonhub_shared_types/dispatch` to retain numeric input literals. The HTTP layer
bounds reads and maps errors. Business services own permissions, transactions
and version checks. The release text limit lives in the shared domain.
The compact run list reads only summary columns from `pipeline_run` and
shares the full response's identity and state conversion in `web/dto`.
The browser pipeline view shares `run_state` and `job_detail` with Native v1.
Job details carry shared environments directly. Native v1, MCP and the browser
consume the coordinator’s v1 `LogPage` directly. The view adds timing, queue and deployment
presentation data and enforces session access for its `/live` routes.

`web/mcp` is an outer adapter mounted at `/-/mcp`, independently of browser
middleware. It obtains database, repository root, Runtime coordinator and origin
policy through `ctx.require`. Both adapters validate their own inputs and decode
`api/v1` requests. They pass typed actions to `web/commands`, which prepares
Markdown, acquires repository locks and revalidates credentials. Inline comments
prepare the diff before locking and validate the prepared anchor under the lock.
GitOps validates structured selections for HTML forms and both API adapters.
The repository package returns the public repository response directly. Account SSH key tools reuse the SSH service used by REST.
JSON DTO mapping lives in `web/dto`; business packages do not import MCP. The
composition boundary reads `MOONHUB_MCP_ALLOWED_ORIGINS`. No Runner credentials
are converted into MCP credentials. See [MCP](mcp.md).

Release lifecycle and byte storage belong to `releases` and `storage`; Pipeline grants only live repository-scoped job API capabilities. The Web adapter composes these services without business packages importing one another. `web/views/releases` owns browser pages and downloads; `web/api/native` and `web/api/github` own the native v1 and bounded gh-compatible v3 adapters. See the [route inventory and namespace policy](api.md). See [releases](releases.md).

For authorized stable publications, `releases` writes the trigger to the same
durable ref-event queue as pushes, in the release publication transaction.
Pipeline consumes the captured tag and SHA under the repository lock and
deduplicates run snapshots by event and workflow path. Neither package imports
the other.

## Database access

The database root owns connections, schema and driver adaptation.
Its query packages own parameter binding and row decoding. A query belongs to
the domain whose operation it implements, including the joins needed to answer
it in one round trip. Webhooks, for example, joins team membership and repository
state when checking a lease before delivery. Repository owns audit inserts.
A service passes its transaction to both operations when saving a hook.

Services choose read snapshots, lock ordering, transaction scope, permissions
and state transitions. A query accepts the existing handle and never obtains
another connection. Keep bulk reads, pagination, advisory locks, conditional
writes and atomic claims intact. Query packages may use shared models and pure
decoders. They cannot import services, sibling query packages or Web code.

The database root owns the PostgreSQL pool and exposes opaque Database,
DbTransaction and DbReadSnapshot handles. Domain query packages and
database/test_support can import the PostgreSQL client for Row, FromSql
and ToSql. Convert typed identifiers to Int64 when binding parameters and
validate them with their constructors when decoding rows. Keep SQL and
driver types inside the database boundary. The package check covers native
and JS dependencies, including test imports.

Return an optional model for a missing row, a Boolean for existence, or a
domain-specific enum when callers need to distinguish outcomes. For example,
the artifact query distinguishes an invalid capability from a scope mismatch
in one join. Services map those outcomes to application errors. Query packages
handle storage integrity and decoding failures. They can report malformed
stored permissions to the caller so token management can show a warning while
authentication rejects the credential. The package check uses Moon IDE to
reject references to AppError constructors in production query code.

The package check resolves driver methods with Moon IDE, including references in
test blocks and shared fixtures. Direct calls belong in database packages and
the database root's whitebox tests for the driver, constraints and initialization.
Business and Web tests use domain-specific functions in `@db_test`. These own
SQL, binding, decoding, schema setup and simulated driver errors. They accept
the existing handle and return scalar values, models or test structs. Tests
retain assertions, transaction scope, locking and concurrent operations.
The fixture package imports no service, Web or other fixture package.

The driver methods remain public because
MoonBit query packages are separate compilation units. Generated interfaces
and the resolved import graph guard against leaking driver types to services.
The workflow package supplies pure workflow models and decoders to Runtime and
OIDC. Runtime owns the live attempt join used by source and artifact access.
