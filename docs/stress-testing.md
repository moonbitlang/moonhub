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

## Commit / PR / CLI / Team Replay Stress Testing

Heavy commit, PR, CLI, team/org, and merge-queue replay workloads (plus shared Trace JSONL extraction, multi-seed DST, and RFC 0004 acceptance reports) live in the companion repository `moonbitlang/moonhub-replay`, while `scripts/stress-bench.mjs` stays here for the weekly synthetic GitHub Actions gate and exports the reusable server harness.

```bash
moon -C moonhub build --target native --release --strip --deny-warn cmd/moonhub
node ../moonhub-replay/runner/stress-replay.mjs --moonhub-dir . --repo /data/stress-repos/bench/llvm-project.git --commits 30 --mode pr --driver mixed --bg-readers 4
node ../moonhub-replay/runner/stress-replay.mjs --moonhub-dir . --synthetic --mode team --team-size 120 --commits 4 --open-prs 4 --concurrency 2 --merge-queue --driver mixed --bg-readers 2 --assert-budgets
```

Reference 30-commit PR + CLI/API replay results (12-core Apple Silicon, `driver=mixed`, `bg-readers=4`, 0 errors across all 150 replayed commits):

| Repository | Scale (commits / files / refs / workflows) | `mr_create` p50 / p95 | `mr_merge_wait` p50 / p95 | Bg Reads (100% 200 OK) | Peak RSS |
|---|---|---:|---:|---:|---:|
| `llvm/llvm-project` (C++) | 617k / 196k / 2,411 / 89 | 117 / 129 ms | 128 / 195 ms | 343.8 req/s (p95 15.9 ms) | 43.7 MB |
| `vercel/next.js` (TS/React) | 37.7k / 37.8k / 7,889 / 34 | **73.3 / 81.9 ms** (was 113 / 1,104 ms) | **192.5 / 271.4 ms** (was 195 / 2,205 ms) | 186.2 req/s (p95 73.8 ms) | 46.2 MB |
| `python/cpython` (Python/C) | 135k / 5.8k / 695 / 23 | **55.0 / 69.3 ms** (was 112 / 621 ms) | **123.1 / 130.0 ms** (was 124 / 1,167 ms) | 449.1 req/s (p95 15.7 ms) | 30.0 MB |
| `rust-lang/rust` (Rust) | 353k / 65.8k / 179 / 3 (13 submodules) | **60.0 / 111.0 ms** (was 116 / 250 ms) | **122.2 / 130.9 ms** (was 122 / 1,139 ms) | 465.8 req/s (p95 14.2 ms) | 36.8 MB |
| `kubernetes/kubernetes` (Go) | 145k / 32.1k / 1,329 / 0 | **56.6 / 81.4 ms** (was 108 / 143 ms) | **125.4 / 132.2 ms** (was 125 / 1,172 ms) | 389.0 req/s (p95 19.1 ms) | 30.3 MB |
