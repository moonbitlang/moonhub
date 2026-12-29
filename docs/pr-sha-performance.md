# Pull request performance on PostgreSQL 16

## Nine performance fixes for PR #424

The [three-build trace](pr-sha-followup.jsonl) uses fresh databases and
repositories on the same Linux host. Each build received 20 serial source
pushes, eight more in a burst, 20 target advances and ten queue admissions.
The table reports nearest-rank p50 / p95 in milliseconds. The lock rows
measure elapsed time from successful acquisition to unlock on repository
name locks, including the SSH receive path. Git counts include successful
Git executions in each traced process tree.

| Measurement | development f603fc6e | PR 6890af21 | With fixes |
|---|---:|---:|---:|
| Source comparison | 927 / 982 | 971 / 1,055 | 965 / 1,110 |
| Target comparison | 928 / 943 | 961 / 983 | 957 / 984 |
| PR detail HTTP | 39 / 43 | 62 / 66 | 38 / 41 |
| Web lock hold | 31.5 / 80.7 | 36.4 / 92.1 | 36.2 / 97.6 |
| SSH lock hold | 135 / 155 | 144 / 212 | 144 / 205 |
| Git processes, Web + SSH | 1,619 + 349 | 2,044 + 381 | 1,986 + 381 |
| Queue throughput (PR/s) | 0.702 | 0.618 | 0.616 |
| Permanent refs, open → serial → burst → target | 3 → 63 → 66 → 126 | 3 → 43 → 45 → 45 | 3 → 43 → 45 → 45 |

Source p95 stayed below 1.2 s and rose 54 ms from the previous PR head.
One candidate sample took 1.482 s. Queue throughput was nearly unchanged
from that head and below development. This is one traced drain per build.
Other local checks overlapped parts of the run. Each build dispatched 28
push runs and five checks with no duplicates. Burst peaks were eight
unprocessed requests for one PR and seven pipeline events. The unannotated
PR scheduled zero remaps. The separate 100-comment test holds the worker
at a barrier and verifies another repository publishes before it resumes.

### Isolated history and Git probes

The [SQL observations](pr-sha-history.jsonl) compare the two schema 88
builds. The fixture extracts the production SQL, discards a warm-up and
reports the median of five executions. The approval row sums 12 successive
statements in one transaction. Timeline time includes client round trips.
Visits count returned and filtered rows multiplied by scan loops in
`EXPLAIN ANALYZE`. They can include multiple visits to the same row.

| Workload | PR 6890af21 | With fixes |
|---|---:|---:|
| 1. Dismiss approvals, 800,000 reviews across 4,000 PRs | 2,747.7 ms, 800,000 visits per branch | 7.36 ms, 200 visits per branch |
| 2. Latest authorized push, 200,000 events with 30 matches on an old ref | 571.50 ms, 5,998,290 visits | 0.025 ms, one visit |
| 3. Map 100 comments on one file | 500 Git calls, 962 ms | 5 Git calls, 5 ms |
| 4. Obsolete shared checks selected for cleanup | 500 | 0 |
| 5. Historical detail / summary, 50 generations × 20 workflows | 124.59 / 109.81 ms | 0.72 / 0.65 ms |
| 6. Archive enumerations in ten stable polls with 10,000 extra loose refs | 10, median poll 100 ms | 0, median poll 40 ms |
| 7. Missing endpoint / unrelated commit over 500 contexts | 500 / 1,000 Git calls | 1 / 17 Git calls |
| 8. Full timeline page plus pagination row | 51 statements, 26.57 ms | 1 statement, 1.04 ms |
| 9. Unowned SHA after bulk load / after vacuum | 58.97 / 53.90 ms | 5.23 / 0.037 ms |

The Git probes used the pipeline merge check fixture. A separate
`strace -f -e trace=execve` pass counted Git executions between fixture
markers. Five remaps repeated a one-line insertion with 100 anchors
sharing a file and original range. Their counts were 2,500 and 25.
Publication performs zero remap calls. The native test also checks 100
distinct lines. After one binding, ten full polls used 120 and 100 Git
calls. For 500 successive tips on a separate branch the missing endpoint
took 664 → 1 ms and a real commit outside that history took 1,575 → 32 ms
in single untraced lookups. The reported remap and polling medians use
untraced runs. The older build ran alongside other tests, so use Git
counts as the repeatable comparison.

The obsolete query skips both per-check lookups for each of the 500
shared checks. Each historical check query went from 1,501,500 to 3,000
check row visits. The missing SHA query went from 100,000 review visits
to zero before and after vacuum. The post-load delay includes pending GIN
entries. These are SQL misses for an existing but unowned commit. Missing
Git objects stop before this query.

### Index cost

The 12 additional indexes occupied 25.05 MiB. Recreating them on the
populated schema took 370 ms. Inserting 1,000 ref events took 8.09 → 9.65 ms
and generated 513,512 → 636,330 WAL bytes. Inserting 1,000 reviews took
14.37 → 15.10 ms and generated 559,599 → 805,754 WAL bytes. These are
single batches with repeated SHAs. Unique SHAs, larger discussions and
legacy mappings can increase storage. The build time excludes the rest of
the schema migration.

## Earlier PR #424 follow-up on schema 88

The [push and queue measurements](pr-sha-backoff.jsonl) compare `dbcdc6e1`
with the worker change in `1c2b539d` plus the review query changes in this
revision. Both builds used fresh schema 88 databases, the same assets and
the tool versions below. The matching push workflow was enabled in every
run. Each build ran once with strace and once without it. Each run included
48 serial source pushes, eight burst pushes and 48 target-only pushes.
All percentiles use nearest rank.

| Measurement | Before | After |
|---|---:|---:|
| Source, traced (ms p50 / p95) | 984.773 / 2017.331 | 971.025 / 1008.757 |
| Source, untraced (ms p50 / p95) | 945.339 / 964.047 | 953.098 / 1008.359 |
| Target, traced (ms p50 / p95) | 961.493 / 996.398 | 966.802 / 989.935 |
| Target, untraced (ms p50 / p95) | 937.850 / 965.256 | 939.108 / 957.623 |
| Web name lock (µs p50 / p95) | 32 / 91 | 30 / 90 |
| SSH name lock (µs p50 / p95) | 61 / 118 | 67 / 119 |
| Queue, traced (PR/s) | 0.815 | 0.833 |
| Queue, untraced (PR/s) | 0.893 | 0.836 |

The candidate met the 1.2 s source p95 target in both runs. Ten traced
baseline samples and one untraced baseline sample exceeded 1.9 s. All
96 candidate samples finished within 1.119 s. Untraced p95 rose by 44 ms.
Lock overlap varied between runs, so the traced improvement cannot predict
the frequency of stalls in production.

In the candidate Web trace, the work lock was reacquired 52.1 ms after a
capture conflict and 52.4 ms after a publication conflict, measured from
the work unlock. During the burst the gaps were 50.9, 101.4, 202.6 and
401.3 ms. The lock percentiles above cover successful name acquisitions
only (388 and 395 Web, 113 SSH per build). Maximum SSH wait rose from
0.217 to 27.156 ms. The Web maximum fell from 457.470 to 249.882 ms.

Every run dispatched exactly 56 push runs and five PR checks in input
order. Permanent refs went from 3 to 99 to 101 and stayed at 101 through
all target advances. The corresponding row counts were 2, 98, 107 and 107.
All four queues merged ten PRs. The untraced queue took 11.959 s after
the change versus 11.193 s before. With one drain per configuration and
opposite changes under tracing, the throughput difference is inconclusive.

### Review planning and authenticated lists

The [review samples](pr-sha-reviews.jsonl) use the actual `merge_meta` and
`decisions` statements from each checkout. Each cell shows before → after
in ms. SQL values are medians. Prepared and detail times sum planning and
execution per observation before taking the median.

| History | IDs | Metadata planning | Metadata execution | Prepared metadata | One detail query |
|---|---:|---:|---:|---:|---:|
| Empty | 12 | 1.376 → 0.966 | 0.067 → 0.064 | 0.103 → 0.100 | 0.940 → 0.557 |
| Empty | 51 | 1.396 → 0.961 | 0.071 → 0.065 | 0.126 → 0.116 | 0.978 → 0.554 |
| Ordinary | 12 | 1.380 → 0.982 | 0.305 → 0.251 | 0.319 → 0.293 | 0.970 → 0.582 |
| Ordinary | 51 | 1.395 → 1.006 | 0.798 → 0.708 | 0.839 → 0.756 | 0.973 → 0.583 |
| Long | 12 | 1.440 → 1.017 | 0.696 → 0.678 | 0.576 → 0.555 | 1.057 → 0.632 |
| Long | 51 | 1.486 → 1.027 | 1.908 → 1.820 | 1.796 → 1.642 | 1.098 → 0.642 |

| History | IDs | HTTP before (ms p50 / p95) | HTTP after (ms p50 / p95) |
|---|---:|---:|---:|
| Empty | 12 | 7.890 / 8.867 | 7.599 / 9.412 |
| Empty | 51 | 7.652 / 8.647 | 7.302 / 8.317 |
| Ordinary | 12 | 11.624 / 14.720 | 10.810 / 12.842 |
| Ordinary | 51 | 15.134 / 17.586 | 14.423 / 16.942 |
| Long | 12 | 12.068 / 14.431 | 11.873 / 13.229 |
| Long | 51 | 17.059 / 18.885 | 15.417 / 16.435 |

The ordinary repository has 51 PRs with one approval each. The long history
has 4,000 PRs across eight repositories with 32 decisions per PR from one
reviewer. The newest decision is an approval. The probe checks list and
detail results for every selected PR, opens 12 or 51 PRs in the measured
repository and requests the first page. The 51st row supplies pagination.
For empty data the SQL probes pass missing IDs, and both HTTP runs return
the same empty list without a metadata lookup.

Each case discarded eight warm-ups and recorded 50 samples without strace.
Each prepared statement used five custom plans and 53 generic plans including
warm-ups. Removing the repeated joins reduced median planning by 28–31%.
The warmed generic plans showed smaller gains. HTTP results varied with
the workload. In the separate untraced push fixture, median latency for
12 PRs increased from 11.944 to 12.571 ms. The host also ran other local
tests during parts of these measurements.

Schema 88 is still under development. The shared views are installed on
fresh databases and on upgrade from 87. Reinitializing a disposable database
or migrating the views separately is necessary for an earlier schema 88
installation because the version check skips installation there.

## Original schema 87 to 88 comparison

This is a local comparison for [issue 416](https://github.com/moonbitlang/moonhub/issues/416).
The baseline is `009a3db27464a255fa94ec7ae4287fa34d6e619d` (schema 87).
The candidate is the uncommitted SHA implementation on `f603fc6e` (schema 88).
Both servers used `moonc v1.0.0-rc3+59b6157b9`, native debug builds with
`--strip --deny-warn`, the same browser assets, Node 24.24.0, Git 2.43.0,
strace 6.8 and PostgreSQL 16.16 on Linux. Only the disposable cluster had
`fsync=off` and `jit=off`. Each run used a new schema and a new Git repository.

### Results

[Raw measurements](pr-sha-performance.jsonl) contain one JSON object per build.
Times below are nearest-rank p50 / p95. For a sorted series of length `n`,
read the one-based observation at `ceil(n * p)`.

| Measurement | n (87) | Schema 87 | n (88) | Schema 88 |
|---|---:|---:|---:|---:|
| List SQL (ms) | 50 | 0.114 / 0.19 | 50 | 0.117 / 0.15 |
| List HTTP (ms) | 50 | 9.933 / 10.989 | 50 | 11.047 / 12.962 |
| Source comparison (ms) | 20 | 830.965 / 1934.376 | 20 | 818.748 / 855.348 |
| Target-only comparison (ms) | 20 | 796.041 / 858.543 | 20 | 814.184 / 825.414 |
| Web repository lock (µs) | 261 | 33 / 3186 | 252 | 33 / 124 |
| SSH repository lock (µs) | 57 | 15 / 4243 | 57 | 56 / 8056 |
| Duplicate push runs | 28 | 0 | 28 | 0 |
| Duplicate PR check runs | 5 | 0 | 5 | 0 |
| Queue throughput (PR/s) | 10 | 0.719 (13.909 s) | 10 | 0.799 (12.510 s) |

#### Storage after each stage

| One draft PR | Rows (87) | Rows (88) | Permanent refs (87) | Permanent refs (88) |
|---|---:|---:|---:|---:|
| Open | 3 | 2 | 3 | 3 |
| After 20 serial source pushes | 43 | 42 | 63 | 43 |
| After 8 more source pushes in a burst | 45 | 51 | 66 | 45 |
| After 20 target-only pushes | 85 | 51 | 126 | 45 |

Rows count the PR, activity and saved revision tables. Schema 88 has zero
imported legacy ranges on this fresh database. Permanent refs count
`refs/moonhub/mr/` and `refs/moonhub/archive/`. The three movable schema 88
refs (head, target and tree) are reported separately as `live` in the raw
data. Checks, pipelines, ordinary branches and temporary worker refs are out
of scope for this storage measurement. These counts do not measure bytes or
how many Git objects a repository can reclaim.

The twenty serial source pushes add two rows each on both builds. Schema 87
records a revision and a comparison event. Schema 88 records a push receipt
and a comparison event. The eight-push burst converged in one new comparison on each build.
Each schema 88 receipt retains the identity of a real push even when several
pushes share a single published comparison. The extra activity rows preserve
the audit trail. The common ancestor and target share one archive pin on this
history. Each published source change adds two permanent pins for the new
source commit and tree. Advancing only the target updates the live comparison
without adding more permanent pins or PR history rows on schema 88.

#### Timing differences

Median HTML latency increased by 1.114 ms. List SQL execution changed by
0.003 ms. The page also fetches review and check metadata. In a separate
[planning probe](pr-sha-planning.jsonl), PostgreSQL planned the actual
`merge_meta` query with 12 IDs against each empty schema. After three warm-ups,
50 samples per build measured 0.334 / 0.412 ms and 1.092 / 1.417 ms respectively.
This isolates a 0.758 ms increase in median planning time. Schema 88 expands
`merge_effective_review` to resolve the latest decisions, current branch policy
and last push before counting approvals. This extra planning is consistent
with much of the page latency increase. The probe cannot attribute the
entire difference or predict behavior on large review histories.

SSH lock p95 increased by 3.813 ms. Three of 57 acquisitions exceeded 1 ms
in each run, making p95 the smallest of these three observations. The
maximum fell from 33.455 to 11.066 ms and total SSH wait fell from 66.202 to
32.523 ms. The Web lock maximum also fell from 1206.578 to 251.709 ms.
The tails depend on overlap with background workers. A single run provides
limited evidence about tail changes in either direction.

### Rerun with publication recovery

The [follow-up run](pr-sha-recovery-performance.jsonl) compared the same
schema 87 baseline with the working tree based on `c1cf4f0d`. It includes
the publication journal and the grouped check summary. The
[planning samples](pr-sha-recovery-planning.jsonl) use the updated
`merge_meta` query. Times are nearest-rank p50 / p95.

| Measurement | Samples per build | Schema 87 | Schema 88 |
|---|---:|---:|---:|
| List HTTP (ms) | 50 | 10.946 / 12.091 | 11.741 / 13.227 |
| List SQL execution (ms) | 50 | 0.102 / 0.170 | 0.127 / 0.176 |
| Metadata SQL planning (ms) | 50 | 0.377 / 0.565 | 1.434 / 1.826 |
| Source comparison (ms) | 20 | 929.196 / 959.356 | 980.891 / 2019.395 |
| Target-only comparison (ms) | 20 | 931.069 / 948.244 | 953.040 / 1009.339 |

Five source comparisons on schema 88 took over 1.9 seconds, compared with
one on schema 87. The measurement includes worker scheduling. This single
run cannot isolate the cost of publication recovery. Both queues published
all ten PRs in 16.30 and 16.81 seconds respectively. Both builds recorded
zero duplicate push runs and zero duplicate PR checks. On schema 88 the
20 target-only advances left the PR at 51 rows and 45 permanent refs.

## What the samples cover

- **PR list.** For 12 open PRs, discard three warm-ups, then repeat 50 times.
  Fetch the authenticated HTML at `/root/demo/merge-requests` over loopback,
  read its body and check the first PR is present. Independently extract the
  `list_merges` query with both interpolated joins from each build's
  `database/collaboration/merge_store.mbt`. Measure PostgreSQL execution time
  with `EXPLAIN (ANALYZE, TIMING OFF, FORMAT JSON)` and assert 12 rows. The
  HTTP measurement also includes session handling, metadata and rendering.
- **Comparison.** Each push goes through Git receive-pack, the SSH forced
  command and the real hooks. Start at the committed ref hook receipt and
  stop when the published source or target SHA matches in PostgreSQL. This
  includes worker scheduling, the client finishing the push and polling at
  10 ms intervals with a fresh connection. A source sample also includes a
  detail request. During the first source push, a FIFO holds the pre-receive
  hook until browse, detail and diff requests finish on both builds.
- **CI.** One workflow matches pushes to `feature`. The fixture checks all
  28 ordered commit SHAs, including the burst. A separate ready PR targeting
  `checks` has one matching pull-request workflow and five different source
  SHAs. Two detail reads follow each dispatch. After the merge queue drains,
  the fixture rechecks both ordered run lists. Each input must appear exactly
  once. Workers create actual runs. There is no external runner.
- **Lock waits.** Trace the Web server and SSH commands with
  `strace -f -ttt -T -y` and a syscall filter. Count successful repository
  name lock acquisitions paired with unlocks. Use the duration of `flock`
  in microseconds, including syscall and tracing overhead. Pool all Web
  sample windows. Failed nonblocking probes and PostgreSQL locks are excluded.
- **Queue.** Create ten nonconflicting PRs from the same target, enable
  required queueing with zero required reviews, no required workflows and
  one PR per publication. Submit the ten real merge forms concurrently.
  Time the first request through observing ten inactive entries with
  merged groups whose candidate SHAs match the PR merge receipts. Verify
  every commit is an ancestor of the target and all ten files survived.
  Throughput includes admission and worker polling.

This comparison covers a small repository and a single queue drain per build.
The host was shared with other work, including a CPU-intensive scan. Worker
polling, tracing, scheduler load and cache state can affect individual samples.
These observations cannot establish production capacity or a write-freeze
duration.

## Reproduce

Use Linux with Git, Git LFS, OpenSSH, util-linux, coreutils and strace with
permission to trace child processes. Set `MOONHUB_TEST_POSTGRES_CONFIG` to
the absolute path of a [disposable test database configuration](../db/postgres/README.md#tests).
Use the pinned toolchain and resolve the workspace dependencies in each tree.

```sh
set -eu
export MOONHUB_BASELINE_ROOT="$(mktemp -d)"
export MOONHUB_INTERMEDIATE_ROOT="$(mktemp -d)"
git archive 6890af21 | tar -x -C "$MOONHUB_INTERMEDIATE_ROOT"
git archive f603fc6e | tar -x -C "$MOONHUB_BASELINE_ROOT"
npm ci --prefix deploy
npm ci --prefix js
npm run build --prefix js
for tree in "$MOONHUB_BASELINE_ROOT" "$MOONHUB_INTERMEDIATE_ROOT" "$PWD"; do
  moon -C "$tree/moonhub_server" build --target native --strip --deny-warn . cmd/moonhub-diff-worker
done
server=_build/native/debug/build/hackwaly/moonhub_server/moonhub_server.exe
export MOONHUB_BASELINE_BINARY="$MOONHUB_BASELINE_ROOT/$server"
export MOONHUB_BINARY="$PWD/$server"
unset MOONHUB_DIFF_WORKER MOONHUB_BENCHMARK_BROWSER MOONHUB_BENCHMARK_REVIEWS
export MOONHUB_BENCHMARK_SAMPLES=20
MOONHUB_BENCHMARK_TRACE=1 node scripts/mr-write-locks-smoke.cjs > /tmp/pr-sha-followup.jsonl
node scripts/fixtures/pr-sha-history.cjs > /tmp/pr-sha-history.jsonl
```

For the earlier backoff comparison, repeat the setup using `dbcdc6e1`
as the baseline and the earlier candidate checkout. Omit the intermediate
checkout and use the following measurements.

```sh
unset MOONHUB_INTERMEDIATE_ROOT
export MOONHUB_BENCHMARK_SAMPLES=48
MOONHUB_BENCHMARK_TRACE=1 node scripts/mr-write-locks-smoke.cjs > /tmp/pr-sha-backoff.jsonl
export MOONHUB_BENCHMARK_TRACE=0
node scripts/mr-write-locks-smoke.cjs >> /tmp/pr-sha-backoff.jsonl
MOONHUB_BENCHMARK_REVIEWS=1 node scripts/mr-write-locks-smoke.cjs > /tmp/pr-sha-reviews.jsonl
node scripts/fixtures/pr-sha-benchmark.cjs > /tmp/pr-sha-planning.jsonl
```

Each binary migrates its own schema from its own checkout. The fixture
reads the installed version to select its queries. To reproduce the historical
baseline, archive `009a3db27464a255fa94ec7ae4287fa34d6e619d`, use 20 samples
and omit the review history run, which needs two schema 88 builds.
The trace fields are present only in traced runs. The only schema 87
queries in this benchmark are fixture reads in
[`pr-sha-benchmark.cjs`](../scripts/fixtures/pr-sha-benchmark.cjs). The
ordinary smoke test runs without a baseline by unsetting both baseline
variables. A short diagnostic run can set `MOONHUB_BENCHMARK_SAMPLES=2`.
