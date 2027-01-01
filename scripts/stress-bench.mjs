#!/usr/bin/env node
import { createHash, randomBytes } from 'node:crypto';
import { execFileSync, spawn, spawnSync } from 'node:child_process';
import { existsSync, mkdirSync, mkdtempSync, realpathSync, rmSync, writeFileSync } from 'node:fs';
import { createServer } from 'node:net';
import { tmpdir } from 'node:os';
import { dirname, join, resolve } from 'node:path';
import { setTimeout as delay } from 'node:timers/promises';
import { fileURLToPath } from 'node:url';
import { parseArgs } from 'node:util';
import { createRequire } from 'node:module';

const require = createRequire(import.meta.url);
const root = resolve(dirname(fileURLToPath(import.meta.url)), '..');
const { createTestDatabase, migrateTestDatabase, PostgresFixture } = require('./fixtures/postgres.cjs');

export const DEFAULT_BUDGETS = Object.freeze({
  maxErrorResponses: 0, maxPeakServerRssMb: 384, maxManyRefsHomeBytes: 64 * 1024, maxLlvmHomeBytes: 64 * 1024,
  maxDeepHistoryCommitCountColdMs: 3000, maxDeepHistoryDir0ColdMs: 4000, maxDeepHistoryHomeWarmP50Ms: 500,
  maxMegaDiffManifestColdMs: 2000, maxMegaDiffLexicalColdMs: 3000,
});

const SAFE_REPO = /^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$/;
export const posInt = (flag, v, allowZero = false) => {
  if (!/^\d+$/.test(String(v)) || (!allowZero && Number(v) <= 0)) throw new Error(`${flag} expects ${allowZero ? 'a non-negative' : 'a positive'} integer, got: ${v}`);
  return Number(v);
};

export function parseCliArgs(argv) {
  const { values } = parseArgs({
    args: argv, strict: true, allowPositionals: false,
    options: {
      help: { type: 'boolean', short: 'h', default: false },
      synthetic: { type: 'boolean' },
      'no-synthetic': { type: 'boolean' },
      'compare-maintenance': { type: 'boolean', default: false },
      'assert-budgets': { type: 'boolean', default: false },
      repo: { type: 'string', multiple: true, default: [] },
      concurrency: { type: 'string', default: '8,16' },
      'duration-ms': { type: 'string', default: '8000' },
      'warm-runs': { type: 'string', default: '5' },
      port: { type: 'string', default: '0' },
      'server-bin': { type: 'string' }, 'worker-bin': { type: 'string' },
      'assets-dir': { type: 'string' }, 'repos-dir': { type: 'string' },
      'output-json': { type: 'string' }, 'output-md': { type: 'string' },
    },
  });
  const repos = values.repo.map(spec => {
    const eq = spec.indexOf('=');
    const name = eq > 0 ? spec.slice(0, eq).trim() : '';
    const repoPath = eq > 0 ? spec.slice(eq + 1).trim() : '';
    if (!name || !repoPath) throw new Error(`--repo expects <name>=<path>, got: ${spec}`);
    if (!SAFE_REPO.test(name)) throw new Error(`Invalid repository name in --repo: ${name}`);
    return { name, path: repoPath };
  });
  if (new Set(repos.map(r => r.name)).size !== repos.length) throw new Error('Duplicate --repo name');
  const synthetic = values['no-synthetic'] ? false : (values.synthetic ?? repos.length === 0);
  if (!values.help && !synthetic && !repos.length) throw new Error('Specify --synthetic and/or --repo <name>=<path>');
  const concurrency = values.concurrency.split(',').map(s => s.trim()).filter(Boolean).map(s => posInt('--concurrency', s));
  if (!concurrency.length) throw new Error('--concurrency requires at least one level');
  const port = Number(values.port);
  if (!/^\d+$/.test(values.port) || port > 65535) throw new Error(`--port expects 0-65535, got: ${values.port}`);
  return {
    help: values.help, synthetic, repos, compareMaintenance: values['compare-maintenance'],
    assertBudgets: values['assert-budgets'], concurrency, durationMs: posInt('--duration-ms', values['duration-ms']),
    warmRuns: posInt('--warm-runs', values['warm-runs']), port, serverBin: values['server-bin'] ?? null,
    workerBin: values['worker-bin'] ?? null, assetsDir: values['assets-dir'] ?? null,
    reposDir: values['repos-dir'] ?? null, outputJson: values['output-json'] ?? null, outputMd: values['output-md'] ?? null,
  };
}

export const percentile = (sorted, p) => sorted.length
  ? Math.round(sorted[Math.min(sorted.length - 1, Math.max(0, Math.ceil((p / 100) * sorted.length) - 1))] * 10) / 10 : 0;

export function countErrorResponses(report) {
  let n = 0;
  for (const r of Object.values(report.repos || {}))
    for (const c of Object.values(r.cases || {})) if (c.coldStatus === 0 || c.coldStatus >= 500) n++;
  for (const c of Object.values(report.concurrency || {}))
    for (const [s, count] of Object.entries(c.statusCounts || {})) if (Number(s) === 0 || Number(s) >= 500) n += Number(count);
  return n;
}

export function peakRssMb(report) {
  let peak = Math.max(Number(report.initialRssMb || 0), Number(report.finalRssMb || 0));
  for (const r of Object.values(report.repos || {}))
    for (const c of Object.values(r.cases || {})) if (typeof c.rssMb === 'number') peak = Math.max(peak, c.rssMb);
  for (const c of Object.values(report.concurrency || {}))
    if (typeof c.peakServerRssMb === 'number') peak = Math.max(peak, c.peakServerRssMb);
  return Math.round(peak * 10) / 10;
}

export function evaluateBudgets(report, overrides = {}) {
  const b = { ...DEFAULT_BUDGETS, ...overrides };
  const checks = [];
  const check = (name, actual, limit, passed) => checks.push({ name, actual, limit, passed: Boolean(passed) });
  const errors = countErrorResponses(report);
  check('http_5xx_or_transport_errors', errors, `<= ${b.maxErrorResponses}`, errors <= b.maxErrorResponses);
  const rss = peakRssMb(report);
  check('peak_server_rss_mb', rss, `<= ${b.maxPeakServerRssMb}`, rss <= b.maxPeakServerRssMb);
  const rules = [
    ['synth-many-refs', 'home_html', c => ['bytes', c.coldBytes, `<= ${b.maxManyRefsHomeBytes}`, c.coldBytes <= b.maxManyRefsHomeBytes]],
    ['synth-many-refs', 'browse_refs_search', c => ['total', c.extra?.total ?? 0, '>= 1', c.coldStatus === 200 && (c.extra?.total ?? 0) >= 1]],
    ['synth-many-files', 'browse_files_q_pkg099', c => ['total', c.extra?.total ?? 0, '>= 1', c.coldStatus === 200 && (c.extra?.total ?? 0) >= 1]],
    ['synth-deep-history', 'browse_commit_count', c => ['cold_ms', c.coldMs, `<= ${b.maxDeepHistoryCommitCountColdMs}`, c.coldMs <= b.maxDeepHistoryCommitCountColdMs]],
    ['synth-deep-history', 'history_dir_0_with_ancient', c => ['cold_ms', c.coldMs, `<= ${b.maxDeepHistoryDir0ColdMs}`, c.coldMs <= b.maxDeepHistoryDir0ColdMs]],
    ['synth-deep-history', 'home_html', c => ['warm_p50_ms', c.warmP50Ms, `<= ${b.maxDeepHistoryHomeWarmP50Ms}`, c.warmP50Ms <= b.maxDeepHistoryHomeWarmP50Ms]],
    ['synth-mega-diff', 'mega_diff_manifest_p1', c => ['cold_ms', c.coldMs, `<= ${b.maxMegaDiffManifestColdMs}`, c.coldMs <= b.maxMegaDiffManifestColdMs]],
    ['synth-mega-diff', 'mega_diff_file_lexical', c => ['cold_ms', c.coldMs, `<= ${b.maxMegaDiffLexicalColdMs}`, c.coldMs <= b.maxMegaDiffLexicalColdMs]],
    ['llvm-project', 'home_html', c => ['bytes', c.coldBytes, `<= ${b.maxLlvmHomeBytes}`, c.coldBytes <= b.maxLlvmHomeBytes]],
    ['llvm-project', 'browse_files_q_sema', c => ['total', c.extra?.total ?? 0, '>= 1', c.coldStatus === 200 && (c.extra?.total ?? 0) >= 1]],
  ];
  for (const [repo, name, fn] of rules) {
    const c = report.repos?.[repo]?.cases?.[name];
    if (!c) continue;
    const [metric, actual, limit, ok] = fn(c);
    check(`${repo}.${name}.${metric}`, actual, limit, ok);
  }
  const failures = checks.filter(c => !c.passed).map(c => `${c.name}: actual=${c.actual}, expected ${c.limit}`);
  return { ok: failures.length === 0, checks, failures };
}

const fmtMs = v => typeof v === 'number' ? `${v.toFixed(1)} ms` : '-';
const fmtKb = v => typeof v === 'number' ? `${(v / 1024).toFixed(1)} KB` : '-';
const mdTable = (cols, rows) => [
  `| ${cols.join(' | ')} |`,
  `|${cols.map(() => '---').join('|')}|`,
  ...rows.map(r => `| ${r.join(' | ')} |`),
  '',
];

export function formatMarkdownReport(primary, { baseline = null, budgetResult = null, maintenanceStats = null } = {}) {
  const out = [
    `## MoonHub Large-Repository Stress Benchmark (${primary.phase})`, '',
    `- Timestamp: \`${primary.timestamp}\` | Peak RSS: **${peakRssMb(primary)} MB** | Errors: **${countErrorResponses(primary)}**`, '',
  ];
  if (baseline) {
    const rows = [];
    for (const [rn, r] of Object.entries(primary.repos || {}))
      for (const [cn, cur] of Object.entries(r.cases || {})) {
        const prev = baseline.repos?.[rn]?.cases?.[cn];
        if (prev) rows.push([`\`${rn}\``, `\`${cn}\``, fmtMs(prev.coldMs), fmtMs(cur.coldMs), `**${cur.coldMs > 0 ? (prev.coldMs / cur.coldMs).toFixed(2) + 'x' : '-'}**`, fmtMs(cur.warmP50Ms), fmtKb(cur.coldBytes)]);
      }
    out.push('### Maintenance Comparison', '', ...mdTable(['Repo', 'Endpoint', 'Baseline Cold', 'Maintained Cold', 'Speedup', 'Warm p50', 'Size'], rows));
  }
  if (maintenanceStats && Object.keys(maintenanceStats).length) {
    out.push('### Index Maintenance Build Overhead', '', ...mdTable(['Repo', 'Time', 'Commit-Graph', 'Packed Refs'],
      Object.entries(maintenanceStats).map(([n, s]) => [`\`${n}\``, fmtMs(s.elapsedMs), s.hasCommitGraph ? 'yes' : 'no', s.hasPackedRefs ? 'yes' : 'no'])));
  }
  for (const [rn, r] of Object.entries(primary.repos || {})) {
    out.push(`#### \`${rn}\` (refs=${r.refCount}, commit-graph=${r.hasCommitGraph ? 'yes' : 'no'}, packed-refs=${r.hasPackedRefs ? 'yes' : 'no'})`, '',
      ...mdTable(['Endpoint', 'Status', 'Cold', 'Warm p50', 'Warm p95', 'Size', 'Details'],
        Object.entries(r.cases || {}).map(([cn, c]) => [`\`${cn}\``, c.coldStatus, fmtMs(c.coldMs), fmtMs(c.warmP50Ms), fmtMs(c.warmP95Ms), fmtKb(c.coldBytes), c.extra ? `\`${JSON.stringify(c.extra)}\`` : '-'])));
  }
  const conc = Object.values(primary.concurrency || {});
  if (conc.length) {
    out.push('### Mixed Concurrency Stress', '', ...mdTable(['Concurrency', 'Reqs', 'Req/s', 'p50', 'p95', 'p99', 'Max', 'Statuses', 'Peak RSS'],
      conc.map(c => [`c=${c.concurrency}`, c.requests, `**${c.rps}**`, fmtMs(c.p50), fmtMs(c.p95), fmtMs(c.p99), fmtMs(c.max), `\`${JSON.stringify(c.statusCounts)}\``, `${c.peakServerRssMb} MB`])));
  }
  if (budgetResult) {
    out.push(`### Performance Budgets (${budgetResult.ok ? 'PASS' : 'FAIL'})`, '', ...mdTable(['Check', 'Actual', 'Limit', 'Result'],
      budgetResult.checks.map(c => [`\`${c.name}\``, c.actual, c.limit, c.passed ? 'PASS' : 'FAIL'])));
  }
  return out.join('\n');
}

const git = (dir, args) => execFileSync('git', ['--git-dir', dir, ...args], { encoding: 'utf8', maxBuffer: 64 * 1024 * 1024 }).trim();
const hasCommitGraph = dir => existsSync(join(dir, 'objects/info/commit-graph')) || existsSync(join(dir, 'objects/info/commit-graphs/commit-graph-chain'));
const blobData = s => `data ${Buffer.byteLength(s, 'utf8')}\n${s}\n`;
const commitHeader = (ref, mark, ts, msg, from) =>
  `commit ${ref}\nmark :${mark}\nauthor Bench <bench@moonhub.invalid> ${ts} +0000\ncommitter Bench <bench@moonhub.invalid> ${ts} +0000\n${blobData(msg)}${from ? `from :${from}\n` : ''}`;

function maintainRepo(dir) {
  const t0 = performance.now();
  for (const args of [['commit-graph', 'write', '--reachable', '--changed-paths', '--split'], ['pack-refs', '--all']])
    execFileSync('git', ['--git-dir', dir, '-c', 'core.hooksPath=/dev/null', '-c', 'gc.auto=0', ...args], { stdio: 'ignore' });
  return { elapsedMs: Math.round((performance.now() - t0) * 10) / 10, hasCommitGraph: hasCommitGraph(dir), hasPackedRefs: existsSync(join(dir, 'packed-refs')) };
}

function fastImport(benchDir, name, build) {
  const dir = join(benchDir, `${name}.git`);
  rmSync(dir, { recursive: true, force: true });
  execFileSync('git', ['init', '--bare', '--initial-branch=master', '--quiet', dir]);
  const t0 = performance.now();
  const proc = spawnSync('git', ['--git-dir', dir, 'fast-import', '--quiet'], { input: build(), maxBuffer: 512 * 1024 * 1024, stdio: ['pipe', 'inherit', 'inherit'] });
  if (proc.status !== 0) throw new Error(`fast-import failed for ${name}: ${proc.status}`);
  execFileSync('git', ['--git-dir', dir, 'repack', '-adq']);
  for (const p of ['objects/info/commit-graph', 'objects/info/commit-graphs', 'objects/pack/multi-pack-index']) rmSync(join(dir, p), { recursive: true, force: true });
  console.log(`Generated ${dir} in ${Math.round(performance.now() - t0)}ms`);
  return { name, src: dir, defaultBranch: 'master', synthetic: true };
}

function generateSyntheticRepos(benchDir) {
  const t = 1700000000;
  return [
    fastImport(benchDir, 'synth-wide-dir', () => {
      const out = [commitHeader('refs/heads/master', 1, t, 'Initial 5,000-file root'), `M 100644 inline README.md\n${blobData('# Wide Dir\n')}`];
      for (let i = 0; i < 4999; i++) out.push(`M 100644 inline entry-${String(i).padStart(4, '0')}.txt\n${blobData(`line ${i}\n`)}`);
      for (let c = 2; c <= 20; c++) {
        out.push(commitHeader('refs/heads/master', c, t + c * 60, `Touch batch ${c}`, c - 1));
        for (let k = 0; k < 25; k++) {
          const idx = (c * 137 + k * 17) % 4999;
          out.push(`M 100644 inline entry-${String(idx).padStart(4, '0')}.txt\n${blobData(`c${c} ${idx}\n`)}`);
        }
      }
      return out.join('') + 'done\n';
    }),
    fastImport(benchDir, 'synth-many-files', () => {
      const out = [];
      for (let b = 1; b <= 20; b++) out.push(`blob\nmark :${b}\n${blobData(`pub fn f${b}(x : Int) -> Int { x + ${b} }\n`)}`);
      out.push(commitHeader('refs/heads/master', 100, t, 'Initial 100,000-file repo'), `M 100644 inline README.md\n${blobData('# 100k Files\n')}`);
      for (let p = 0, n = 0; p < 100; p++)
        for (let m = 0; m < 10; m++)
          for (let f = 0; f < 100; f++, n++)
            out.push(`M 100644 :${(n % 20) + 1} pkg-${String(p).padStart(3, '0')}/mod-${String(m).padStart(2, '0')}/file-${String(f).padStart(3, '0')}.mbt\n`);
      return out.join('') + 'done\n';
    }),
    fastImport(benchDir, 'synth-deep-history', () => {
      const out = [commitHeader('refs/heads/master', 1, 1650000000, 'Initial ancient commit'),
        `M 100644 inline README.md\n${blobData('# Deep History\n')}`, `M 100644 inline ANCIENT_LICENSE.txt\n${blobData('Untouched.\n')}`];
      for (let d = 0; d < 10; d++) {
        out.push(`M 100644 inline dir-${d}/ancient.txt\n${blobData(`ancient ${d}\n`)}`);
        for (let f = 0; f < 10; f++) out.push(`M 100644 inline dir-${d}/file-${f}.txt\n${blobData(`v0\n`)}`);
      }
      for (let c = 2; c <= 50000; c++) {
        const d = c % 10, f = (c >> 4) % 10;
        out.push(commitHeader('refs/heads/master', c, 1650000000 + c * 10, `Commit #${c}`, c - 1),
          `M 100644 inline dir-${d}/file-${f}.txt\n${blobData(`v${c}\n`)}`);
      }
      return out.join('') + 'done\n';
    }),
    fastImport(benchDir, 'synth-many-refs', () => {
      const out = [commitHeader('refs/heads/master', 1, t, 'Initial 3,200-ref fixture'),
        `M 100644 inline README.md\n${blobData('# Many Refs\n')}`, `M 100644 inline src/main.mbt\n${blobData('fn main { println("v1") }\n')}`];
      for (let c = 2; c <= 200; c++)
        out.push(commitHeader('refs/heads/master', c, t + c * 60, `Release prep ${c}`, c - 1),
          `M 100644 inline src/main.mbt\n${blobData(`fn main { println("v${c}") }\n`)}`);
      for (let b = 1; b <= 200; b++) out.push(`reset refs/heads/feature/team-${String(b % 20).padStart(2, '0')}/topic-${String(b).padStart(3, '0')}\nfrom :${(b % 200) + 1}\n`);
      for (let k = 1; k <= 3000; k++) out.push(`reset refs/tags/releases/v${Math.floor(k / 100)}.${Math.floor((k % 100) / 10)}.${k % 10}-rc${k}\nfrom :${(k % 200) + 1}\n`);
      return out.join('') + 'done\n';
    }),
    fastImport(benchDir, 'synth-mega-diff', () => {
      const big = mod => Array.from({ length: 10000 }, (_, i) => `fn line_${i}() -> Int { ${mod && i % 250 === 0 ? i + 1 : i} }`).join('\n') + '\n';
      const emitFiles = (out, updated) => {
        for (let i = 0; i < 1500; i++) {
          const sub = `group-${String(Math.floor(i / 50)).padStart(2, '0')}`, ext = i < 1000 ? 'mbt' : 'txt';
          const body = ext === 'mbt'
            ? (updated ? `pub fn f_${i}(n : Int, s : Int) -> Int { (${i + 1} + n) * s }\n` : `pub fn f_${i}(n : Int) -> Int { ${i} + n }\n`)
            : (updated ? `Doc ${i}\nUpdated 1\nAdded\n` : `Doc ${i}\nLine 1\n`);
          out.push(`M 100644 inline src/${sub}/item_${String(i).padStart(4, '0')}.${ext}\n${blobData(body)}`);
        }
      };
      const out = [commitHeader('refs/heads/master', 1, t, 'Mega diff base'), `M 100644 inline README.md\n${blobData('# Mega Diff\n')}`, `M 100644 inline src/large_module.mbt\n${blobData(big(false))}`];
      emitFiles(out, false);
      out.push(commitHeader('refs/heads/mega-pr', 2, t + 120, 'Mega refactor: 1,500 files + 10k-line module', 1), `M 100644 inline src/large_module.mbt\n${blobData(big(true))}`);
      emitFiles(out, true);
      return out.join('') + 'done\n';
    }),
  ];
}

function getRssMb(pid) {
  try {
    const out = execFileSync('ps', ['-o', 'rss=', '-p', String(pid)], { encoding: 'utf8' }).trim();
    return out ? Math.round((Number(out) / 1024) * 10) / 10 : 0;
  } catch { return 0; }
}

async function measureReq(baseUrl, path, { headers = {}, timeoutMs = 30000 } = {}) {
  const t0 = performance.now();
  try {
    const res = await fetch(baseUrl + path, { headers, redirect: 'follow', signal: AbortSignal.timeout(timeoutMs) });
    const buf = Buffer.from(await res.arrayBuffer());
    return { ok: res.ok, status: res.status, ms: Math.round((performance.now() - t0) * 10) / 10, bytes: buf.length, text: buf.subarray(0, 512 * 1024).toString('utf8') };
  } catch (err) {
    return { ok: false, status: 0, ms: Math.round((performance.now() - t0) * 10) / 10, bytes: 0, error: String(err), text: '' };
  }
}

async function measureConcurrency(baseUrl, urls, concurrency, durationMs, pid) {
  const latencies = [], statusCounts = {};
  let peakServerRssMb = getRssMb(pid), counter = 0;
  const endAt = performance.now() + durationMs;
  const timer = setInterval(() => { peakServerRssMb = Math.max(peakServerRssMb, getRssMb(pid)); }, 250);
  const t0 = performance.now();
  await Promise.all(Array.from({ length: concurrency }, async () => {
    while (performance.now() < endAt) {
      const target = urls[counter++ % urls.length];
      const r = await measureReq(baseUrl, target.path, { headers: target.headers, timeoutMs: 15000 });
      latencies.push(r.ms);
      statusCounts[r.status] = (statusCounts[r.status] ?? 0) + 1;
    }
  }));
  clearInterval(timer);
  latencies.sort((a, b) => a - b);
  return {
    concurrency, requests: latencies.length, rps: Math.round((latencies.length / ((performance.now() - t0) / 1000)) * 10) / 10,
    p50: percentile(latencies, 50), p95: percentile(latencies, 95), p99: percentile(latencies, 99), max: percentile(latencies, 100),
    statusCounts, peakServerRssMb,
  };
}

async function pickFreePort() {
  return new Promise((res, rej) => {
    const s = createServer(); s.unref(); s.on('error', rej);
    s.listen(0, '127.0.0.1', () => { const p = s.address().port; s.close(() => res(p)); });
  });
}

export function resolveBenchBins(opts, { needCli = false } = {}) {
  const pick = (explicit, sub, label) => {
    const p = explicit ? resolve(explicit) : ['release', 'debug'].map(m => join(root, `_build/native/${m}/build/${sub}`)).find(existsSync) ?? join(root, `_build/native/release/build/${sub}`);
    if (!existsSync(p)) throw new Error(`Build ${label} first (${p})`);
    return p;
  };
  return {
    serverBin: pick(opts.serverBin, 'hackwaly/moonhub_server/moonhub_server.exe', 'moonhub_server.exe'),
    workerBin: pick(opts.workerBin, 'hackwaly/moonhub_server/cmd/moonhub-diff-worker/moonhub-diff-worker.exe', 'moonhub-diff-worker.exe'),
    cliBin: needCli ? pick(opts.cliBin, 'hackwaly/moonhub/cmd/moonhub/moonhub.exe', 'moonhub.exe') : null,
    assetsDir: resolve(opts.assetsDir ?? join(root, 'assets')),
  };
}

export async function startBenchServer({ reposMount, repoDefs, serverBin, workerBin, assetsDir, port = 0, maintenanceEnabled = true, workDir, seedMegaPr = false, org = null }) {
  port = port || await pickFreePort();
  const database = createTestDatabase();
  migrateTestDatabase(serverBin, database);
  const server = spawn(serverBin, [reposMount, '--assets', assetsDir, '--host', '127.0.0.1', '--port', String(port), '--root-user', 'bench-root', '--root-password', 'bench-test-password'], {
    cwd: workDir, stdio: ['ignore', 'ignore', 'pipe'],
    env: { ...process.env, MOONHUB_DIFF_WORKER: workerBin, MOONHUB_POSTGRES_CONFIG: database, MOONHUB_GIT_HTTPS_ORIGIN: 'https://git.bench.invalid', MOONHUB_REPOSITORY_MAINTENANCE: maintenanceEnabled ? 'true' : 'false' },
  });
  const logs = [];
  server.stderr.on('data', d => { if (logs.length < 100) logs.push(d.toString('utf8')); });
  const stop = async () => { if (server.exitCode === null) { server.kill('SIGTERM'); await delay(300); } };
  try {
    const baseUrl = `http://127.0.0.1:${port}`;
    let ready = false;
    for (let i = 0; i < 200 && !ready; i++) {
      try { const r = await fetch(`${baseUrl}/-/login`); await r.body?.cancel(); ready = r.ok; } catch {}
      if (!ready) await delay(100);
    }
    if (!ready) throw new Error(`Server failed to start:\n${logs.join('')}`);
    const db = new PostgresFixture(database);
    const { password_hash } = db.query('SELECT password_hash FROM invitation WHERE kind = $1', ['root']).rows[0];
    let teamId = 1, loginName = 'bench', orgUsers = [], token = null;
    const mintToken = id => {
      const t = 'mh_' + randomBytes(32).toString('hex');
      db.query("INSERT INTO access_token (user_id, name, token_hash, permission, permission_set, expires_at) VALUES ($1, 'bench', $2, 'read', 'read,write,execute,merge,git:write', '2099-01-01 00:00:00')", [id, createHash('sha256').update(t).digest('hex')]);
      return t;
    };
    if (org) {
      const orgId = Number(db.query("INSERT INTO organization (name_key, display_name) VALUES ($1, $2) RETURNING id", [org.nameKey, org.displayName]).rows[0].id);
      teamId = Number(db.query("INSERT INTO namespace (name_key, kind, organization_id) VALUES ($1, 'organization', $2) RETURNING id", [org.nameKey, orgId]).rows[0].id);
      for (const m of org.members) {
        const id = Number(db.query('INSERT INTO "user" (name_key, display_name, email, password_hash, is_site_admin) VALUES ($1, $2, $3, $4, FALSE) RETURNING id', [m.nameKey, m.displayName, m.email ?? `${m.nameKey}@team.bench.invalid`, password_hash]).rows[0].id);
        db.query('INSERT INTO organization_member (organization_id, user_id, role) VALUES ($1, $2, $3)', [orgId, id, m.role]);
        orgUsers.push({ id, nameKey: m.nameKey, displayName: m.displayName, role: m.role, token: mintToken(id) });
      }
      loginName = (orgUsers.find(u => u.role === 'owner') ?? orgUsers[0]).nameKey;
    } else {
      db.query('INSERT INTO "user" (name_key, display_name, password_hash, is_site_admin) VALUES ($1, $2, $3, TRUE)', ['bench', 'Bench', password_hash]);
      db.query("INSERT INTO namespace (name_key, kind, user_id) VALUES ('bench', 'user', 1)");
      token = mintToken(1);
    }
    const repoIds = {};
    for (const r of repoDefs)
      repoIds[r.name] = Number(db.query("INSERT INTO repository (namespace_id, name, visibility, default_branch) VALUES ($1, $2, 'public', $3) RETURNING id", [teamId, r.name, r.defaultBranch]).rows[0].id);
    if (seedMegaPr && repoIds['synth-mega-diff'])
      db.query("INSERT INTO merge_request (repository_id, number, author_id, title, source_branch, target_branch, draft) VALUES ($1, 1, 1, 'Mega 1500-file refactor', 'mega-pr', 'master', FALSE)", [repoIds['synth-mega-diff']]);
    db.close();

    const loginPage = await fetch(`${baseUrl}/-/login`);
    const csrf = (await loginPage.text()).match(/name="csrf_token"[^>]*value="([^"]+)"/)?.[1];
    const preCookie = (loginPage.headers.getSetCookie?.() ?? []).map(c => c.split(';')[0]).join('; ');
    const loginPost = await fetch(`${baseUrl}/-/login`, {
      method: 'POST', redirect: 'manual',
      headers: { 'Content-Type': 'application/x-www-form-urlencoded', ...(preCookie ? { Cookie: preCookie } : {}) },
      body: new URLSearchParams({ ...(csrf ? { csrf_token: csrf } : {}), name_key: loginName, password: 'bench-test-password' }),
    });
    const cookie = (loginPost.headers.getSetCookie?.() ?? []).map(c => c.split(';')[0]).join('; ');
    return { server, baseUrl, repoIds, teamId, token, users: orgUsers, cookie, authHeaders: { Cookie: cookie }, spaHeaders: { Accept: 'application/vnd.moonhub.page+json', Cookie: cookie }, stop };
  } catch (err) {
    await stop();
    throw err;
  }
}

async function runPhase({ phase, reposMount, repoDefs, serverBin, workerBin, assetsDir, opts, maintenanceEnabled }) {
  const workDir = realpathSync(mkdtempSync(join(tmpdir(), `moonhub-stress-run-${phase}-`)));
  let ctx;
  try {
    ctx = await startBenchServer({ reposMount, repoDefs, serverBin, workerBin, assetsDir, port: opts.port, maintenanceEnabled, workDir, seedMegaPr: true });
    const { server, baseUrl, repoIds, authHeaders, spaHeaders } = ctx;
    const results = { phase, timestamp: new Date().toISOString(), initialRssMb: getRssMb(server.pid), repos: {}, concurrency: {} };

    for (const repo of repoDefs) {
      const id = repoIds[repo.name], headSha = git(repo.src, ['rev-parse', repo.defaultBranch]);
      const base = `/bench/${repo.name}`, browse = `${base}/-/browse/${headSha}`;
      const stats = {
        repoId: id, defaultBranch: repo.defaultBranch, headSha, cases: {},
        refCount: git(repo.src, ['for-each-ref', '--format=x']).split('\n').filter(Boolean).length,
        hasCommitGraph: hasCommitGraph(repo.src), hasPackedRefs: existsSync(join(repo.src, 'packed-refs')),
      };
      const runCase = async (label, path, { headers = authHeaders, parseJson = false } = {}) => {
        const cold = await measureReq(baseUrl, path, { headers });
        const samples = [];
        for (let i = 0; i < opts.warmRuns; i++) samples.push((await measureReq(baseUrl, path, { headers })).ms);
        samples.sort((a, b) => a - b);
        let extra;
        if (parseJson && cold.ok) {
          try {
            const p = JSON.parse(cold.text);
            if ('total' in p && 'truncated' in p) extra = { total: p.total, truncated: p.truncated, returned: p.files?.length };
            else if ('refs' in p && 'total' in p) extra = { total: p.total, returned: p.refs.length, hasNext: p.has_next };
            else if ('count' in p) extra = { count: p.count };
            else if ('rows' in p) extra = { rows: p.rows.length, found: p.rows.filter(r => r.status === 'found').length };
            else if ('manifest' in p) extra = { filesOnPage: p.manifest.files?.length, page: p.manifest.page };
          } catch {}
        }
        stats.cases[label] = { path, coldStatus: cold.status, coldMs: cold.ms, coldBytes: cold.bytes, warmP50Ms: percentile(samples, 50), warmP95Ms: percentile(samples, 95), rssMb: getRssMb(server.pid), ...(extra ? { extra } : {}) };
        return cold;
      };
      await runCase('home_html', base);
      await runCase('home_spa_json', base, { headers: spaHeaders });
      await runCase('browse_commit_count', `${browse}/count?repo_id=${id}`, { parseJson: true });
      const rootCount = git(repo.src, ['ls-tree', '--name-only', headSha]).split('\n').filter(Boolean).length;
      if (rootCount) await runCase('browse_root_history_batch', `${browse}/history?repo_id=${id}&dir=&${Array.from({ length: Math.min(64, rootCount) }, (_, i) => `row=${i}`).join('&')}`, { parseJson: true });
      await runCase('browse_files_empty_q', `${browse}/files?repo_id=${id}&q=`, { parseJson: true });
      await runCase('commits_list', `${base}/commits`);
      await runCase('git_http_info_refs', `${base}.git/info/refs?service=git-upload-pack`);

      if (repo.name === 'synth-wide-dir') {
        await runCase('browse_files_q_4990', `${browse}/files?repo_id=${id}&q=4990`, { parseJson: true });
      } else if (repo.name === 'synth-many-files') {
        await runCase('tree_pkg_050_mod_05', `${base}/tree/master/pkg-050/mod-05`);
        await runCase('browse_files_q_pkg099', `${browse}/files?repo_id=${id}&q=pkg-099`, { parseJson: true });
      } else if (repo.name === 'synth-deep-history') {
        await runCase('tree_dir_0', `${base}/tree/master/dir-0`);
        await runCase('history_dir_0_with_ancient', `${browse}/history?repo_id=${id}&dir=dir-0&${Array.from({ length: 11 }, (_, i) => `row=${i}`).join('&')}`, { parseJson: true });
        await runCase('commit_detail_ancient', `${base}/commit/${git(repo.src, ['rev-list', '--max-parents=0', headSha]).split('\n')[0]}`);
      } else if (repo.name === 'synth-many-refs') {
        await runCase('browse_refs_page1', `${base}/-/browse/refs?page=1`, { parseJson: true });
        await runCase('browse_refs_search', `${base}/-/browse/refs?q=topic-19&path=src`, { parseJson: true });
      } else if (repo.name === 'synth-mega-diff') {
        const megaSha = git(repo.src, ['rev-parse', 'mega-pr']);
        const mRes = await runCase('mega_diff_manifest_p1', `${base}/commit/${megaSha}/diff/files?page=1`, { parseJson: true });
        const f = mRes.ok ? (JSON.parse(mRes.text).manifest.files.find(x => x.new_path.includes('large_module')) ?? JSON.parse(mRes.text).manifest.files[0]) : null;
        if (f) await runCase('mega_diff_file_lexical', `${base}/commit/${megaSha}/diff?file_id=${f.id}&mode=lexical`);
        await runCase('mega_pr_changes_tab', `${base}/merge-requests/1?tab=changes`);
      } else if (repo.name === 'llvm-project') {
        await runCase('browse_refs_page1', `${base}/-/browse/refs?page=1`, { parseJson: true });
        await runCase('browse_refs_search', `${base}/-/browse/refs?q=llvmorg-20`, { parseJson: true });
        for (const sub of ['llvm', 'llvm/lib/Target', 'clang/lib/Sema', 'clang/test']) {
          const n = git(repo.src, ['ls-tree', '--name-only', `${headSha}:${sub}`]).split('\n').filter(Boolean).length;
          await runCase(`history_${sub.replaceAll('/', '_')}_64rows`, `${browse}/history?repo_id=${id}&dir=${encodeURIComponent(sub)}&${Array.from({ length: Math.min(64, n) }, (_, i) => `row=${i}`).join('&')}`, { parseJson: true });
        }
        await runCase('browse_files_q_sema', `${browse}/files?repo_id=${id}&q=SemaExpr`, { parseJson: true });
        await runCase('blob_readme', `${base}/blob/${repo.defaultBranch}/README.md`);
      }
      results.repos[repo.name] = stats;
    }

    const targets = repoDefs.flatMap(r => [
      { path: `/bench/${r.name}`, headers: authHeaders },
      { path: `/bench/${r.name}`, headers: spaHeaders },
      { path: `/bench/${r.name}/-/browse/${results.repos[r.name].headSha}/count?repo_id=${repoIds[r.name]}`, headers: authHeaders },
    ]);
    for (const c of opts.concurrency) results.concurrency[`c${c}`] = await measureConcurrency(baseUrl, targets, c, opts.durationMs, server.pid);
    results.finalRssMb = getRssMb(server.pid);
    return results;
  } finally {
    await ctx?.stop();
    rmSync(workDir, { recursive: true, force: true });
  }
}

async function main() {
  const opts = parseCliArgs(process.argv.slice(2));
  if (opts.help) return console.log('Usage: node scripts/stress-bench.mjs [--synthetic] [--repo <name>=<path>] [--compare-maintenance] [--assert-budgets] [--concurrency 8,16] [--duration-ms 8000] [--repos-dir <dir>] [--output-json <file>] [--output-md <file>]');
  if (!process.env.MOONHUB_TEST_POSTGRES_CONFIG) throw new Error('Set MOONHUB_TEST_POSTGRES_CONFIG (see scripts/start-test-postgres.sh)');
  const { serverBin, workerBin, assetsDir } = resolveBenchBins(opts);
  const ownTemp = !opts.reposDir;
  const reposMount = opts.reposDir ? (mkdirSync(resolve(opts.reposDir), { recursive: true }), realpathSync(resolve(opts.reposDir))) : realpathSync(mkdtempSync(join(tmpdir(), 'moonhub-stress-repos-')));
  const benchDir = join(reposMount, 'bench');
  mkdirSync(benchDir, { recursive: true });
  try {
    const repoDefs = opts.synthetic ? generateSyntheticRepos(benchDir) : [];
    for (const ext of opts.repos) {
      const realSrc = realpathSync(resolve(ext.path)), target = join(benchDir, `${ext.name}.git`);
      if (realSrc !== target) { rmSync(target, { recursive: true, force: true }); execFileSync('git', ['clone', '--mirror', '--quiet', realSrc, target], { stdio: 'inherit' }); }
      repoDefs.push({ name: ext.name, src: target, defaultBranch: git(target, ['symbolic-ref', '--short', 'HEAD']) || 'main', synthetic: false });
    }
    const common = { reposMount, repoDefs, serverBin, workerBin, assetsDir, opts };
    let baseline = null;
    const maintenanceStats = {};
    if (opts.compareMaintenance) baseline = await runPhase({ ...common, phase: 'baseline', maintenanceEnabled: false });
    for (const r of repoDefs) if (opts.compareMaintenance || r.synthetic || !hasCommitGraph(r.src)) maintenanceStats[r.name] = maintainRepo(r.src);
    const primary = await runPhase({ ...common, phase: 'maintained', maintenanceEnabled: true });
    const budgetResult = evaluateBudgets(primary);
    const md = formatMarkdownReport(primary, { baseline, budgetResult, maintenanceStats });
    if (opts.outputJson) writeFileSync(resolve(opts.outputJson), JSON.stringify({ ...(baseline ? { baseline } : {}), maintained: primary, maintenanceStats, budgets: budgetResult }, null, 2));
    if (opts.outputMd) writeFileSync(resolve(opts.outputMd), md + '\n');
    console.log('\n' + md);
    if (opts.assertBudgets && !budgetResult.ok) { console.error('Budget failures:\n  - ' + budgetResult.failures.join('\n  - ')); process.exitCode = 1; }
  } finally {
    if (ownTemp) rmSync(reposMount, { recursive: true, force: true });
  }
}

export { blobData, commitHeader, fastImport, fmtMs, getRssMb, git, maintainRepo, mdTable, measureReq };

if (process.argv[1] && realpathSync(process.argv[1]) === realpathSync(fileURLToPath(import.meta.url))) await main();
