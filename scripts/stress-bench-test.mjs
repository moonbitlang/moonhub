import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { test } from 'node:test';
import { fileURLToPath } from 'node:url';
import {
  DEFAULT_BUDGETS,
  evaluateBudgets,
  formatMarkdownReport,
  parseCliArgs,
  percentile,
} from './stress-bench.mjs';
import { DEFAULT_REPLAY_BUDGETS, evaluateReplayBudgets, formatReplayMarkdown, parseReplayArgs, parseRustBorsSubject, sanitizeNameKey, sanitizeText, summarizeSamples } from './stress-replay.mjs';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');

test('parseCliArgs handles defaults, external repos, and validation', () => {
  assert.equal(parseCliArgs([]).synthetic, true);
  const ext = parseCliArgs(['--repo', 'llvm-project=/data/llvm.git', '--concurrency', '4,8', '--assert-budgets']);
  assert.equal(ext.synthetic, false);
  assert.deepEqual(ext.repos, [{ name: 'llvm-project', path: '/data/llvm.git' }]);
  assert.deepEqual(ext.concurrency, [4, 8]);
  assert.equal(ext.assertBudgets, true);
  assert.throws(() => parseCliArgs(['--no-synthetic']), /--synthetic/);
  assert.throws(() => parseCliArgs(['--repo', 'bad/name=/tmp/a']), /Invalid repository name/);
  assert.throws(() => parseCliArgs(['--repo', 'dup=/a', '--repo', 'dup=/b']), /Duplicate --repo/);
  assert.throws(() => parseCliArgs(['--concurrency', '0']), /positive integer/);
  assert.throws(() => parseCliArgs(['--unknown']));
});

test('percentile, evaluateBudgets, and formatMarkdownReport detect regressions', () => {
  assert.equal(percentile([], 50), 0);
  assert.equal(percentile([10, 20, 30, 40, 50], 50), 30);
  const healthy = {
    phase: 'maintained', timestamp: '2026-12-30T00:00:00Z', initialRssMb: 35, finalRssMb: 92,
    repos: {
      'synth-many-refs': { refCount: 3201, hasCommitGraph: true, hasPackedRefs: true, cases: {
        home_html: { coldStatus: 200, coldMs: 18, coldBytes: 18432, warmP50Ms: 9, warmP95Ms: 12 },
        browse_refs_search: { coldStatus: 200, coldMs: 4, coldBytes: 2100, warmP50Ms: 2, warmP95Ms: 3, extra: { total: 10 } },
      } },
      'synth-many-files': { refCount: 1, hasCommitGraph: true, hasPackedRefs: true, cases: {
        browse_files_q_pkg099: { coldStatus: 200, coldMs: 130, coldBytes: 12000, warmP50Ms: 130, warmP95Ms: 150, extra: { total: 1000, truncated: false } },
      } },
      'synth-deep-history': { refCount: 1, hasCommitGraph: true, hasPackedRefs: true, cases: {
        home_html: { coldStatus: 200, coldMs: 30, coldBytes: 30000, warmP50Ms: 7, warmP95Ms: 8 },
        browse_commit_count: { coldStatus: 200, coldMs: 12, coldBytes: 24, warmP50Ms: 2, warmP95Ms: 3 },
        history_dir_0_with_ancient: { coldStatus: 200, coldMs: 38, coldBytes: 2000, warmP50Ms: 3, warmP95Ms: 3 },
      } },
      'synth-mega-diff': { refCount: 2, hasCommitGraph: true, hasPackedRefs: true, cases: {
        mega_diff_manifest_p1: { coldStatus: 200, coldMs: 9, coldBytes: 36000, warmP50Ms: 8, warmP95Ms: 9 },
        mega_diff_file_lexical: { coldStatus: 200, coldMs: 22, coldBytes: 2400, warmP50Ms: 8, warmP95Ms: 9 },
      } },
      'llvm-project': { refCount: 2411, hasCommitGraph: true, hasPackedRefs: true, cases: {
        home_html: { coldStatus: 200, coldMs: 80, coldBytes: 55000, warmP50Ms: 7, warmP95Ms: 8 },
        browse_files_q_sema: { coldStatus: 200, coldMs: 340, coldBytes: 600, warmP50Ms: 340, warmP95Ms: 350, extra: { total: 4, truncated: false } },
      } },
    },
    concurrency: { c8: { concurrency: 8, requests: 2000, rps: 250, p50: 14, p95: 78, p99: 84, max: 140, statusCounts: { 200: 2000 }, peakServerRssMb: 110 } },
  };
  const pass = evaluateBudgets(healthy);
  assert.equal(pass.ok, true, pass.failures.join('\n'));
  assert.match(formatMarkdownReport(healthy, { baseline: healthy, budgetResult: pass }), /Maintenance Comparison[\s\S]*Performance Budgets \(PASS\)/);

  const regressed = structuredClone(healthy);
  regressed.repos['synth-many-refs'].cases.home_html.coldBytes = DEFAULT_BUDGETS.maxManyRefsHomeBytes + 1;
  regressed.repos['synth-many-files'].cases.browse_files_q_pkg099.extra.total = 0;
  regressed.concurrency.c8.statusCounts['503'] = 1;
  regressed.concurrency.c8.peakServerRssMb = DEFAULT_BUDGETS.maxPeakServerRssMb + 1;
  const fail = evaluateBudgets(regressed);
  assert.equal(fail.ok, false);
  for (const key of ['http_5xx_or_transport_errors', 'peak_server_rss_mb', 'synth-many-refs.home_html.bytes', 'synth-many-files.browse_files_q_pkg099.total'])
    assert.ok(fail.failures.some(f => f.includes(key)), key);
});

test('stress-bench workflow runs on schedule/dispatch with pinned actions and budget checks', () => {
  const wf = fs.readFileSync(path.join(root, '.github/workflows/stress-bench.yml'), 'utf8');
  assert.match(wf, /schedule:\n(?:\s+#.*\n)*\s+- cron:/);
  assert.match(wf, /workflow_dispatch:/);
  assert.doesNotMatch(wf, /pull_request:/);
  assert.match(wf, /actions\/checkout@[a-f0-9]{40}/);
  assert.match(wf, /actions\/setup-node@[a-f0-9]{40}/);
  assert.match(wf, /actions\/upload-artifact@[a-f0-9]{40}/);
  assert.match(wf, /scripts\/stress-bench\.mjs[\s\S]*--compare-maintenance[\s\S]*--assert-budgets/);
  assert.match(wf, /scripts\/stress-replay\.mjs[\s\S]*--synthetic[\s\S]*--driver mixed[\s\S]*--assert-budgets/);
  assert.match(wf, /scripts\/stress-replay\.mjs[\s\S]*--mode team[\s\S]*--merge-queue[\s\S]*--assert-budgets/);
});

test('stress-replay arg parser, text sanitizer, stats, budgets, and markdown report', () => {
  const pick = a => [a.synthetic, a.commits, a.mode, a.driver, a.bgReaders, a.maintenance, a.assertBudgets];
  assert.deepEqual(pick(parseReplayArgs([])), [true, 20, 'pr', 'cli', 4, true, false]);
  assert.deepEqual(pick(parseReplayArgs(['--repo', '/data/llvm-project.git', '--commits', '50', '--mode', 'push', '--driver', 'mixed', '--bg-readers', '0', '--maintenance', 'false', '--assert-budgets'])), [false, 50, 'push', 'mixed', 0, false, true]);
  for (const [args, re] of [[['--mode', 'bad'], /pr, push, or team/], [['--driver', 'ssh'], /cli, api, or mixed/], [['--commits', '0'], /positive integer/], [['--maintenance', 'maybe'], /true or false/]])
    assert.throws(() => parseReplayArgs(args), re);
  const teamArgs = parseReplayArgs(['--synthetic', '--mode', 'team', '--team-size', '120', '--concurrency', '4', '--open-prs', '6', '--merge-queue']);
  assert.deepEqual([teamArgs.mode, teamArgs.teamSize, teamArgs.concurrency, teamArgs.openPrs, teamArgs.mergeQueue], ['team', 120, 4, 6, true]);
  assert.deepEqual(parseRustBorsSubject('Auto merge of #166099 - TTyChud:fix-151964-ice, r=jackh726'), { prNumber: '166099', author: 'TTyChud', branch: 'fix-151964-ice', reviewer: 'jackh726' });
  assert.equal(parseRustBorsSubject('Normal LLVM commit'), null);
  const used = new Set();
  assert.equal(sanitizeNameKey('Esteban Küber', used), 'esteban-ku-ber');
  assert.equal(sanitizeNameKey('Esteban Küber', used), 'esteban-ku-ber-2');
  assert.equal(sanitizeNameKey('api', used), 'dev-api');
  assert.equal(sanitizeText('  hi\x00there\x07  ', 20), 'hi there');
  assert.equal(sanitizeText('', 20, 'fallback'), 'fallback');
  assert.equal(sanitizeText('abcdef', 4), 'abcd');
  assert.deepEqual(summarizeSamples([10, 30, 20, 40, 50]), { count: 5, p50: 30, p95: 50, max: 50, avg: 30 });
  const sample = {
    repoName: 'llvm-project', mode: 'pr', driver: 'mixed', maintenance: true, bgReaders: 4, planned: 2, replayed: 2, failed: 0, totalMs: 5200,
    rss: { initialMb: 18, peakMb: 132, finalMb: 120 }, gitBefore: { packs: 1, loose: 0, graphLayers: 1 }, gitAfter: { packs: 2, loose: 8, graphLayers: 2 },
    stages: { git_push: { count: 2, p50: 85, p95: 90, max: 90, avg: 87.5 }, mr_create: { count: 2, p50: 60, p95: 80, max: 80, avg: 70 }, mr_merge_wait: { count: 2, p50: 120, p95: 180, max: 180, avg: 150 } },
    bgRead: { requests: 400, rps: 76.9, p50: 12, p95: 45, p99: 60, max: 80, statusCounts: { 200: 400 }, cancelledDownloads: 12, postChurnDownloadStatus: 200 },
    commits: [{ index: 1, driver: 'cli', sha: 'a'.repeat(40), filesChanged: 5, pushMs: 85, createMs: 25, diffManifestMs: 14, diffFileMs: 18, mergeWaitMs: 150, totalMs: 320, subject: 'Fix | Sema' }],
    errors: [],
  };
  const pass = evaluateReplayBudgets(sample);
  assert.equal(pass.ok, true, pass.failures.join('\n'));
  const md = formatReplayMarkdown(sample, pass);
  assert.match(md, /llvm-project[\s\S]*git_push[\s\S]*Concurrent Background Read Traffic[\s\S]*Fix \\\| Sema[\s\S]*Replay Performance Budgets \(PASS\)/);
  const bad = structuredClone(sample);
  bad.failed = 1; bad.bgRead.statusCounts['500'] = 2; bad.bgRead.postChurnDownloadStatus = 503; bad.rss.peakMb = DEFAULT_REPLAY_BUDGETS.maxPeakServerRssMb + 1;
  bad.stages.mr_create.p95 = DEFAULT_REPLAY_BUDGETS.maxMrCreateP95Ms + 1; bad.stages.mr_merge_wait.p95 = DEFAULT_REPLAY_BUDGETS.maxMrMergeWaitP95Ms + 1;
  const fail = evaluateReplayBudgets(bad);
  assert.equal(fail.ok, false);
  for (const k of ['failed_commits', 'bg_read_errors', 'bg_post_churn_download_status', 'peak_server_rss_mb', 'mr_create.p95_ms', 'mr_merge_wait.p95_ms'])
    assert.ok(fail.failures.some(f => f.includes(k)), k);
});
