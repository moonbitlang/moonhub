# Reproducible Execution Environments (RFC 0006 P0)

MoonHub P0 reproducible environments eliminate mid-run toolchain drift (for example,
when floating `latest` or `nightly` channels advance between jobs in the same run)
with **zero database schema changes**.

## Two-Tier Distribution Architecture

1. **Trusted Prepare Job (Resolve Once Per Channel)**
   - Resolves the exact toolchain release, matching `core`, lockfiles, and any required
     test fixtures once per channel (`latest` and `nightly` run independently so failure
     in one never blocks the other).
   - Emits a lightweight `environment.json` manifest (v1, a few KiB) and computes its
     `manifest_id = sha256:<raw-utf8-bytes>` without re-serialization.
   - Uploads **only** `environment.json` via [Artifact v4](artifact-v4.md) and records
     the release version, manifest SHA-256, and private input expiry in the run summary.
2. **Large Read-Only Inputs via Cache v4 / Immutable Releases**
   - Large toolchains, `core`, and public packages are **never** re-uploaded as per-run
     Artifacts. Consumer jobs fetch them by exact `(role, name, version, sha256)` from
     [Cache v4](cache-v4.md) first, falling back only to the pinned immutable release
     origin and verifying exact byte size and SHA-256 before installation.
   - Private test fixtures that cannot be rebuilt from immutable origins may be stored
     in Artifact v4 with an explicit retention expiry.
3. **Strict Consumer Verification**
   - Consumer jobs validate `environment.json` with `scripts/env-manifest.cjs`, verify
     platform (`os`/`arch`), manifest raw-bytes SHA-256, and every object digest, and
     install into a fresh directory.
   - Consumer and offline reproduction jobs **must never** re-resolve floating channels
     or run `moon update`.

## Manifest v1 Contract (`environment.json`)

```json
{
  "version": 1,
  "os": "linux",
  "arch": "x86_64",
  "base_image_digest": "sha256:1111111111111111111111111111111111111111111111111111111111111111",
  "channel": "nightly",
  "release": "0.1.20261231+6ec65ea",
  "objects": [
    {
      "role": "toolchain",
      "name": "moonbit-cli",
      "version": "0.1.20261231+6ec65ea",
      "source": "immutable_release",
      "path": "toolchain/moonbit-linux-x86_64.tar.gz",
      "bytes": 84213760,
      "sha256": "2222222222222222222222222222222222222222222222222222222222222222"
    },
    {
      "role": "deps_lock",
      "name": "mooncakes-lock",
      "version": "1",
      "source": "workspace",
      "path": "moon.pkg.lock",
      "bytes": 18432,
      "sha256": "3333333333333333333333333333333333333333333333333333333333333333"
    }
  ]
}
```

### Fail-Closed Guarantees

- Unknown `version` values, duplicate JSON keys, path traversal (`..`, absolute paths,
  escaping symlinks, sensitive directories like `.ssh`), or missing toolchain pins are
  rejected immediately.
- Cross-platform mismatches (`os` or `arch` mismatch) fail closed (`platform_mismatch`).
- Corrupted downloads or cache entries fail closed (`checksum_mismatch`) without
  writing tampered files into the destination directory.
- Expired private Artifact v4 inputs fail closed (`input_expired`) and **never**
  silently fall back to a floating release channel.
- Even after the 7-day Artifact v4 retention window expires, saving `environment.json`
  allows complete offline reconstruction as long as the pinned immutable release and
  public dependencies remain available.

## Workflow Template (Dual-Channel Prepare + Consumer)

```yaml
name: Reproducible CI (RFC 0006 P0)
on:
  pull_request:
  push:
    branches: [development]

jobs:
  prepare-latest:
    runs-on: ubuntu-24.04
    outputs:
      manifest_id: ${{ steps.emit.outputs.manifest_id }}
    steps:
      - uses: actions/checkout@v4
      - id: emit
        run: |
          # Resolve exact release once, write environment-latest.json, and record raw SHA-256
          node scripts/env-manifest.cjs validate environment-latest.json
          node scripts/env-manifest.cjs summary environment-latest.json >> "$GITHUB_STEP_SUMMARY"
      - uses: actions/upload-artifact@v4
        with:
          name: env-manifest-latest
          path: environment-latest.json

  check-latest:
    needs: [prepare-latest]
    runs-on: ubuntu-24.04
    steps:
      - uses: actions/checkout@v4
      - uses: actions/download-artifact@v4
        with:
          name: env-manifest-latest
      - run: |
          node scripts/env-manifest.cjs materialize environment-latest.json \
            --expected-id "${{ needs.prepare-latest.outputs.manifest_id }}" \
            --os linux --arch x86_64 \
            --cache "$RUNNER_TEMP/env-cache" \
            --immutable "$RUNNER_TEMP/immutable-releases" \
            --workspace "$GITHUB_WORKSPACE" \
            --dest "$RUNNER_TEMP/pinned-env"
      # Run checks without floating channel resolution or `moon update`
      - run: moon version --all && moon check --deny-warn && moon test
```

## Semantics Across Run Types

| Operation | Environment Resolution | Result Semantics |
| --- | --- | --- |
| New commit / full rerun | Prepare job runs fresh and may advance from A to B | Normal check adjudication |
| `rerun --failed` | Reuses successful prepare job's `environment.json` (stays on A) | Never mixes A and B in one channel |
| Offline reproduction | Pins exact checkout SHA + saved `environment.json` (stays on A) | Diagnostic only; never grants merge eligibility |

## CLI Usage

```bash
# Validate a saved manifest and verify its raw-bytes SHA-256
node scripts/env-manifest.cjs validate environment.json \
  --expected-id sha256:... --os linux --arch x86_64

# Emit Markdown run summary
node scripts/env-manifest.cjs summary environment.json

# Materialize verified inputs using Cache v4 + immutable release stores
node scripts/env-manifest.cjs materialize environment.json \
  --dest /tmp/repro-env --cache /var/cache/moonhub-env \
  --immutable /var/lib/moonhub-releases --workspace .

# Run RFC 0006 P0 verification suite
node --test scripts/env-manifest-test.cjs
```
