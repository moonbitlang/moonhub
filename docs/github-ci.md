# GitHub CI and repository cutover

GitHub (`moonbitlang/moonhub`) owns development, Issues, PRs, merges and CI for
this repository. This migration does not remove MoonHub's pipeline, runner,
provider or ASG product features, change business APIs or database schema, or
move historical MoonHub MRs and Issues. The old full-source self-host acceptance
mode has been removed; product functionality uses its existing package tests
and dedicated acceptance scripts.

As of November 4, 2026, the source migration is in
[PR #1](https://github.com/moonbitlang/moonhub/pull/1). The old repository's mirror
and automatic push CI shutdown, plus mirror write-key revocation, are deferred
to the repository administrators for the subsequent cutover. Keep these items
pending until their live state is verified. Production acceptance follows the
protected merge.

## Development PRs

`development` is the default branch. PRs run `Development required` on GitHub-hosted
Ubuntu 24.04 with the production MoonBit pin from `deploy/base.Dockerfile`. It checks
MoonBit warnings, formatting, generated interfaces, package boundaries, the Wasm CLI,
browser asset compilation, TypeScript and CI scripts. Shared domain and protocol
tests run on native, Wasm, Wasm GC and JS. Changes to Shared `domain` and
`diff/protocol` also trigger frontend checks. The `Test full native Server suite`
step runs `node scripts/test-module.cjs moonhub_server` once after building browser
assets, the native executable and the diff worker. It selects every native Server
package, including repository, database, collaboration, Git, pipeline, REST and
Web route tests. `MOONHUB_RELEASE_GH=1` enables the real `gh` Release smoke.
The workflow regression checks the former individual selections against Moon's
native package graph. Shared file locking, runner platform and implicit checkout,
action dependencies and native CLI integration retain separate checks.
Playwright covers repository navigation. A new run for the same PR cancels its
earlier run.

Linux, frontend and deployment tests use disposable PostgreSQL 16 instances.
The focused PostgreSQL job runs migration, authentication and concurrency
regressions on PostgreSQL 18. Ordinary MoonBit fixtures clone a job-local
database initialized once by the first fixture. Migration tests initialize
empty databases. External PostgreSQL configurations and JavaScript fixtures
use separate schemas. See the [write lock audit](postgres-write-locks.md).

Development Linux targets 25 minutes with its existing 60-minute job timeout.
The disposable Linux, PostgreSQL 18 and release self-check clusters enable
`pg_stat_statements` and sample lock waiters once per second. Job summaries
show aggregate calls excluding utility statements, lock acquisitions, sampled
waits and template timing. Check the eviction count before interpreting totals.
The full suite records transfer timings and counters for the 65 MiB archive and
256-block upload. Archive checks include two setup reads. Upload counts include
the block-list commit and lock counts include heartbeat renewals. Raw SQL,
parameters and credentials stay out of the report.

Development CI starts with `Detect changed areas`. Linux, PostgreSQL, frontend and
managed-image jobs run only when their source areas changed. A `moon.mod` version-only
bump skips those expensive jobs while `Development required` still reports a required
check. Dependency changes in `moon.mod` run every affected job. The frontend asset
build remains in Linux CI because Web route tests consume the generated assets.
TypeScript and browser checks run in the frontend job, so JavaScript-only changes do
not start the full Linux job.

## Full release CI

`Release` calls `.github/workflows/ci.yml` using the SHA captured by the
manual dispatch on `development`.
`Self-check` selects Node 24, installs the exact MoonBit pin and runs
`node scripts/self-check.cjs`. The script runs the checks, native tests and build
with `--strip`, followed by storage, Docker and runner lifecycle integration
tests. `Docker SSH` builds the Linux AMD64 Web/SSH image from the candidate's
Git archive with the same Bake recipe as production and tests HTTP and Git SSH.
It also tests the Ubuntu runner environments, including job-local Docker.
Managed-image acceptance tests all three distributions on every release. When a
runner update is selected, the release archive includes the Web/SSH image, the
controller and the three tested runner images. Application-only releases archive
only Web/SSH and build the runner images for acceptance tests.
The tested archive goes to the approved publishing job after `CI required`
passes. See [CI image batches](../deploy/github-cd.md#ci-image-batches).

`Windows runner` uses a Server 2022 / Server 2025 matrix. Both instances build
the Windows worker and legacy task image and verify shells, Actions, process
cleanup and reusable container workers. Both matrix instances must pass the
single Windows result in the aggregate gate. A runner update also requires the
checksum-verified Server 2025 bundle for AMI builds. Application workflows such as
openseek TUI and Desktop run in their own MoonHub repository; the MoonHub
required checks do not fetch or execute openseek source or build its C++ task
environment. The generic build image and opt-in acceptance tools remain available
for dedicated Windows environment validation.
Before building an image, CI probes the pinned local Windows Docker API, starts
the installed Docker service if necessary and waits up to two minutes for API
readiness. Missing services, unsupported daemon platforms and readiness timeouts
fail the job; a Docker CLI on PATH alone does not establish readiness.
See [Windows runner setup](standalone-runner.md#windows-x64-workers) and the
[Windows build environment](windows-build-environment.md).

`macOS runner` builds an ARM64 guest bundle on macOS and tests the native
runtime and prepared-slot lifecycle. Full VM acceptance runs separately on a
dedicated Apple Silicon host; hosted CI cannot substitute for VM isolation tests.

The additional checks run alongside those four jobs, without waiting for
Self-check or sharing its build outputs:

- `.github/workflows/frontend-checks.yml` runs TypeScript (`npm run check --prefix js`)
  and Playwright in the same Ubuntu 24.04 job. The browser job installs and
  verifies the production MoonBit pin, resolves dependencies, builds browser
  assets, checks TypeScript against the generated MoonBit client declarations,
  and builds the native fixture server. The matching locked Playwright version's
  official Noble image supplies Chromium and system libraries; the host runs
  the fixture while the container runs all tests in `js/tests`. This avoids the
  hosted image's unavailable APT mirror. Failed runs upload the HTML report, traces and
  test results for seven days.
- `Build and deployment regressions` in `ci.yml` runs the eight build/deployment
  script regressions (`apt-config`, `base-image`, `deploy-script`, `github-deploy`,
  `moonbit-install`, `production-deploy`, `shared-build`, `shared-host`) and the
  pipeline Compose configuration smoke. The same job runs the Python identity
  transfer test, including its Node interoperability checks. These use disposable
  local fixtures and do not deploy to production.

The frontend workflow has only a `workflow_call` trigger, so it inherits the
caller's commit, PR cancellation and deployment gate without creating duplicate
push/PR runs. Browser tests and build/deployment regressions have independent
runners; the original Self-check still runs its existing checks in order.
Legacy standalone browser smoke scripts and the full Docker pipeline/recovery
end-to-end scripts remain opt-in; these jobs do not invoke them.

## Release from development

`Development required` protects changes to `development`. For production releases,
`CI required` aggregates the release checks and the Mooncakes module and skill
checks before the `production` environment requests approval. It also requires
the Windows runner bundle when the release updates runners. The same
workflow then publishes the tested images, deploys and verifies the SHA,
publishes to Mooncakes, and publishes a GitHub Release for that commit. See the
[CLI release, approval and retry commands](../deploy/github-cd.md#publish-from-the-cli).

The `Mooncakes version` job compares the nine publishable module manifests and
`skills/moonhub.version` with the last successful release, or the verified
production baseline on initial cutover. The root `moon.mod` is the fallback
when the baseline predates the CLI module split. Changed module versions must
increase SemVer precedence over the baseline and registry history, including
yanked versions. An existing version from a partial attempt is accepted after
verifying its packaged contents. Skill publication also verifies the existing
registry contents on retry. Modules publish in dependency order before the skill.

## Runtime cutover checklist

These are separate live operations. Source changes do not establish that any
checkbox below is complete. Keep evidence URLs and timestamps with the migration
PR. Do not disable other repositories' pipeline services.

1. Open the GitHub migration PR and obtain successful results for every job,
   including `Frontend checks`, `Build and deployment regressions` and
   `CI required`. Verify a PR update cancels an older running PR CI.
2. Using the existing MoonHub administrator session, disable only
   `compiler/moonhub`'s outbound mirror to GitHub. Wait for in-flight transfers;
   remove GitHub's `moonhub-outbound-mirror` write deploy key, after matching its
   public fingerprint. Preserve `/etc/moonhub/github_ed25519`'s separate read-only
   deploy key. Verify no new mirror delivery can write GitHub refs.
3. Disable **Run push workflows** for only that MoonHub repository. Bring any
   continuing MR work into GitHub PRs before closing the old MRs. Cancel its
   remaining queued/obsolete checks and wait for running tasks to end. Verify no
   new old-repository CI runs appear and another repository's CI still works.
   The MoonHub CLI must be authenticated before any CLI operations; an existing
   browser session does not authenticate it. Do not create broader credentials.
4. The original cutover configured GitHub `master` protection: require PRs with zero approvals, require
   the up-to-date `CI required` check from **GitHub Actions**, enforce for admins,
   and disallow force pushes and deletion. Choose the GitHub Actions app as the
   expected source of the check. Inspect existing repository and organization
   rules before adding a conflicting rule. Confirm direct pushes and bypasses
   are blocked.
5. The original cutover verified that the protected merge reached SSM for
   the checked SHA. The release procedure above now verifies that path on
   `production`. Production image builds occur on EC2.

For local clones, verify `git remote -v` and use GitHub for both fetch and push;
remove obsolete MoonHub push URLs. Existing feature branches can be reused.
Historical MRs and Issues remain available on MoonHub.

## Verification

Run `actionlint .github/workflows/*.yml`, then the
repository's per-module `moon check --deny-warn`, `moon fmt`, and per-module
`moon info` sequence. Native development builds and tests use the module test
selector described in the root README. `--strip` remains an optional local
speed setting with the pinned compiler.
`node --test scripts/github-ci-test.cjs` executes the aggregate shell gate for
all 4,096 combinations of success/failure/cancelled/skipped results, checks the release workflow and approval boundary, exact-SHA publication and
retry, version verification and concurrency configuration. The existing self-check and deploy
regressions remain applicable. These local checks do not replace real GitHub
Actions, branch-protection or production acceptance evidence.

For the job dependency and reusable-workflow semantics, see
[GitHub workflow syntax](https://docs.github.com/en/actions/reference/workflows-and-actions/workflow-syntax)
and [reusing workflow configurations](https://docs.github.com/en/actions/reference/workflows-and-actions/reusing-workflow-configurations).

The Windows job also installs a standalone PC provider as a real SYSTEM startup
task and verifies enrollment, task execution, cleanup and identity-preserving
reinstallation without AWS. Windows 11/Hyper-V policy and fail-closed readiness
are covered by deterministic tests; physical Windows 11 acceptance remains a
separate deployment check documented in `windows-runner.md`.

The Development required gate includes the structured-diff and Files changed
workspace Playwright suites (including the 3,000-file fixture), and native
migration, Viewed, Git index and pure diff regressions. The diff worker is built
before the native suites that exercise its protocol and context capabilities.

Managed DinD image changes also run `managed-dind-images.yml` on PRs. Its path
check covers Dockerfiles, deployment scripts, Runner/Provider/Pipeline sources,
standalone runner inputs and workflow configuration. The job succeeds without a
container build when none of those paths changed; otherwise it builds and runs
real Debian 12, Ubuntu 22.04 and Ubuntu 24.04 task acceptance, and its result gates
`Development required`. Deployment regressions run in the Linux PR job. Release
CI runs the same `scripts/managed-images-ci.sh` tool inside the existing Docker
SSH check, preserving all six aggregate checks and exact development SHA
verification. These tests never operate on production tasks or deploy a PR.
