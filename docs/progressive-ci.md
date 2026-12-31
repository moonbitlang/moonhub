# Progressive CI & Controlled CI Auto-Fix (RFC 0001)

MoonHub supports tiered **Progressive CI** (`L1 Fast` / `L2 Risk-Routed & Merge Queue` / `L3 Slow`) using existing workflow triggers (`pull_request`, `merge_group`, `schedule`), branch protection, Merge Queue, and structured run reports (`GET /-/api/v1/repos/:owner/:repo/runs/:number/reports`, `moonhub ci reports`, and MCP `moonhub_get_run_reports`).

## Tier Architecture

| Tier | Trigger | Scope | Target Latency |
| --- | --- | --- | --- |
| **L1 · Fast** | Every `pull_request` push | Docs-only allowlist skip confirmation or affected-package `moon check --deny-warn`, `moon fmt --check`, interface checks, and fast unit tests | `< 1 min` |
| **L2 · Risk-Routed / Merge Queue** | High-risk path changes (`db/`, `.github/`, `scripts/`, auth/protocol) on PR, or every `merge_group` candidate | Full test suite + integration tests on exact merge candidate (`only_passing=true`) | `5–10 min` |
| **L3 · Slow** | `schedule` (nightly / pre-release) | Cross-platform matrix, browser/render suites, soak & stress tests | Periodic |

## Required `gate.yml` Pattern

Configure branch protection with a single required workflow (`.github/workflows/gate.yml`) covering both `pull_request` and `merge_group`, and enable Merge Queue with `only_passing: true`:

```yaml
name: Progressive Gate
on:
  pull_request:
    branches: [main]
  merge_group:
    types: [checks_requested]
    branches: [main]

jobs:
  classify:
    runs-on: [self-hosted, linux]
    outputs:
      tier: ${{ steps.route.outputs.tier }}
      packages: ${{ steps.route.outputs.packages }}
    steps:
      - uses: actions/checkout@v4
        with:
          fetch-depth: 0
      - id: route
        run: |
          if [ "${{ github.event_name }}" = "merge_group" ]; then
            BASE="${{ github.event.merge_group.base_sha }}"
            HEAD="${{ github.event.merge_group.head_sha }}"
          else
            BASE="${{ github.event.pull_request.base.sha }}"
            HEAD="${{ github.sha }}"
          fi
          PLAN=$(node scripts/progressive-ci-classify.cjs \
            --event "${{ github.event_name }}" \
            --base-sha "$BASE" \
            --head-sha "$HEAD")
          echo "$PLAN" >> "$GITHUB_STEP_SUMMARY"
          echo "tier=$(echo "$PLAN" | node -e 'console.log(JSON.parse(require("fs").readFileSync(0,"utf8")).tier)')" >> "$GITHUB_OUTPUT"
          echo "packages=$(echo "$PLAN" | node -e 'console.log(JSON.parse(require("fs").readFileSync(0,"utf8")).affectedPackages.join(","))')" >> "$GITHUB_OUTPUT"

  verify:
    needs: classify
    runs-on: [self-hosted, linux]
    steps:
      - uses: actions/checkout@v4
      - name: Docs-only fast confirmation
        if: needs.classify.outputs.tier == 'L1_DOCS_ONLY'
        run: echo "Docs-only change verified; heavy build skipped on PR."
      - name: L1 fast affected checks
        if: needs.classify.outputs.tier == 'L1_AFFECTED'
        run: moon check --deny-warn && moon test --strip
      - name: L2 full verification
        if: needs.classify.outputs.tier == 'L2_FULL'
        run: moon check --deny-warn && moon test --strip && npm test
```

### Fail-Closed Invariants

1. **Always execute the gate workflow**: even when a PR only changes docs, `gate.yml` still runs and records why heavy jobs were skipped. Never rely solely on `paths-ignore` for required checks.
2. **Fail closed on uncertainty**: if `git diff` fails, paths are unclassified, or classifier rules are invalid, `scripts/progressive-ci-classify.cjs` unconditionally returns `L2_FULL`.
3. **Never skip `merge_group`**: `merge_group` candidates always classify as `L2_FULL` so two PRs that pass independently but fail together cannot advance the protected branch.
4. **Trust boundary**: load classifier scripts and rules from a maintainer-reviewed trusted version; changes under `.github/` or `scripts/` automatically route to `L2_FULL`.

## Structured CI Diagnostics for Humans and Agents

Instead of scraping raw CI logs, use the structured annotations persisted from `run_reports` (including MoonBit compiler error codes and `moon test` failures):

- **Native API**: `GET /-/api/v1/repos/:owner/:repo/runs/:number/reports` (optional `?attempt=<id>`) and `GET /-/api/v1/repos/:owner/:repo/mrs/:number/checks` (includes `annotations` when present).
- **CLI**: `moonhub ci reports <number> [--attempt ID] [--json]`.
- **MCP**: `moonhub_get_run_reports` and `moonhub_get_merge_request_checks`.

## Controlled Auto-Fix Worker (`scripts/autofix-worker/worker.cjs`)

The standalone Auto-Fix worker prototype consumes structured `annotations` and enforces strict RFC 0001 safety boundaries:

- **Mechanical allowlist only**: MoonBit compiler errors (`[0001]`–`[4999]`), `.mbti` interface drift, `moon fmt` drift, and single-file unit test failures. Infrastructure timeouts, E2E failures, high-risk security/schema paths, and RFC 0004 acceptance report failures are always handed off to humans.
- **Persistent `K = 2` circuit breaker**: keyed by `(repository_id, mr_number, root_human_source_sha)` with atomic pre-reservation before execution. Bot commits, target advances, reruns, crashes, timeouts, and duplicate redeliveries never reset or refund the budget.
- **Zero-secrets sandbox & CAS push guard**: strips all credentials/tokens and disables cloud IMDS (`AWS_EC2_METADATA_DISABLED=true`) inside the patch generator; verifies `current_head_sha === expected_head_sha` before pushing and discards stale patches if a human pushed concurrently.
