# Large-Repository Stress Testing

`scripts/stress-bench.mjs` exercises MoonHub against five `git fast-import` synthetic stress fixtures (`synth-wide-dir` 5k files in root, `synth-many-files` 100k files, `synth-deep-history` 50k commits, `synth-many-refs` 3,200 refs, `synth-mega-diff` 1,500 files + 10k-line file) and optional real bare repositories such as `llvm/llvm-project`.

## Running Locally

```bash
npm run build --prefix js
moon -C moonhub_server build --target native --release --strip --deny-warn . cmd/moonhub-diff-worker
bash scripts/start-test-postgres.sh

# Synthetic suite with baseline vs. maintained index comparison and budget checks
node scripts/stress-bench.mjs --synthetic --compare-maintenance --assert-budgets \
  --output-json /tmp/stress-results.json --output-md /tmp/stress-summary.md

# Include a real bare monorepo mounted in place without copying
node scripts/stress-bench.mjs --synthetic --repos-dir /data/stress-repos \
  --repo llvm-project=/data/stress-repos/bench/llvm-project.git --assert-budgets
```

Set `MOONHUB_REPOSITORY_MAINTENANCE=false` to disable automatic background `commit-graph` / `pack-refs` maintenance when measuring unindexed baselines.

## Scheduled CI & Budgets

[`.github/workflows/stress-bench.yml`](../.github/workflows/stress-bench.yml) runs weekly (Monday 03:00 UTC) and via `workflow_dispatch`, enforcing budgets in `scripts/stress-bench.mjs` (`0` HTTP 5xx/transport errors, `home_html <= 64 KB` on large-ref repos, streaming file search returns hits past the 5,000-file prefix cap, deep-history/mega-diff latency limits, and peak RSS `<= 384 MB`).

## Reference Results (`llvm-project` + Synthetic Suite, 12-core Apple Silicon)

| Workload | Baseline (Unindexed, Inline Refs) | Optimized | Improvement |
|---|---:|---:|---:|
| `llvm-project` `home_html` size / warm p50 | 1,045.5 KB / 16.5 ms | **54.5 KB / 7.5 ms** | **19.2x smaller / 2.2x faster** |
| `llvm-project` `home_spa_json` size / warm p50 | 566.3 KB / 13.5 ms | **32.1 KB / 7.2 ms** | **17.6x smaller / 1.9x faster** |
| `llvm-project` `browse_commit_count` (cold) | 2,323.6 ms | **146.9 ms** | **15.8x faster** |
| `llvm-project` `history_llvm_64rows` / `clang/lib/Sema` (cold) | 4,837 ms / 5,168 ms | **464 ms / 519 ms** | **10.0-10.4x faster** |
| `llvm-project` `browse_files?q=SemaExpr` | 0 matches (5k cap) | **4 matches (341 ms)** | Fixed |
| `synth-many-files` `browse_files?q=pkg-099` | 0 matches (5k cap) | **1,000 matches (132 ms)** | Fixed |
| `synth-many-refs` `home_html` size / warm p50 | ~1,280 KB / 75.0 ms | **25.9 KB / 7.4 ms** | **49.4x smaller / 10.1x faster** |
| Mixed concurrency `c=16` (10 s, incl. `llvm-project`) | 104.5 req/s (p95 266 ms) | **264.5 req/s (p95 99 ms)** | **2.53x throughput, 2.7x p95** |
| Peak server RSS (`c=16`, 0 errors) | 111.0 MB | **111.2 MB** | Bounded |

## Commit / PR / CLI Replay Stress Testing

`scripts/stress-replay.mjs` replays a consecutive first-parent commit window from a bare repo (preserving full history via local hardlinked mirror) or a synthetic repo through Smart HTTP `git push`, `moonhub` CLI / REST API MR creation, structured MoonDiff, comments, merge execution, and concurrent background reads.

```bash
moon -C moonhub build --target native --release --strip --deny-warn cmd/moonhub
node scripts/stress-replay.mjs --repo /data/stress-repos/bench/llvm-project.git --commits 30 --mode pr --driver mixed --bg-readers 4
node scripts/stress-replay.mjs --repo /data/stress-repos/bench/llvm-project.git --commits 30 --mode push --driver api --bg-readers 4
```

Reference `llvm-project` 30-commit PR + CLI/API replay (12-core Apple Silicon, `bg-readers=4`, 0/30 errors, peak RSS 43.7 MB): `mr_merge_wait` **885 → 128.2 ms p50** (max **1,950 → 202.3 ms**, 6.9x faster with `CondVar` wakeup); CLI overhead `+2–5 ms` over REST API; concurrent background reads **343.8 req/s** (`28,001/28,001` 200 OK, p95 `15.9 ms`).
