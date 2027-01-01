# Security Scanning: Reachable CVE & SAST Integration (Stage 3)

MoonHub integrates **OSV-Scanner** (dependency & reachable CVE call analysis) and
**Semgrep** (multi-language SAST) directly into MoonHub's native workflow run reports
and **MR Diff inline annotations** with **zero database schema changes**.

## Architecture

1. **Zero-Secrets Scanning**: Security workflows run on `pull_request`, `merge_group`,
   and `schedule` with `permissions: { contents: read }` and require no repository or
   organization secrets.
2. **Noise Reduction via Call Analysis & Severity Gating**:
   - `osv-scanner --experimental-call-analysis=all` identifies whether vulnerable
     dependency symbols are actually reachable from project code.
   - `scripts/sarif-to-moonhub.cjs` combines OSV-Scanner SARIF + OSV JSON reachability
     metadata and Semgrep SARIF results:
     - **Reachable `CRITICAL` / `HIGH` findings** emit `::error` workflow commands
       (rendered inline on MR Diff lines and persisted to `run_reports`) and fail the
       check closed (`exit 1`).
     - **Unreachable CVEs** (`called: false`) are downgraded to non-blocking `::notice`
       annotations so AI-authored and high-frequency PRs are not flooded with unexploitable
       transitive noise.
     - **Annotation budget**: findings are prioritized by active severity and capped at
       MoonHub's 200-annotation-per-job limit (`docs/run-reports.md`) with an explicit
       truncation notice.
3. **Expiry-Gated Waivers (`.moonhub/security-ignore.json`)**:
   - Temporary suppressions require an explicit `id`, `reason`, and ISO-8601
     `expires_at` timestamp.
   - Expired waivers automatically stop suppressing findings and surface in
     `$GITHUB_STEP_SUMMARY` so exceptions never silently rot.

```json
{
  "ignore": [
    {
      "id": "GHSA-xxxx-yyyy-zzzz",
      "path": "package-lock.json",
      "reason": "Mitigated by input length limit; upgrading in milestone 2",
      "expires_at": "2027-03-01T00:00:00Z"
    }
  ]
}
```

## Reusable Workflow Template (OSV-Scanner + Semgrep)

```yaml
name: Security Scan (OSV-Scanner + Semgrep)
on:
  pull_request:
  merge_group:
  schedule:
    - cron: '0 3 * * *'

permissions:
  contents: read

jobs:
  security:
    runs-on: ubuntu-24.04
    steps:
      - uses: actions/checkout@v4

      - name: Run OSV-Scanner (reachable CVE analysis)
        run: |
          osv-scanner scan source --recursive \
            --experimental-call-analysis=all \
            --format=sarif --output="$RUNNER_TEMP/osv.sarif" . || true
          osv-scanner scan source --recursive \
            --experimental-call-analysis=all \
            --format=json --output="$RUNNER_TEMP/osv.json" . || true

      - name: Run Semgrep SAST
        run: |
          semgrep scan --config p/security-audit --config p/owasp-top-ten \
            --sarif --output "$RUNNER_TEMP/semgrep.sarif" --metrics=off . || true

      - name: Publish MoonHub annotations & enforce high-severity gate
        run: |
          node scripts/sarif-to-moonhub.cjs \
            --sarif "$RUNNER_TEMP/osv.sarif" \
            --sarif "$RUNNER_TEMP/semgrep.sarif" \
            --osv-json "$RUNNER_TEMP/osv.json" \
            --waivers .moonhub/security-ignore.json \
            --fail-on high \
            --json-out "$RUNNER_TEMP/security-report.json"
```

## Reading Results via API, CLI, and MCP

Because `scripts/sarif-to-moonhub.cjs` emits standard MoonHub workflow annotations and
writes `$GITHUB_STEP_SUMMARY`, findings appear automatically across all surfaces:

- **MR Diff & Checks UI**: inline annotations on affected file lines + Markdown summary.
- **Native API**: `GET /-/api/v1/repos/:owner/:repo/runs/:number/reports` and `GET /-/api/v1/repos/:owner/:repo/mrs/:number/checks`.
- **CLI**: `moonhub ci reports --repo owner/name --run <number>`.
- **MCP**: `moonhub_get_run_reports` and `moonhub_get_merge_request_checks`.

## Local Verification

```bash
node --test scripts/sarif-to-moonhub-test.cjs
```
