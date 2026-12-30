# Web test scope and memory

## Choosing a fixture

Run commands from the workspace root. Build the browser assets as described
in [architecture.md](architecture.md) and point `MOONHUB_TEST_POSTGRES_CONFIG`
at a disposable PostgreSQL instance before running HTTP tests. Build the
server for receive hooks and the Diff Worker for structured diffs. Both
binaries are resolved under the normal workspace `_build` directory.

| Scenario | Test entry point |
| --- | --- |
| Routes, cookies, forms, CSRF | `@page_test.with_test_app(feature, (port, pool, sessions) => …)` |
| Read-only public repository catalog | `@browser_test.browser_app_module(index_module, repo_browser_module)` |
| Writes to commits, refs, Git config or repository files | `@repo_test.with_repository_test_app(module_, (port, pool, root, sessions) => …)` |
| API without a writable clone | `@web_testkit.with_server(protocol_module, …)` |
| Cross-feature or production routing | `web/*_wbtest.mbt` with `app_module` |

Each callback owns its database and listener. Access session cookies by
`sessions.alice`, `sessions.bob` or `sessions.admin`. The default root points
at the fixed repository fixtures. Treat it as read-only. A test that writes
non-Git data such as attachments can supply its own temporary directory.
The public browser catalog does not grant management rights.

The GitHub Actions server matrix selects every native target exactly once
across four shards. Keep the `web` package on a single shard to avoid linking
the full application more than once. The PostgreSQL backend script still
selects the native API files and the named write-token regression. S3
acceptance selects nine tests in `web/pipeline_api/artifact_api_wbtest.mbt`,
one in `web/browser_artifact_wbtest.mbt` and one in
`web/cross_artifact_wbtest.mbt`.

## Migration inventory

At `fe109e12` the 19 whitebox targets below imported `web/testkit`, which
imported both `web` and `web/views/repositories`. The new test graph check
follows the selected package's test edges and its dependencies' source
edges. It rejects paths back to `web` and paths between sibling views or
API adapters.

| Targets under `moonhub_server/web` | Before | After |
| --- | ---: | ---: |
| Integration tests in `web` | 18 | 74 |
| `views/auth`, `issues`, `account`, `namespaces` | 11, 5, 13, 17 | 11, 5, 11, 17 |
| `views/merge_requests`, `repositories`, `pipelines` | 26, 55, 32 | 22, 48, 29 |
| `views/settings`, `notifications`, `releases` | 13, 1, 1 | 8, 1, 1 |
| `api/native`, `api/github`, `mcp` | 47, 11, 41 | 40, 8, 37 |
| `git_http`, `pipeline_api` | 3, 32 | 1, 30 |
| `assets`, `context`, `ui` | 4, 17, 23 | 2, 14, 12 |

The other seven named tests in `api/common`, `dto` and `spa` stayed in
place. All 377 original names remain. Four fixture lifecycle tests and one
inbox test bring the total to 382. Calls to the cloning fixture fell from
173 to 112. The number of calls counts source locations, not executions.

Generate both file and name inventories from Git, then compare names
independently of file moves. A successful comparison prints no missing names.

```sh
inventory=$(mktemp -d)
for revision in fe109e12 HEAD; do
  git grep -h -E '^(async )?test "' "$revision" -- 'moonhub_server/web/*test.mbt' |
    cut -d '"' -f 2 | LC_ALL=C sort > "$inventory/$revision.names"
  git grep -n -E '^(async )?test "' "$revision" -- 'moonhub_server/web/*test.mbt' > "$inventory/$revision.files"
done
LC_ALL=C comm -23 "$inventory/fe109e12.names" "$inventory/HEAD.names"
```

## Reproducing a single-package measurement

On Linux, `scripts/guard-web-test.py` runs one command at low priority on
one CPU. It serializes local invocations, checks for 12 GiB available at
startup and samples process group RSS and available memory every 40 ms.
It stops at 3 GiB group RSS or 11 GiB available. Builds have a 120 second
budget and targeted Moon tests have 300 seconds. These are local guardrails.
CI uses the dependency graph and keeps its normal parallelism.

Use RC3 (`moonc v1.0.0-rc3+59b6157b9`), native debug with `--strip` and
a fresh target directory for each package. The guard reports peak sampled
RSS and wall time. Count `.core` inputs on the whitebox link command and
measure the whitebox executable in bytes. The following Bash example
leaves the normal workspace cache intact.

```bash
pkg=moonhub_server/web/views/auth
target=$(mktemp -d)
guard=(python3 scripts/guard-web-test.py)
args=(moon test "$pkg" --target native --strip --deny-warn --target-dir "$target")
"${guard[@]}" "${args[@]}" --build-only --dry-run > "$target/plan"
grep 'link-core.*whitebox' "$target/plan" | grep -o '\.core\b' | wc -l
"${guard[@]}" "${args[@]}" --build-only
find "$target" -name '*.whitebox_test.exe' -printf '%s %f\n'
"${guard[@]}" "${args[@]}" --filter 'HTTP login accepts*'
"${guard[@]}" "${args[@]}"
```

## Measurements and follow-up

The following single-package builds used fresh target directories with the
settings above. The Auth baseline was 2,596 MiB in the initial experiment,
with 240 whitebox link inputs in the original build plan.

| Package under `web` | Peak RSS (MiB) | Target (MiB) | .core inputs | Executable (bytes) | Seconds |
| --- | ---: | ---: | ---: | ---: | ---: |
| views/auth | 470.2 | 650 | 214 | 19,226,704 | 8.95 |
| views/issues | 530.5 | 750 | 214 | 20,747,968 | 9.15 |
| views/account | 455.1 | 850 | 218 | 18,665,208 | 9.02 |
| views/namespaces | 530.0 | 850 | 217 | 21,201,656 | 9.29 |
| context | 390.3 | — | 210 | 15,782,096 | 8.44 |
| ui | 230.7 | — | 186 | 3,919,064 | 5.82 |
| assets | 205.2 | — | 95 | 5,194,680 | 3.50 |

The combined `web` integration target had 247 inputs and a 139,106,504-byte
executable. With cached dependencies it peaked at 2,984.6 MiB in 27.80 s.
This leaves little headroom under the local guard. Keep single-feature
cases in their own packages and monitor the combined target as it grows.
A separate server build reached 3,079.3 MiB at the first sample above
the limit and was stopped. Leave full builds and integration runs to CI.

The context graph still pulls in Pipeline, OIDC, Results, release services,
repository access and Git diff types alongside session and form handling.
UI still includes Markdown rendering and domain-specific components.
The four page builds meet their budgets, so defer production package changes.
If further profiling points to these dependencies, measure moving optional
service keys out of the basic request context and isolating Markdown from
common UI components. Pure HTTP fixtures already work independently.
