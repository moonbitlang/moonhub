# GitHub CI

GitHub (`moonbitlang/moonhub`) hosts development, Issues, PRs and CI.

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
The focused PostgreSQL job runs initialization, authentication and concurrency
regressions on PostgreSQL 18. Ordinary MoonBit fixtures clone a job-local
database initialized once by the first fixture. Schema tests initialize
empty databases. External PostgreSQL configurations and JavaScript fixtures
use separate schemas. See the [write lock audit](postgres-write-locks.md).

Development Linux targets 25 minutes with its existing 60-minute job timeout.
The disposable Linux, PostgreSQL 18 and release self-check clusters enable
`pg_stat_statements` and sample lock waiters once per second. Job summaries
show aggregate calls excluding utility statements, advisory lock queries, sampled
waits and template timing. Advisory lock queries count shared and exclusive
requests, including unsuccessful try-lock calls. Check the eviction count before
interpreting totals.
The full suite records transfer timings and counters for the 65 MiB archive and
256-block upload. Archive checks include two setup reads. Upload counts include
the block-list commit and lock query counts include heartbeat renewals. Raw SQL,
parameters and credentials stay out of the report.

Development CI starts with `Detect changed areas`. Linux, PostgreSQL, frontend
and Windows CLI jobs run when their source areas changed. A rename counts as
both a deletion and an addition, so a move selects jobs for both paths.
The detector reads `moonhub/moon.mod` and `moonhub/cli/version.mbt` directly
from the commit under test. A missing file, version mismatch or extra generated
file content fails `Development required`. To regenerate the file from the
repository root, run the same generator as the CLI build and commit both files.

```sh
moonx moonbit-community/gen_version@0.0.3 -i moonhub/moon.mod -o moonhub/cli/version.mbt
```

A version-only `moon.mod` bump, including the matching generated CLI version,
selects the Mooncakes package job for publishable modules. Changes to the
publishable modules, skill or packaging tooling also select that job. It uses
the latest immutable release as the version baseline, so it checks versions
already staged on `development` as well as bumps in the PR.
Dependency changes in `moon.mod` run every affected job. The frontend asset
build remains in Linux CI because Web route tests consume the generated assets.
TypeScript and browser checks run in the frontend job, so JavaScript-only changes do
not start the full Linux job.

The `Development Windows CLI` job runs on Windows Server 2025 for CLI or
shared CLI module changes, dependency and workspace changes, the compiler
pin, relevant workflows and test scripts. `Development required` checks
that selected jobs succeed and unselected jobs are skipped.
Both this job and the release `Windows runner` job use
`scripts/test-windows-cli.ps1` to install and verify the production MoonBit
pin, resolve dependencies, build the native and Wasm clients and run their
unit tests. Both modes of `scripts/cli-wasm-smoke.cjs` use a loopback API
and temporary files to exercise Windows ACL inheritance, credential paths,
UTF-8 inputs, file uploads and Git discovery. The CI script
uses PowerShell for setup. The CLI itself requires no PowerShell runtime.

## Full release CI

`Release` calls `.github/workflows/ci.yml` using the SHA captured by the
manual dispatch on `development`. The seven parallel checks share a GitHub
Actions fail-fast matrix. A failed check cancels queued and running siblings.
The optional Windows artifact verification starts after the matrix succeeds.

`Self-check` selects Node 24, installs the exact MoonBit pin and runs
`node scripts/self-check.cjs`. The script runs the checks, native tests and build
with `--strip`, followed by storage, Docker and runner lifecycle integration
tests. `Docker SSH` builds the Linux AMD64 Web/SSH image from the candidate's
Git archive with the same Bake recipe as production and tests HTTP and Git SSH.
It also builds the native Linux VM bundle and exercises workflow containers,
services and Docker actions on the Ubuntu guest. The release archive includes
Web/SSH and controller images. Linux and Windows VM bundles are published as
separate artifacts when the corresponding AMI rollout is selected.
The tested archive goes to the approved publishing job after `CI required`
passes. See [CI image batches](../deploy/github-cd.md#ci-image-batches).

`Windows runner` builds the Windows VM worker and bundle on Server 2025. It
verifies native shells, Actions, process cleanup and the VM job account, then
checks the pinned MoonBit toolchain with a restricted `PATH`. A Windows AMI
update also requires the checksum-verified Server 2025 bundle.
See [Windows runner setup](standalone-runner.md#windows-x64-workers) and the
[Windows build environment](windows-build-environment.md).

`macOS runner` builds an ARM64 guest bundle on macOS and tests the native
runtime and prepared-slot lifecycle. Full VM acceptance runs separately on a
dedicated Apple Silicon host; hosted CI cannot substitute for VM isolation tests.

The matrix also runs these checks on separate runners:

- `Playwright` runs TypeScript (`npm run check --prefix js`)
  and Playwright in the same Ubuntu 24.04 job. The browser job installs and
  verifies the production MoonBit pin, resolves dependencies, builds browser
  assets, checks TypeScript against the generated MoonBit client declarations,
  and builds the native fixture server. The matching locked Playwright version's
  official Noble image supplies Chromium and system libraries; the host runs
  the fixture while the container runs all tests in `js/tests`. This avoids the
  hosted image's unavailable APT mirror. Failed runs upload the HTML report, traces and
  test results for seven days.
- `Build and deployment regressions` in `ci.yml` runs the build/deployment
  script regressions (`apt-config`, `base-image`, `deploy-script`, `github-deploy`,
  `linux-ci-smoke-test`, `moonbit-install`, `production-deploy`, and `runner-release-test`).
  The same job runs the Python identity
  transfer test, including its Node interoperability checks. These use disposable
  local fixtures and do not deploy to production.

The release matrix and the development frontend workflow both call the same
`.github/actions/frontend-checks` action. The development workflow selects the
repository navigation tests and the release matrix runs the full browser suite.

## Release from development

`Development required` protects changes to `development`. For production releases,
`CI required` aggregates the release checks and the Mooncakes module and skill
checks before the `production` environment requests approval. It also requires
the Windows runner bundle when the release updates runners. The same
workflow then publishes the tested images, deploys and verifies the SHA,
publishes to Mooncakes, and publishes a GitHub Release for that commit. See the
[CLI release, approval and retry commands](../deploy/github-cd.md#publish-from-the-cli).
If AMI cold testing or Mooncakes publication fails after production health
verification, the next application release
may resume the existing untagged draft when its failed run is complete, its
candidate is an ancestor of the new candidate, and the failed attempt reached
the corresponding publication step. The workflow retargets the draft after
production approval and verification of the new deployment.

The `Mooncakes version` job compares the nine publishable module manifests and
`skills/moonhub.version` with the last successful release. Changed module versions must
increase SemVer precedence over the baseline and registry history, including
yanked versions. An existing version from a partial attempt is accepted after
verifying its packaged contents. Skill publication also verifies the existing
registry contents on retry. Modules publish in dependency order before the skill.
Both Development and Release CI extract the pending Mooncakes ZIPs and run
the pinned compiler outside the source workspace. The check resolves unchanged
dependencies through Mooncakes and makes each successfully checked pending ZIP
available to subsequent modules in a temporary local index and cache. The
production job repeats the package validation through `moon publish`.

## Repository settings

Use GitHub for both fetch and push. Keep the outbound mirror and automatic
push CI disabled for `compiler/moonhub`. Keep the production read-only key
separate and preserve other repositories’ CI settings. See
[deployment access](../deploy/github-cd.md#repository-access).

## Verification

Run `actionlint .github/workflows/*.yml`, then the
repository's per-module `moon check --deny-warn`, `moon fmt`, and per-module
`moon info` sequence. Native development builds and tests use the module test
selector described in the root README. `--strip` remains an optional local
speed setting with the pinned compiler.
`node --test scripts/github-ci-test.cjs` executes the aggregate shell gate for
all 32 combinations of matrix result, Windows bundle result and rollout flag.
It also checks matrix coverage, the production approval boundary, exact-SHA
publication and retry, version verification and concurrency configuration. The existing self-check and deploy
regressions remain applicable. These local checks do not replace real GitHub
Actions, branch-protection or production acceptance evidence.

For the job dependency and reusable-workflow semantics, see
[GitHub workflow syntax](https://docs.github.com/en/actions/reference/workflows-and-actions/workflow-syntax)
and [reusing workflow configurations](https://docs.github.com/en/actions/reference/workflows-and-actions/reusing-workflow-configurations).

The Development required gate includes the structured-diff and Files changed
workspace Playwright suites (including the 3,000-file fixture), and native
schema, Viewed, Git index and pure diff regressions. The diff worker is built
before the native suites that exercise its protocol and context capabilities.

The Linux PR job builds the native Linux VM bundle and tests workflow container
execution in the guest. Release CI runs the Windows native runner matrix and
macOS runner checks. These jobs use disposable test fixtures.
