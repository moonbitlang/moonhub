# Releases and published assets

Releases are repository versions with an immutable commit identity, notes and
independent downloadable assets. They do not expire with a CI run. Pipeline
artifacts remain temporary build handoffs; publishing uploads their extracted
files into the release service rather than retaining an expiring artifact ID.

## Lifecycle and authorization

Repository writers create drafts. Readers see published versions; only writers
see drafts. Draft asset names are unique: `gh release upload --clobber` removes
the old draft asset and uploads a new immutable generation. A failed replacement
leaves the draft incomplete and can be retried. Uploads stream in 8 MiB chunks,
verify complete SHA-256 and size, and allow at most 2 GiB per asset, 100 live
assets per release and two concurrent transfers per Web process. Empty assets
are rejected. Uploads have a ten-minute deadline; each download read/write and
transfer admission has a thirty-second deadline.

Publishing verifies that no pending or old-target assets remain, creates or
checks the Git tag at the exact saved commit, and exposes the release in a
single database update. The repository write lock serializes publication and
target changes. An interrupted publication can be retried against the same tag
and commit. Private refs retain draft commit objects. Published release metadata,
assets and tags cannot be edited or deleted through these APIs or managed Git
pushes. `make_latest: "true"` can select an existing stable version, including an
older release for rollback; prereleases cannot become latest. An external app's
latest-version manifest is a separate publication action.

Downloads always pass through MoonHub authorization and are rechecked before
headers and between chunks. Public published assets can be downloaded without
login. Private repositories and drafts require their corresponding access.
No S3 credential or object URL is exposed to a runner or browser.

## Storage, recovery and deletion

The existing `MOONHUB_STORAGE_CONFIG` optionally accepts `releases`, selecting a
named backend independently of artifacts/caches. Omit it to use the configured
artifact backend. With no storage config, release bytes live under
`ROOT/.release-assets`, separate from the legacy CI artifact directory. Each
asset uses a `release_` namespace (excluded from legacy CI orphan scanning) and saves the complete fs/S3 destination so changing defaults preserves old
reads, downloads and cleanup.

Every upload starts with a durable pending namespace reservation. Cancellation
or failure retains a tombstone, and pending uploads expire after twenty minutes.
Successful finalization records individual staging-part deletion intents in the
same transaction; only the canonical archive remains after cleanup. Asset/draft
or repository cascades create namespace cleanup intents that survive metadata
removal and wait ten minutes before deletion. The cleanup worker removes objects
and unfinished multipart uploads and retries failed destinations after one minute.
It does not apply a time-based expiry to published assets.

Rollback requires a PostgreSQL backup consistent with the default fs volume.
S3 objects require an independent recovery policy coordinated with database
backup retention.

## Canonical origin and proxy

Set `MOONHUB_RELEASE_ORIGIN=https://moonhub.example` before using the JSON release
API. Responses construct upload/download URLs from this configured HTTPS origin,
never an untrusted Host header. The Compose Web environment and recovery settings
preserve it. Browser pages work without this API setting. Anonymous downloads
still enforce repository visibility.

An operator-managed proxy must allow large uploads only on the authenticated
release asset route, with request buffering disabled. For example:

```nginx
location ~ ^/api/v3/repos/[^/]+/[^/]+/releases/[0-9]+/assets$ {
    client_max_body_size 2g;
    proxy_request_buffering off;
    proxy_read_timeout 600s;
    proxy_send_timeout 600s;
    proxy_pass http://127.0.0.1:8080;
}
```

Preserve the existing TLS/proxy headers and application limits. Apply the same
bounded rule to `/-/api/v1/repos/.../releases/ID/assets` if clients use that native
API prefix. For [blue-green Web upgrades](../deploy/production.md#blue-green-web-upgrades),
point both upload locations at the managed upstream and add its probe header as
shown in the [Nginx configuration example](../deploy/nginx-web-location.conf.example).

## APIs and CLI

Use `moonhub release create`, `moonhub release upload` and
`moonhub release publish` with an account token. See
[Publish a release](cli.md#publish-a-release) for the draft workflow.

The GitHub-compatible release REST subset is available under `/api/v3`:

- `GET/POST /repos/OWNER/REPO/releases`
- `GET /repos/OWNER/REPO/releases/latest` and `/releases/tags/TAG`
- `GET/PATCH/DELETE /repos/OWNER/REPO/releases/ID` (DELETE is draft-only)
- `POST /repos/OWNER/REPO/releases/ID/assets?name=FILE&label=LABEL`
- `GET/DELETE /repos/OWNER/REPO/releases/assets/ASSET_ID`
- `GET /repos/OWNER/REPO/release-assets/ASSET_ID/download`

JSON metadata includes numeric IDs, `upload_url`, `browser_download_url`, sizes
and server-computed `sha256:` digests. The `browser_download_url` points to
`/OWNER/REPO/releases/assets/ASSET_ID/download` on the public origin. Private
assets require an authorized browser session at that URL. For API downloads,
send `Accept: application/octet-stream` to the asset's `url` with API credentials.
The limited `/api/graphql` `RepositoryReleaseByTag` lookup serves gh's draft
resolution; this is not a general GraphQL endpoint. Unsupported fields/operations
fail explicitly. Existing user tokens require `read` or `write` respectively.

Configure a normal gh host login for a person; never pass a token in argv. Inside
jobs MoonHub installs a private host-specific gh profile for each invocation and
sets `GH_HOST`, so unchanged `gh release`/`gh api` commands use the MoonHub host.
Tested commands include create draft, upload/clobber, download, edit/publish,
latest and paginated list. A real gh integration test runs over an isolated Unix
socket without contacting GitHub, changing system certificate trust or publishing
outside its temporary repository.

Native CLI operations use separate `/-/api/v1` release adapters with `tag`,
`target`, `title`, string IDs/sizes and POST publication. They require native
account credentials. See the [API reference](api.md).

## Job permissions

`permissions.contents` supports `none`, `read` and `write`; `permissions.actions`
supports `none` and `read`. An explicit permission map resets unspecified rights.
`github.token` receives an opaque job credential
only when API permissions are declared. It is repository-bound, tied to the live
attempt/execution, masked in logs and invalid after cancellation, lease expiry,
completion or permission revocation. Write APIs additionally reject MR runs and
untrusted trigger contexts. These grants cannot authenticate to collaboration,
user account, runner or other repositories' APIs.

The gh profile contains only this host's token and is removed after pre/main/post
or script invocation. When `GH_TOKEN: ${{ github.token }}` is explicitly supplied,
the runtime uses the host-specific profile instead of exporting a credential that
gh might send to a different enterprise host. Explicit external-service secrets
remain distinct and do not become MoonHub job credentials.

## Release-triggered workflows

MoonHub supports `released` and `published` activity types. The bare `release`
trigger defaults to stable-only `released`. Use `published` for both stable and
prerelease publications, or combine the types. Use it
alongside `workflow_dispatch` to retain the manual entry:

```yaml
on:
  release:
    types: [released]
  workflow_dispatch:
```

Only the first qualifying publication starts a release workflow. Draft saves,
publishing retries, and changing which Release is latest do not trigger it.
Pushing a Git tag can independently select a `push.tags` workflow; tags created
by release publication do not generate a second push workflow. The publisher must be a repository
owner or admin using a browser session or an execute-scoped user token.
Write-only tokens and job credentials can still publish when otherwise
authorized, but cannot start another workflow. The push-workflow setting is
independent of Release publication.

Workflows and checkout are pinned to the Release commit. That commit must be
on the history of the default branch at publication. If Git HEAD names no
existing branch, only `main` and then `master` are considered as fallbacks.
An off-branch Release can still be published, but its trigger is skipped and
shown under Actions > Trigger events. Repository Secrets remain scoped to that
captured default branch and the exact workflow path. The worker rechecks the
publisher's repository execution authority before creating the run.

Runs and reruns expose `github.event_name` as `release`, `github.ref` as
`refs/tags/<tag>`, and `github.event.action` as the selected `released` or
`published` activity. The event payload
includes `release.tag_name`, `release.target_commitish` (the pinned SHA),
`release.draft` and `release.prerelease` and is available through `GITHUB_EVENT_PATH`.
For shallow checkout, MoonHub advertises the captured tag as a lightweight tag
at the pinned commit.

## Schedules and run history

`on.schedule` supports five-field numeric cron expressions with ranges, lists
and steps. Entries may specify an IANA `timezone`; the default is UTC. Missing
clock minutes advance to the next valid minute; repeated minutes fire once at
their first occurrence. No cron aliases or named weekdays are accepted. Schedules are off by
default even when workflow source declares them. A repository manager enables
execution with an execute-scoped API token:

```text
POST /-/api/v1/repos/OWNER/REPO/schedules
Content-Type: application/json
{"enabled":true}
```

GET on that route returns the configuration and sanitized last error. The actor
who enables it must remain active and authorized. The worker scans current UTC
minutes on the default branch, takes immutable snapshots, and deduplicates each
workflow/minute through the repository lock and a unique database key. The worker
polls every 15 seconds and retries failed minutes within a five-minute window
that includes the current minute. After a restart, only recorded failures
can be retried from before startup. Minutes missed during downtime are skipped.
Each retry checks current permissions, repository identity, default branch and
workflow triggers. Only [unchanged schedule rules](pipelines.md) can run for
past minutes. Saving an enabled schedule again as the same manager preserves
pending retries and their errors. Changing managers starts a fresh scan and
clears pending retries. An exhausted error stays visible through idle scans until
a later due workflow succeeds or a manager saves the schedule settings.
Disabling schedules clears retries and stops future runs. Existing runs
require explicit cancellation.

`run-name` supports the bounded expression engine's github/inputs contexts and
captured repository `vars`, and is saved as a display title separate from the
workflow's stable name.
`GET /api/v3/repos/OWNER/REPO/actions/workflows/FILE/runs` exposes authorized
history, including `head_sha`, `head_branch`, `display_title`, status and
conclusion, and requires `actions: read` for job credentials.

Release support does not yet claim full openseek publication: platform tool
inventory, cold Windows preparation, Apple signing/notarization, external OSS/S3
release credentials and openseek's public API deployment must each be configured
and verified. The pinned application repository and original workflows remain
unchanged.

### Job PR metadata and named checks

`pull-requests: write` grants `PATCH /repos/OWNER/REPO/pulls/NUMBER` for `title`
and `body`. The existing PR editor and optimistic-version policy still applies;
this endpoint does not merge, retarget or close a PR. `checks: write` grants
`POST /repos/OWNER/REPO/check-runs` and `PATCH /repos/OWNER/REPO/check-runs/ID`.
Explicit job permissions replace inherited
permissions; reusable callees can only reduce them. Neither scope grants contents
or Actions access.

Checks require `name` and the job's exact `head_sha`. The server binds repository,
run, worker attempt and writer identity. Updates cannot change identity or rename
a check, and another job or rerun cannot update it. Supported statuses are
`queued`, `in_progress`, and `completed`; a conclusion completes the check.
Conclusions are `success`, `failure`, `neutral`, `cancelled`, `skipped`,
`timed_out`, and `action_required`. `output` supports required `title` and `summary`
and optional `text`; outputs use the same delivered-secret masking as logs.
A job can publish at most 100 checks; names/titles have 200-character limits,
and summary/text each allow 65,535 characters. Unsupported fields are rejected.

`GET /repos/OWNER/REPO/commits/SHA/check-runs` lists checks with pagination and
writer provenance for repository readers (a read PAT or a live checks-write job
token). Both existing REST mounts expose all routes. Tokens stop working on
completion, cancellation, lease expiry or access revocation. External App
credentials are outside this implementation. See the
[GitHub check-run contract](https://docs.github.com/en/rest/checks/runs) and
[MoonHub named merge requirements](merge-checks.md#named-results).

### Job package publishing (`packages: write`)

`packages: write` grants `POST /repos/OWNER/REPO/packages` (under `/api/v3` and
the compatibility mount) for trusted `push`, `workflow_dispatch`, `schedule`,
and `release` runs. Untrusted merge-request runs, read-only tokens, expired or
completed job credentials, and out-of-scope repository or package-owner scopes
are rejected. Each published package version is immutable, records server-computed
SHA-256 and byte size, and records publishing job provenance (`run_id`,
`run_number`, `job_key`, `attempt_id`, `commit_sha`). `GET /repos/OWNER/REPO/packages`
and `GET /repos/OWNER/REPO/packages/TYPE/NAME/versions/VERSION` expose published
versions to repository readers.
