#!/usr/bin/env node
import { execFileSync, spawn } from 'node:child_process';
import { existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { basename, join, resolve } from 'node:path';
import { setTimeout as delay } from 'node:timers/promises';
import { fileURLToPath } from 'node:url';
import { parseArgs } from 'node:util';
import {
  blobData, commitHeader, fastImport, fmtMs, getRssMb, git, maintainRepo,
  mdTable, measureReq, percentile, posInt, resolveBenchBins, startBenchServer,
} from './stress-bench.mjs';

const r1 = v => Math.round(v * 10) / 10;

export const DEFAULT_REPLAY_BUDGETS = Object.freeze({
  maxFailedCommits: 0, maxBgReadErrors: 0, maxPeakServerRssMb: 384,
  maxMrCreateP95Ms: 800, maxMrMergeWaitP95Ms: 900,
});

export function parseReplayArgs(argv) {
  const opt = (d) => ({ type: 'string', ...(d !== undefined ? { default: d } : {}) });
  const { values: v } = parseArgs({
    args: argv, strict: true, allowPositionals: false,
    options: {
      help: { type: 'boolean', short: 'h', default: false }, synthetic: { type: 'boolean', default: false },
      'assert-budgets': { type: 'boolean', default: false },
      repo: opt(), commits: opt('20'), mode: opt('pr'), driver: opt('cli'), 'bg-readers': opt('4'),
      'comment-every': opt('5'), maintenance: opt('true'), 'work-dir': opt(), 'server-bin': opt(),
      'worker-bin': opt(), 'cli-bin': opt(), 'assets-dir': opt(), 'output-json': opt(), 'output-md': opt(),
    },
  });
  if (!['pr', 'push'].includes(v.mode)) throw new Error(`--mode must be pr or push, got: ${v.mode}`);
  if (!['cli', 'api', 'mixed'].includes(v.driver)) throw new Error(`--driver must be cli, api, or mixed, got: ${v.driver}`);
  if (!['true', 'false'].includes(v.maintenance)) throw new Error(`--maintenance must be true or false, got: ${v.maintenance}`);
  return {
    help: v.help, repo: v.repo ? resolve(v.repo) : null, synthetic: v.synthetic || !v.repo,
    assertBudgets: v['assert-budgets'], commits: posInt('--commits', v.commits), mode: v.mode, driver: v.driver,
    bgReaders: posInt('--bg-readers', v['bg-readers'], true), commentEvery: posInt('--comment-every', v['comment-every'], true),
    maintenance: v.maintenance === 'true', workDir: v['work-dir'] ? resolve(v['work-dir']) : null,
    serverBin: v['server-bin'] ?? null, workerBin: v['worker-bin'] ?? null, cliBin: v['cli-bin'] ?? null,
    assetsDir: v['assets-dir'] ?? null, outputJson: v['output-json'] ?? null, outputMd: v['output-md'] ?? null,
  };
}

export const sanitizeText = (text, maxLen, fallback = '') => {
  const s = String(text ?? '').replace(/[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]/g, ' ').trim();
  return s ? s.slice(0, maxLen) : fallback;
};

export function summarizeSamples(samples) {
  if (!samples.length) return { count: 0, p50: 0, p95: 0, max: 0, avg: 0 };
  const s = [...samples].sort((a, b) => a - b);
  return { count: s.length, p50: percentile(s, 50), p95: percentile(s, 95), max: percentile(s, 100), avg: r1(s.reduce((a, b) => a + b, 0) / s.length) };
}

export function evaluateReplayBudgets(report, overrides = {}) {
  const b = { ...DEFAULT_REPLAY_BUDGETS, ...overrides }, checks = [];
  const check = (name, actual, limit, passed) => checks.push({ name, actual, limit, passed: Boolean(passed) });
  const bgErrs = Object.entries(report.bgRead?.statusCounts || {}).reduce((n, [s, c]) => n + (Number(s) === 0 || Number(s) >= 500 ? Number(c) : 0), 0);
  check('failed_commits', report.failed ?? 0, `<= ${b.maxFailedCommits}`, (report.failed ?? 0) <= b.maxFailedCommits);
  check('bg_read_errors', bgErrs, `<= ${b.maxBgReadErrors}`, bgErrs <= b.maxBgReadErrors);
  check('peak_server_rss_mb', report.rss?.peakMb ?? 0, `<= ${b.maxPeakServerRssMb}`, (report.rss?.peakMb ?? 0) <= b.maxPeakServerRssMb);
  if (report.stages?.mr_create?.count > 0)
    check('mr_create.p95_ms', report.stages.mr_create.p95, `<= ${b.maxMrCreateP95Ms}`, report.stages.mr_create.p95 <= b.maxMrCreateP95Ms);
  if (report.stages?.mr_merge_wait?.count > 0)
    check('mr_merge_wait.p95_ms', report.stages.mr_merge_wait.p95, `<= ${b.maxMrMergeWaitP95Ms}`, report.stages.mr_merge_wait.p95 <= b.maxMrMergeWaitP95Ms);
  const failures = checks.filter(c => !c.passed).map(c => `${c.name}: actual=${c.actual}, expected ${c.limit}`);
  return { ok: failures.length === 0, checks, failures };
}

export function formatReplayMarkdown(r, budgetResult = null) {
  const out = [
    `## MoonHub Commit / PR / CLI Replay Stress Report (${r.repoName})`, '',
    `- Mode: \`${r.mode}\` | Driver: \`${r.driver}\` | Commits: **${r.replayed}/${r.planned}** (failed: **${r.failed}**) | Total: **${(r.totalMs / 1000).toFixed(1)}s**`,
    `- Maintenance: \`${r.maintenance}\` | Bg readers: \`${r.bgReaders}\` | Server RSS: **${r.rss.initialMb} -> peak ${r.rss.peakMb} -> final ${r.rss.finalMb} MB**`,
    `- Git storage: packs \`${r.gitBefore.packs} -> ${r.gitAfter.packs}\`, loose \`${r.gitBefore.loose} -> ${r.gitAfter.loose}\`, commit-graph layers \`${r.gitBefore.graphLayers} -> ${r.gitAfter.graphLayers}\``, '',
    '### Per-Stage Latency', '',
    ...mdTable(['Stage', 'Count', 'p50', 'p95', 'Max', 'Avg'],
      Object.entries(r.stages).filter(([, s]) => s.count).map(([k, s]) => [`\`${k}\``, s.count, fmtMs(s.p50), fmtMs(s.p95), fmtMs(s.max), fmtMs(s.avg)])),
  ];
  if (r.driverBreakdown && Object.keys(r.driverBreakdown).length > 1)
    out.push('### CLI vs API Driver Comparison (p50)', '', ...mdTable(['Driver', 'Commits', 'Create', 'Diff Manifest', 'Diff File', 'View', 'Merge Submit', 'Merge Wait'],
      Object.entries(r.driverBreakdown).map(([d, b]) => [`\`${d}\``, b.count, fmtMs(b.createP50), fmtMs(b.diffManifestP50), fmtMs(b.diffFileP50), fmtMs(b.viewP50), fmtMs(b.mergeSubmitP50), fmtMs(b.mergeWaitP50)])));
  if (r.bgRead?.requests > 0) {
    const b = r.bgRead;
    out.push('### Concurrent Background Read Traffic During Replay', '', ...mdTable(['Readers', 'Requests', 'Req/s', 'p50', 'p95', 'p99', 'Max', 'Statuses'],
      [[r.bgReaders, b.requests, `**${b.rps}**`, fmtMs(b.p50), fmtMs(b.p95), fmtMs(b.p99), fmtMs(b.max), `\`${JSON.stringify(b.statusCounts)}\``]]));
  }
  const slowest = [...r.commits].sort((a, b) => b.totalMs - a.totalMs).slice(0, 5);
  if (slowest.length)
    out.push('### Top 5 Slowest Replayed Commits', '', ...mdTable(['#', 'Driver', 'SHA', 'Files', 'Push', 'Create', 'Diff (Manifest/File)', 'Merge Wait', 'Total', 'Subject'],
      slowest.map(c => [c.index, `\`${c.driver}\``, `\`${c.sha.slice(0, 10)}\``, c.filesChanged, fmtMs(c.pushMs), fmtMs(c.createMs),
        c.diffManifestMs != null ? `${fmtMs(c.diffManifestMs)} / ${fmtMs(c.diffFileMs)}` : '-', fmtMs(c.mergeWaitMs),
        `**${fmtMs(c.totalMs)}**`, c.subject.replace(/\|/g, '\\|').slice(0, 60)])));
  if (budgetResult)
    out.push(`### Replay Performance Budgets (${budgetResult.ok ? 'PASS' : 'FAIL'})`, '', ...mdTable(['Check', 'Actual', 'Limit', 'Result'],
      budgetResult.checks.map(c => [`\`${c.name}\``, c.actual, c.limit, c.passed ? 'PASS' : 'FAIL'])));
  if (r.errors.length) out.push('### Errors', '', ...r.errors.slice(0, 10).map(e => `- ${e}`), '');
  return out.join('\n');
}

function gitStorageStats(dir) {
  const out = git(dir, ['count-objects', '-v']);
  const num = k => Number(out.match(new RegExp(`^${k}:\\s*(\\d+)`, 'm'))?.[1] ?? 0);
  const chain = join(dir, 'objects/info/commit-graphs/commit-graph-chain');
  return {
    packs: num('packs'), loose: num('count'),
    graphLayers: existsSync(chain) ? readFileSync(chain, 'utf8').trim().split('\n').filter(Boolean).length : (existsSync(join(dir, 'objects/info/commit-graph')) ? 1 : 0),
  };
}

function spawnAsync(cmd, args, { cwd, env, timeoutMs = 120000 } = {}) {
  return new Promise((res, rej) => {
    const child = spawn(cmd, args, { cwd, env, stdio: ['ignore', 'pipe', 'pipe'] }), out = [], err = [];
    const timer = setTimeout(() => { child.kill('SIGKILL'); rej(new Error(`${cmd} timed out after ${timeoutMs}ms`)); }, timeoutMs);
    child.stdout.on('data', d => out.push(d));
    child.stderr.on('data', d => err.push(d));
    child.on('error', e => { clearTimeout(timer); rej(e); });
    child.on('close', code => { clearTimeout(timer); res({ status: code ?? 1, stdout: Buffer.concat(out).toString('utf8'), stderr: Buffer.concat(err).toString('utf8') }); });
  });
}

function selectReplayWindow(sourceDir, requestedCommits) {
  const defaultBranch = git(sourceDir, ['symbolic-ref', '--short', 'HEAD']) || 'main';
  const revList = git(sourceDir, ['rev-list', '--first-parent', '-n', String(requestedCommits + 1), git(sourceDir, ['rev-parse', defaultBranch])]).split('\n').filter(Boolean);
  if (revList.length < 2) throw new Error(`Source repo needs at least 2 commits on ${defaultBranch}`);
  const commits = revList.slice(0, -1).reverse().map((sha, i) => {
    const [rawSubj, rawBody = ''] = git(sourceDir, ['show', '-s', '--format=%s%x00%b', sha]).split('\0');
    return {
      index: i + 1, sha, subject: sanitizeText(rawSubj, 160, `Replay commit ${sha.slice(0, 12)}`),
      body: sanitizeText(rawBody, 4000, `Replayed from ${sha}`),
      filesChanged: git(sourceDir, ['diff-tree', '--no-commit-id', '--name-only', '-r', '-m', '--first-parent', sha]).split('\n').filter(Boolean).length,
    };
  });
  return { defaultBranch, baseSha: revList[revList.length - 1], commits };
}

async function createToken(baseUrl, cookie, name, permissions) {
  const page = await (await fetch(`${baseUrl}/-/settings/tokens`, { headers: { Cookie: cookie } })).text();
  const csrf = page.match(/name="csrf_token"[^>]*value="([^"]+)"/)?.[1];
  if (!csrf) throw new Error('Failed to read CSRF token from /-/settings/tokens');
  const form = new URLSearchParams({ csrf_token: csrf, name, days: '1', ...Object.fromEntries(permissions.map(p => ['permission_' + p.replace(':', '_'), 'on'])) });
  const res = await fetch(`${baseUrl}/-/settings/tokens`, { method: 'POST', redirect: 'manual', headers: { Cookie: cookie, 'Content-Type': 'application/x-www-form-urlencoded' }, body: form });
  const token = (await res.text()).match(/value="(mh_[a-f0-9]{64})"/)?.[1];
  if (!token) throw new Error(`Token creation failed (${res.status}) for ${name}`);
  return token;
}

async function main() {
  const opts = parseReplayArgs(process.argv.slice(2));
  if (opts.help) return console.log('Usage: node scripts/stress-replay.mjs [--repo <bare.git> | --synthetic] [--commits 20] [--mode pr|push] [--driver cli|api|mixed] [--bg-readers 4] [--maintenance true|false] [--work-dir <dir>] [--output-json <file>] [--output-md <file>]');
  if (!process.env.MOONHUB_TEST_POSTGRES_CONFIG) throw new Error('Set MOONHUB_TEST_POSTGRES_CONFIG (see scripts/start-test-postgres.sh)');

  const { serverBin, workerBin, cliBin, assetsDir } = resolveBenchBins(opts, { needCli: opts.driver !== 'api' });
  const baseTemp = opts.workDir ? (mkdirSync(opts.workDir, { recursive: true }), realpathSync(opts.workDir)) : realpathSync(tmpdir());
  const workDir = realpathSync(mkdtempSync(join(baseTemp, 'moonhub-replay-')));
  const reposMount = join(workDir, 'repos'), repoName = opts.repo ? basename(opts.repo, '.git') : 'synth-replay';
  const serverRepoDir = join(reposMount, 'bench', `${repoName}.git`);
  mkdirSync(join(reposMount, 'bench'), { recursive: true });
  let ctx;

  try {
    const sourceDir = opts.repo ? realpathSync(opts.repo) : fastImport(workDir, 'synthetic-source', () => {
      const t0 = 1700000000, out = [commitHeader('refs/heads/master', 1, t0, 'Base commit'), `M 100644 inline README.md\n${blobData('# Replay Base\n')}`];
      const langs = [
        ['web/App.tsx', n => `export function App({ n = ${n} }: { n?: number }) {\n  return <main>step {n}</main>;\n}\n`],
        ['web/util.ts', n => `export const compute = (x: number): number => x + ${n};\n`],
        ['crates/core/src/lib.rs', n => `pub fn eval(x: i64) -> i64 { x + ${n} }\n`],
        ['py/service.py', n => `def eval_step(x: int) -> int:\n    return x + ${n}\n`],
        ['pkg/server.go', n => `package pkg\n\nfunc Eval(x int) int { return x + ${n} }\n`],
      ];
      for (const [p, fn] of langs) out.push(`M 100644 inline ${p}\n${blobData(fn(0))}`);
      for (let w = 0; w < 30; w++) out.push(`M 100644 inline .github/workflows/ci-${String(w).padStart(2, '0')}.yml\n${blobData(`name: CI ${w}\non:\n  push:\n    branches: [master]\n  workflow_dispatch:\njobs:\n  check:\n    runs-on: ubuntu-latest\n    steps:\n      - run: echo ${w}\n`)}`);
      for (let i = 0; i < 40; i++) out.push(`M 100644 inline src/mod_${i}.mbt\n${blobData(`pub fn fn_${i}(x : Int) -> Int { x + ${i} }\n`)}`);
      for (let c = 2; c <= opts.commits + 6; c++) {
        const m = c % 40, [lp, lfn] = langs[c % langs.length];
        out.push(commitHeader('refs/heads/master', c, t0 + c * 60, `Update module ${m} and ${lp} in step ${c - 1}\n\nDetails for step ${c - 1}.`, c - 1),
          `M 100644 inline ${lp}\n${blobData(lfn(c - 1))}`,
          `M 100644 inline src/mod_${m}.mbt\n${blobData(`///| Step ${c - 1}\npub fn fn_${m}(x : Int) -> Int {\n  x + ${m + c}\n}\n`)}`);
      }
      return out.join('') + 'done\n';
    }).src;

    const { defaultBranch, baseSha, commits } = selectReplayWindow(sourceDir, opts.commits);
    console.log(`Prepared replay window on ${repoName} (${defaultBranch}): base=${baseSha.slice(0, 10)}, commits=${commits.length}, mode=${opts.mode}, driver=${opts.driver}`);
    execFileSync('git', ['clone', '--mirror', '--quiet', sourceDir, serverRepoDir], { stdio: 'inherit' });
    git(serverRepoDir, ['update-ref', `refs/heads/${defaultBranch}`, baseSha]);
    if (opts.maintenance) maintainRepo(serverRepoDir);
    const gitBefore = gitStorageStats(serverRepoDir);

    ctx = await startBenchServer({ reposMount, repoDefs: [{ name: repoName, defaultBranch }], serverBin, workerBin, assetsDir, maintenanceEnabled: opts.maintenance, workDir });
    const { server, baseUrl, repoIds, cookie, authHeaders, spaHeaders } = ctx;
    const token = await createToken(baseUrl, cookie, 'replay-bot', ['read', 'write', 'merge', 'git:write']);
    const tokenFile = join(workDir, 'replay.token'), bodyFile = join(workDir, 'mr-body.md'), commentFile = join(workDir, 'mr-comment.md');
    writeFileSync(tokenFile, token + '\n', { mode: 0o600 });
    const basicHeader = 'Authorization: Basic ' + Buffer.from(`bench:${token}`).toString('base64');
    const apiHeaders = { Authorization: `Bearer ${token}`, 'Content-Type': 'application/json' };
    const cliEnv = { ...process.env, XDG_CONFIG_HOME: join(workDir, 'xdg'), MOONHUB_REPOSITORY: `bench/${repoName}`, MOONHUB_TOKEN: '', MOONHUB_SERVER: '' };

    const runCli = async args => {
      const t0 = performance.now(), r = await spawnAsync(cliBin, [...args, '--server', baseUrl, '--allow-http', '--token-file', tokenFile, '--json'], { cwd: workDir, env: cliEnv, timeoutMs: 60000 });
      if (r.status !== 0) throw new Error(`CLI [${args.slice(0, 3).join(' ')}] failed (${r.status}): ${r.stderr || r.stdout}`);
      return { ms: r1(performance.now() - t0), data: JSON.parse(r.stdout.trim()) };
    };
    const runApi = async (method, path, body) => {
      const t0 = performance.now(), res = await fetch(`${baseUrl}/-/api/v1/repos/bench/${repoName}${path}`, { method, headers: apiHeaders, ...(body ? { body: JSON.stringify(body) } : {}), signal: AbortSignal.timeout(60000) });
      const text = await res.text();
      if (!res.ok) throw new Error(`API ${method} ${path} failed (${res.status}): ${text.slice(0, 300)}`);
      return { ms: r1(performance.now() - t0), data: JSON.parse(text) };
    };
    const op = (drv, cliArgs, method, path, body) => drv === 'cli' ? runCli(cliArgs) : runApi(method, path, body);
    const pushRef = async (sha, targetRef) => {
      const t0 = performance.now(), r = await spawnAsync('git', ['--git-dir', sourceDir, '-c', `http.extraHeader=${basicHeader}`, '-c', 'http.postBuffer=67108864', 'push', '--quiet', `${baseUrl}/bench/${repoName}.git`, `${sha}:${targetRef}`]);
      if (r.status !== 0) throw new Error(`git push ${sha.slice(0, 10)} -> ${targetRef} failed: ${r.stderr}`);
      return r1(performance.now() - t0);
    };

    const initialRssMb = getRssMb(server.pid);
    let peakRssMb = initialRssMb, stopReaders = false, bgCounter = 0;
    const rssTimer = setInterval(() => { peakRssMb = Math.max(peakRssMb, getRssMb(server.pid)); }, 250);
    const bgLatencies = [], bgStatuses = {}, bgStart = performance.now();
    const bgUrls = [
      { path: `/bench/${repoName}`, headers: authHeaders }, { path: `/bench/${repoName}`, headers: spaHeaders },
      { path: `/bench/${repoName}/commits`, headers: authHeaders }, { path: `/bench/${repoName}/-/browse/refs?page=1`, headers: authHeaders },
      { path: `/bench/${repoName}/-/browse/${baseSha}/count?repo_id=${repoIds[repoName]}`, headers: authHeaders },
    ];
    const readerTasks = Array.from({ length: opts.bgReaders }, async () => {
      while (!stopReaders) {
        const target = bgUrls[bgCounter++ % bgUrls.length], r = await measureReq(baseUrl, target.path, { headers: target.headers, timeoutMs: 15000 });
        bgLatencies.push(r.ms); bgStatuses[r.status] = (bgStatuses[r.status] ?? 0) + 1;
      }
    });

    const stageSamples = Object.fromEntries(['git_push', 'mr_create', 'mr_diff_manifest', 'mr_diff_file', 'mr_view', 'mr_comment', 'mr_merge_submit', 'mr_merge_wait', 'cli_repo_log', 'post_write_home_html'].map(k => [k, []]));
    const commitRecords = [], errors = [], replayStart = performance.now();

    for (const c of commits) {
      const driver = opts.driver === 'mixed' ? (c.index % 2 === 1 ? 'cli' : 'api') : opts.driver;
      const cStart = performance.now(), rec = { index: c.index, sha: c.sha, subject: c.subject, filesChanged: c.filesChanged, driver };
      try {
        if (opts.mode === 'push') {
          stageSamples.git_push.push(rec.pushMs = await pushRef(c.sha, `refs/heads/${defaultBranch}`));
        } else {
          const branch = `replay/pr-${String(c.index).padStart(4, '0')}`;
          stageSamples.git_push.push(rec.pushMs = await pushRef(c.sha, `refs/heads/${branch}`));
          if (driver === 'cli') writeFileSync(bodyFile, c.body);
          const created = await op(driver, ['mr', 'create', '--title', c.subject, '--source', branch, '--target', defaultBranch, '--body-file', bodyFile], 'POST', '/mrs', { title: c.subject, source: branch, target: defaultBranch, description: c.body });
          stageSamples.mr_create.push(rec.createMs = created.ms);
          const num = (rec.mrNumber = String(created.data.number)), ver = String(created.data.version ?? '1');

          const manifest = await op(driver, ['mr', 'diff', num, '--version', ver, '--format', 'structured'], 'GET', `/mrs/${num}/diff?version=${ver}&format=structured`);
          stageSamples.mr_diff_manifest.push(rec.diffManifestMs = manifest.ms);
          const firstId = (manifest.data.files ?? manifest.data.content?.files ?? [])[0]?.id;
          if (firstId) {
            const fd = await op(driver, ['mr', 'diff', num, '--version', ver, '--format', 'structured', '--file-id', firstId], 'GET', `/mrs/${num}/diff?version=${ver}&format=structured&file_id=${encodeURIComponent(firstId)}`);
            stageSamples.mr_diff_file.push(rec.diffFileMs = fd.ms);
          }

          const viewed = await op(driver, ['mr', 'view', num], 'GET', `/mrs/${num}`);
          stageSamples.mr_view.push(rec.viewMs = viewed.ms);
          const editVer = String(viewed.data.mr?.edit_version ?? created.data.edit_version ?? '1');

          if (opts.commentEvery > 0 && c.index % opts.commentEvery === 0) {
            const text = `Replay verification comment on MR !${num} (${c.sha.slice(0, 10)}).`;
            if (driver === 'cli') writeFileSync(commentFile, text);
            stageSamples.mr_comment.push((await op(driver, ['mr', 'comment', num, '--version', ver, '--body-file', commentFile], 'POST', `/mrs/${num}/comment`, { version: ver, body: text })).ms);
          }

          stageSamples.mr_merge_submit.push(rec.mergeSubmitMs = (await op(driver, ['mr', 'merge', num, '--version', ver, '--edit-version', editVer], 'POST', `/mrs/${num}/merge`, { version: ver, edit_version: editVer })).ms);

          const waitStart = performance.now();
          let status = 'queued';
          for (let attempt = 0; attempt < 600; attempt++) {
            const poll = await runApi('GET', `/mrs/${num}`);
            status = poll.data.mr?.status ?? 'open';
            if (status === 'merged') break;
            const failed = poll.data.activity?.find(a => a.kind === 'merge_failed');
            if (failed) throw new Error(`MR !${num} merge failed: ${failed.body ?? 'merge_failed'}`);
            await delay(50);
          }
          if (status !== 'merged') throw new Error(`MR !${num} timed out waiting for merge (status=${status})`);
          stageSamples.mr_merge_wait.push(rec.mergeWaitMs = r1(performance.now() - waitStart));
          if (driver === 'cli' && c.index % 5 === 0) stageSamples.cli_repo_log.push((await runCli(['repo', 'log', '--ref', defaultBranch])).ms);
        }

        const home = await measureReq(baseUrl, `/bench/${repoName}`, { headers: authHeaders });
        if (!home.ok) throw new Error(`post-write home_html returned ${home.status}`);
        stageSamples.post_write_home_html.push(rec.postHomeMs = home.ms);
        rec.totalMs = r1(performance.now() - cStart);
        commitRecords.push(rec);
        console.log(`  [${String(c.index).padStart(3)}/${commits.length}] (${driver}) ${c.sha.slice(0, 10)} files=${String(c.filesChanged).padStart(3)} push=${rec.pushMs}ms${rec.createMs != null ? ` create=${rec.createMs}ms diff=${rec.diffManifestMs}/${rec.diffFileMs ?? '-'}ms merge=${rec.mergeWaitMs}ms` : ''} home=${rec.postHomeMs}ms total=${rec.totalMs}ms`);
      } catch (err) {
        rec.error = String(err); rec.totalMs = r1(performance.now() - cStart); commitRecords.push(rec);
        errors.push(`#${c.index} (${c.sha.slice(0, 10)}): ${err.message ?? err}`);
        console.error(`  [${c.index}/${commits.length}] ERROR: ${err.message ?? err}`);
      }
    }

    stopReaders = true; await Promise.all(readerTasks); clearInterval(rssTimer); bgLatencies.sort((a, b) => a - b);
    const driverBreakdown = Object.fromEntries(['cli', 'api'].flatMap(drv => {
      const ds = commitRecords.filter(r => !r.error && r.driver === drv);
      const p50 = k => summarizeSamples(ds.map(d => d[k]).filter(v => v != null)).p50;
      return ds.length ? [[drv, { count: ds.length, createP50: p50('createMs'), diffManifestP50: p50('diffManifestMs'), diffFileP50: p50('diffFileMs'), viewP50: p50('viewMs'), mergeSubmitP50: p50('mergeSubmitMs'), mergeWaitP50: p50('mergeWaitMs') }]] : [];
    }));

    const report = {
      timestamp: new Date().toISOString(), repoName, defaultBranch, baseSha, mode: opts.mode, driver: opts.driver,
      maintenance: opts.maintenance, bgReaders: opts.bgReaders, planned: commits.length,
      replayed: commitRecords.filter(r => !r.error).length, failed: errors.length, totalMs: Math.round(performance.now() - replayStart),
      rss: { initialMb: initialRssMb, peakMb: peakRssMb, finalMb: getRssMb(server.pid) }, gitBefore, gitAfter: gitStorageStats(serverRepoDir),
      stages: Object.fromEntries(Object.entries(stageSamples).map(([k, v]) => [k, summarizeSamples(v)])), driverBreakdown,
      bgRead: opts.bgReaders > 0 ? {
        requests: bgLatencies.length, rps: r1(bgLatencies.length / Math.max(0.001, (performance.now() - bgStart) / 1000)),
        p50: percentile(bgLatencies, 50), p95: percentile(bgLatencies, 95), p99: percentile(bgLatencies, 99), max: percentile(bgLatencies, 100), statusCounts: bgStatuses,
      } : null,
      commits: commitRecords, errors,
    };
    const budgetResult = evaluateReplayBudgets(report);
    const md = formatReplayMarkdown(report, budgetResult);
    if (opts.outputJson) writeFileSync(resolve(opts.outputJson), JSON.stringify({ ...report, budgets: budgetResult }, null, 2));
    if (opts.outputMd) writeFileSync(resolve(opts.outputMd), md + '\n');
    console.log('\n' + md);
    if (errors.length) process.exitCode = 1;
    if (opts.assertBudgets && !budgetResult.ok) { console.error('Replay budget failures:\n  - ' + budgetResult.failures.join('\n  - ')); process.exitCode = 1; }
  } finally {
    await ctx?.stop();
    rmSync(workDir, { recursive: true, force: true });
  }
}

if (process.argv[1] && realpathSync(process.argv[1]) === realpathSync(fileURLToPath(import.meta.url))) await main();
