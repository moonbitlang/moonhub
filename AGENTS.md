# Project Agents.md Guide

This is a [MoonBit](https://docs.moonbitlang.com) project.

You can browse and install extra skills here:
<https://github.com/moonbitlang/skills>

## Project Structure

- MoonBit packages are organized per directory; each directory contains a
  `moon.pkg` file listing its dependencies. Each package has its files and
  blackbox test files (ending in `_test.mbt`) and whitebox test files (ending in
  `_wbtest.mbt`).

- The root `moon.work` contains ten modules: `moonhub_server`, `moonhub`,
  `moonhub_shared_types`, `moonhub_domain`, `moonhub_api`, `moonhub_diff_protocol`, `moonhub_io`, `moonhub_runner`, `moonhub_runner_runtime`, and
  `moonhub_runner_protocol`. Each module has its own `moon.mod` manifest in
  its directory.

## Package Boundaries

- See `docs/architecture.md` for module responsibilities and dependency
  direction. The CLI is independent of the server and shares domain types
  through `moonhub_domain` and `moonhub_shared_types`. The server consumes the runner protocol, runtime,
  and provider modules.
- Business packages must not import Web packages or Moonback, including in tests.
- Group Web features under `web/views/<feature>`. Each package owns its routes,
  rendering and HTTP tests; related list/detail/edit pages belong together.
  Page packages must not import sibling page packages. Put shared presentation
  in `web/ui` and request/session helpers in `web/context`.
- Web feature modules obtain app-scoped dependencies with `ctx.require` during
  initialization. Register dependencies in `web/dependencies.mbt`; keep custom
  bootstrap configuration reads at the application boundary.
- Import `database/test_support` as `@db_test`, `test_support` and `web/testkit`
  only in tests. The latter two fixture packages can reuse `@db_test`, and
  the Web testkit can also reuse `test_support`.
- Run `node scripts/check-package-boundaries.cjs` after changing package imports.

## Coding convention

- MoonBit code is organized in block style, each block is separated by `///|`,
  the order of each block is irrelevant. In some refactorings, you can process
  block by block independently.

- Do not add thin helpers that do not change behavior. A helper must reduce
  meaningful duplication, isolate a likely point of change, or encode a clear
  policy. Otherwise, call the underlying API directly.

- Try to keep deprecated blocks in file called `deprecated.mbt` in each
  directory.

## Tooling

- `moon fmt` is used to format your code properly.

- `moon ide` provides project navigation helpers like `peek-def`, `outline`, and
  `find-references`. See $moonbit-agent-guide for details.

- `moon info` is used to update the generated interface of the package, each
  package has a generated interface file `.mbti`, it is a brief formal
  description of the package. If nothing in `.mbti` changes, this means your
  change does not bring the visible changes to the external package users, it is
  typically a safe refactoring.

- Use `moonc v1.0.0-rc3+59b6157b9` as pinned in `deploy/base.Dockerfile`.

- `--strip` is optional for native development builds and tests. It keeps the
  normal debug build's `-O0` while omitting source-level debugger information.
  See README.md for a cold build time and peak-memory comparison.

- Run a module's complete native test suite with
  `node scripts/test-module.cjs <module>`. The script selects native packages
  from Moon's resolved graph, and Moon uses the CPU capacity available to the
  test process. Use `node scripts/test-module.cjs <module> --update` when
  snapshot outputs need to change.

- Keep the CPU-contention regression in `moonhub_server/gitops` genuinely
  CPU-bound. It verifies that the event loop and unrelated Git work continue
  while a child process consumes CPU, then verifies timeout and cancellation
  reap it. Synchronize through a fresh PID file for each child, and never use
  a stale PID or a fixed short sleep as a startup signal. When contention makes
  unrelated short-deadline tests flaky, improve those tests' synchronization
  or budget. Do not restore global `-j 1`. Check whether Moon supports a local
  package-level concurrency option before changing runner-wide parallelism.

- Preserve existing workspace build artifacts when benchmarking compiler
  options. Use separate new `--target-dir` directories for comparable builds.

- For complete workspace-member test runs, use `scripts/test-module.cjs`.
  It resolves the module graph and selects all native packages, excluding
  packages that declare JS-only support. Package-prefix selectors end in `/`
  when they should include descendant packages. Keep module checks, Wasm CLI
  package tests and package-boundary checks in the self-check sequence.

- When moving a module directory, update runtime-relative paths used by the
  executable and deployment image as well as source paths in scripts and docs.
  The S3 bridge default follows the server source path and its container copy
  path must match. Refresh the renderer and deployment path tests with these
  moves.

- Mooncakes version checks and production publishing cover `moonhub`,
  `moonhub_shared_types`, `moonhub_domain`, `moonhub_api`, `moonhub_diff_protocol`, `moonhub_io`, `moonhub_runner_protocol`, `moonhub_runner_runtime` and
  `moonhub_runner`. Publish in dependency order, starting with shared types, domain, API, diff protocol and IO,
  then runner protocol, runner runtime, runner/provider and CLI. Server is a
  workspace module and is not published.

- Prefer `assert_eq` or `assert_true(pattern is Pattern(...))` for results that
  are stable or very unlikely to change. For snapshot tests that record
  structured debugging output, derive `Debug` and use `debug_inspect`, rather
  than deriving `Show` for debugging. For solid, well-defined results (e.g.
  scientific computations), prefer assertion tests. You can use
  `moon coverage analyze > uncovered.log` to see which parts of your code are
  not covered by tests.

## Before Committing

Before every commit, run these commands in this exact order across workspace
modules (derived from `scripts/workspace-modules.cjs`), stopping on the first
failure:

```sh
for module in $(node -p "require('./scripts/workspace-modules.cjs').directories.join(' ')"); do
  moon -C "$module" check --deny-warn
done
moon fmt
for module in $(node -p "require('./scripts/workspace-modules.cjs').directories.join(' ')"); do
  moon -C "$module" info
done
```

Review formatting and generated `.mbti` changes. Stage only the intended changes,
then rerun the sequence if the staged content changed. Do not commit with
warnings, skip failed checks, or automatically stage unrelated changes.

Enable the tracked pre-commit hook in each clone with
`git config --local core.hooksPath .githooks`. The hook requires tracked changes
and MoonBit inputs to be staged, runs the sequence above, and rejects unstaged
formatting/interface changes. It never stages files or stashes work. See
`.githooks/README.md` for the hook's scope and verification command.

## GitHub Collaboration

This repository uses GitHub (`moonbitlang/moonhub`) for code, Issues, PRs,
merges and CI. Use GitHub tools or `gh` for this repository's collaboration.
MoonHub's product CLI and APIs remain supported; see `docs/cli.md` when testing
or operating those features. Do not route this repository's development back
through the old MoonHub mirror or MR checks.

For MoonHub product operations, check `moonhub auth status --json` first and
reuse existing credentials or a supplied token file. Never print tokens, put
them directly in arguments, commit credential files, or broaden credentials to
bypass an authentication failure. HTTPS is required outside trusted local tests.
Creating a PR does not itself authorize approval, merge or production deployment.

Use a `codex/` branch, reusing a suitable active branch when available. For new
work, fetch GitHub `development` and preserve existing uncommitted work:

```sh
git fetch --no-tags origin development
git switch -c codex/<short-topic> FETCH_HEAD
```

The development remote is `git@github.com:moonbitlang/moonhub.git` (HTTPS is also
supported). Verify fetch and push URLs before pushing; remove obsolete MoonHub
push URLs from local clones. Do not use a remote with multiple push destinations.

Build browser assets before Web tests, run the checks above, relevant tests with
`--strip`, and the package-boundary check when imports change. Review and
stage only intended changes. Write PR descriptions to a UTF-8 temporary file and
use `gh pr create --base development --body-file /absolute/path/to/description.md`.
Verify the created PR and report its URL. Attach the PR to the chat when a
pull-request artifact tool is available.

GitHub `development` is the default branch and requires an up-to-date PR and
`Development required` from GitHub Actions. It enforces linear history and
forbids force pushes, deletion and administrator bypass. See `docs/github-ci.md`
for CI coverage.

## Continuous Deployment

Use `gh workflow run release.yml --ref development` after the release cutover.
The workflow pins the dispatch SHA, runs full release CI and waits for a
human reviewer in the `production` environment. After approval it publishes
the tested images, deploys and verifies the same SHA, publishes the Mooncakes
modules and skill, then publishes a GitHub Release. See `deploy/github-cd.md`
for CLI approval, initial setup, validation and retry commands.

When changing release orchestration, inventory the existing gates, artifacts,
side effects, verification and recovery. Preserve full release CI, ECR image
publication, OIDC/SSM deployment, locks, task draining, backups, revision and
health checks, and both Mooncakes module and skill publication. Exercise retry
behavior after a partial deployment or publication.
The old repository's outbound write mirror and automatic push CI must be disabled
as recorded in the cutover checklist; keep other repositories' CI and the
production read-only deploy key intact.

## Database access

- Put single-function SQL in a local `let` at the start of the function and
  shared SQL in a package-level `let`. Place `// language = SQL` immediately
  above each indented multiline literal.
- Put production SQL, binding and decoding in `moonhub_server/database/<domain>`.
  Accept the caller's client, transaction or read snapshot. Return domain models,
  never rows, parameters, SQL strings or generic query callbacks.
- Keep authorization, validation and transaction scope in services. Pass the
  same transaction to every participating domain. See docs/architecture.md.
- Run `node scripts/check-package-boundaries.cjs` after changing database access.
  The check covers tests and fixture packages as well as production code.
- Put test SQL, parameter binding, decoding and simulated database errors in
  `moonhub_server/database/test_support`. Group helpers by domain and reuse the
  caller's client, transaction or snapshot. Return typed results. Keep assertions
  and concurrency in the tests. Only database root whitebox tests may exercise
  driver calls directly. Do not import the PostgreSQL driver in business or Web tests.
