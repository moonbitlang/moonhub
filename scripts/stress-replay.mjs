#!/usr/bin/env node
import { execFileSync, spawn, spawnSync } from 'node:child_process';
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
  maxMrCreateP95Ms: 800, maxMrMergeWaitP95Ms: 900, maxFailedBoundaries: 0,
  maxTeamHomeBytes: 64 * 1024,
});

const RESERVED_NS = new Set(['api', 'assets', 'twirp', 'login', 'logout', 'register', 'settings', 'teams', 'admin', 'help', 'health', 'metrics']);
export function sanitizeNameKey(raw, used = new Set()) {
  let base = String(raw ?? '').toLowerCase().normalize('NFKD').replace(/[^a-z0-9_-]+/g, '-').replace(/^-+|-+$/g, '').slice(0, 48);
  if (!base || !/^[a-z0-9]/.test(base) || RESERVED_NS.has(base)) base = `dev-${base || 'user'}`;
  let key = base, n = 2;
  while (used.has(key)) key = `${base.slice(0, 42)}-${n++}`;
  used.add(key);
  return key;
}

export function parseRustBorsSubject(subject) {
  const m = String(subject ?? '').match(/^Auto merge of #(\d+)\s+-\s+([^:\s]+):([^,\s]+)(?:,\s*r=([^\s,]+))?/i);
  return m ? { prNumber: m[1], author: m[2], branch: m[3], reviewer: m[4] ?? null } : null;
}

export function parseReplayArgs(argv) {
  const opt = (d) => ({ type: 'string', ...(d !== undefined ? { default: d } : {}) });
  const { values: v } = parseArgs({
    args: argv, strict: true, allowPositionals: false,
    options: {
      help: { type: 'boolean', short: 'h', default: false }, synthetic: { type: 'boolean', default: false },
      'assert-budgets': { type: 'boolean', default: false }, 'merge-queue': { type: 'boolean', default: false },
      repo: opt(), commits: opt('20'), mode: opt('pr'), driver: opt('cli'), 'bg-readers': opt('4'),
      'comment-every': opt('5'), maintenance: opt('true'), 'team-size': opt('60'), concurrency: opt('4'),
      'open-prs': opt('6'), 'work-dir': opt(), 'server-bin': opt(), 'worker-bin': opt(), 'cli-bin': opt(),
      'assets-dir': opt(), 'output-json': opt(), 'output-md': opt(),
    },
  });
  if (!['pr', 'push', 'team'].includes(v.mode)) throw new Error(`--mode must be pr, push, or team, got: ${v.mode}`);
  if (!['cli', 'api', 'mixed'].includes(v.driver)) throw new Error(`--driver must be cli, api, or mixed, got: ${v.driver}`);
  if (!['true', 'false'].includes(v.maintenance)) throw new Error(`--maintenance must be true or false, got: ${v.maintenance}`);
  return {
    help: v.help, repo: v.repo ? resolve(v.repo) : null, synthetic: v.synthetic || !v.repo,
    assertBudgets: v['assert-budgets'], mergeQueue: v['merge-queue'], commits: posInt('--commits', v.commits),
    mode: v.mode, driver: v.driver, bgReaders: posInt('--bg-readers', v['bg-readers'], true),
    commentEvery: posInt('--comment-every', v['comment-every'], true), maintenance: v.maintenance === 'true',
    teamSize: Math.max(6, posInt('--team-size', v['team-size'])), concurrency: posInt('--concurrency', v.concurrency),
    openPrs: posInt('--open-prs', v['open-prs'], true), workDir: v['work-dir'] ? resolve(v['work-dir']) : null,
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
  if (report.boundaryChecks?.length) {
    const failedBoundaries = report.boundaryChecks.filter(c => !c.passed).length;
    check('boundary_checks_failed', failedBoundaries, `<= ${b.maxFailedBoundaries}`, failedBoundaries <= b.maxFailedBoundaries);
  }
  if (report.bgRead?.postChurnDownloadStatus != null)
    check('bg_post_churn_download_status', report.bgRead.postChurnDownloadStatus, '=== 200', report.bgRead.postChurnDownloadStatus === 200);
  if (report.teamViews?.team_home_html?.bytes != null)
    check('team_home_html.bytes', report.teamViews.team_home_html.bytes, `<= ${b.maxTeamHomeBytes}`, report.teamViews.team_home_html.bytes <= b.maxTeamHomeBytes);
  const failures = checks.filter(c => !c.passed).map(c => `${c.name}: actual=${c.actual}, expected ${c.limit}`);
  return { ok: failures.length === 0, checks, failures };
}

export function formatReplayMarkdown(r, budgetResult = null) {
  const out = [
    `## MoonHub Commit / PR / CLI Replay Stress Report (${r.repoName})`, '',
    `- Mode: \`${r.mode}\` | Driver: \`${r.driver}\` | Commits: **${r.replayed}/${r.planned}** (failed: **${r.failed}**) | Total: **${(r.totalMs / 1000).toFixed(1)}s**`,
    `- Maintenance: \`${r.maintenance}\` | Bg readers: \`${r.bgReaders}\` | Server RSS: **${r.rss.initialMb} -> peak ${r.rss.peakMb} -> final ${r.rss.finalMb} MB**`,
    ...(r.team ? [`- Team: \`${r.team.org}\` (members: **${r.team.total}** — ${r.team.owners} owners, ${r.team.admins} admins, ${r.team.members} members; real extracted: **${r.team.realExtracted}**) | Concurrency: \`${r.team.concurrency}\` | Open PRs: \`${r.team.openPrs}\` | Merge Queue: \`${r.team.mergeQueue}\`${r.team.openPrDrainMs != null ? ` | Open PR Recompare Drain: **${fmtMs(r.team.openPrDrainMs)}**` : ''}`] : []),
    `- Git storage: packs \`${r.gitBefore.packs} -> ${r.gitAfter.packs}\`, loose \`${r.gitBefore.loose} -> ${r.gitAfter.loose}\`, commit-graph layers \`${r.gitBefore.graphLayers} -> ${r.gitAfter.graphLayers}\``, '',
    '### Per-Stage Latency', '',
    ...mdTable(['Stage', 'Count', 'p50', 'p95', 'Max', 'Avg'],
      Object.entries(r.stages).filter(([, s]) => s.count).map(([k, s]) => [`\`${k}\``, s.count, fmtMs(s.p50), fmtMs(s.p95), fmtMs(s.max), fmtMs(s.avg)])),
  ];
  if (r.teamViews && Object.keys(r.teamViews).length)
    out.push('### Team & Large-Org Page Snapshots', '', ...mdTable(['Endpoint', 'Status', 'Latency', 'Payload'],
      Object.entries(r.teamViews).map(([k, v]) => [`\`${k}\``, v.status, fmtMs(v.ms), `${(v.bytes / 1024).toFixed(1)} KB`])));
  if (r.boundaryChecks?.length)
    out.push('### Team Permission Boundary Checks', '', ...mdTable(['Check', 'Expected', 'Actual', 'Result'],
      r.boundaryChecks.map(c => [`\`${c.name}\``, c.expected, c.actual, c.passed ? 'PASS' : 'FAIL'])));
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

function extractTeamScenario(sourceDir, workDir, requestedCommits, teamSize, openPrs) {
  const defaultBranch = git(sourceDir, ['symbolic-ref', '--short', 'HEAD']) || 'main';
  const head = git(sourceDir, ['rev-parse', defaultBranch]), want = requestedCommits + openPrs;
  const entries = git(sourceDir, ['log', '--first-parent', '-n', String(Math.max(400, teamSize * 6, want * 12)), '--format=%H%x1f%P%x1f%an%x1f%s%x1e', head])
    .split('\x1e').map(s => s.trim()).filter(Boolean).map(rec => {
      const [sha, parents = '', authorName = '', subject = ''] = rec.split('\x1f'), bors = parseRustBorsSubject(subject);
      return { sha, parentSha: parents.split(' ')[0] || '', authorName: bors?.author ?? authorName, reviewerName: bors?.reviewer ?? null, subject };
    });
  const revCounts = new Map(), authCounts = new Map(), bump = (m, k) => k && m.set(k, (m.get(k) ?? 0) + 1);
  for (const e of entries) { bump(authCounts, e.authorName); bump(revCounts, e.reviewerName); }
  const adminTarget = Math.max(4, Math.min(18, Math.ceil(teamSize * 0.1)));
  const sortKeys = m => [...m.entries()].sort((a, b) => b[1] - a[1]).map(([k]) => k);
  const topRev = sortKeys(revCounts.size >= 3 ? revCounts : authCounts), usedKeys = new Set(), rawToKey = new Map(), members = [];
  const addPerson = (raw, role) => {
    if (rawToKey.has(raw)) return rawToKey.get(raw);
    const nameKey = sanitizeNameKey(raw, usedKeys);
    rawToKey.set(raw, nameKey);
    members.push({ nameKey, displayName: sanitizeText(raw, 80, nameKey), role });
    return nameKey;
  };
  for (const r of topRev.slice(0, 2)) addPerson(r, 'owner');
  for (const r of topRev.slice(2, 2 + adminTarget)) addPerson(r, 'admin');
  for (const a of [...topRev.slice(2 + adminTarget), ...sortKeys(authCounts)]) { if (members.length >= teamSize) break; addPerson(a, 'member'); }
  const realExtracted = members.length;
  while (members.length < teamSize) {
    const i = members.length + 1, role = i <= 2 ? 'owner' : i <= 2 + adminTarget ? 'admin' : 'member';
    members.push({ nameKey: sanitizeNameKey(`contrib-${String(i).padStart(3, '0')}`, usedKeys), displayName: `Contributor ${i}`, role });
  }
  const baseIdx = Math.min(entries.length - 1, Math.max(want + 2, 160)), baseSha = entries[baseIdx].parentSha || entries[baseIdx].sha;
  const scratchDir = join(workDir, 'scratch-push.git');
  execFileSync('git', ['clone', '--bare', '--shared', '--quiet', sourceDir, scratchDir]);
  const transplanted = [], touched = new Set(), tried = new Set();
  for (const allowRollups of [false, true]) {
    for (const e of entries.slice(0, baseIdx + 1)) {
      if (transplanted.length >= want || !e.parentSha || tried.has(e.sha) || (!allowRollups && /\brollup-/i.test(e.subject))) continue;
      const files = git(sourceDir, ['diff-tree', '--no-commit-id', '--name-only', '-r', '-m', '--first-parent', e.sha]).split('\n').filter(Boolean);
      if (!files.length || (entries.length > want * 3 && files.length > 120) || files.some(f => touched.has(f))) continue;
      tried.add(e.sha);
      const mt = spawnSync('git', ['--git-dir', scratchDir, 'merge-tree', '--write-tree', `--merge-base=${e.parentSha}`, baseSha, e.sha], { encoding: 'utf8', maxBuffer: 16 * 1024 * 1024 });
      const tree = mt.status === 0 ? mt.stdout.split('\n')[0].trim() : '';
      if (!/^[a-f0-9]{40}$/.test(tree)) continue;
      const [rawSubj, rawBody = ''] = git(sourceDir, ['show', '-s', '--format=%s%x00%b', e.sha]).split('\0');
      const subject = sanitizeText(rawSubj, 160, `Team PR ${e.sha.slice(0, 12)}`), body = sanitizeText(rawBody, 4000, `Replayed from ${e.sha}`);
      const authorKey = rawToKey.get(e.authorName) ?? null;
      const env = { ...process.env, GIT_AUTHOR_NAME: authorKey ?? 'team-dev', GIT_AUTHOR_EMAIL: `${authorKey ?? 'dev'}@team.bench.invalid`, GIT_COMMITTER_NAME: 'Team Replay', GIT_COMMITTER_EMAIL: 'replay@team.bench.invalid' };
      const ct = spawnSync('git', ['--git-dir', scratchDir, 'commit-tree', tree, '-p', baseSha], { input: `${subject}\n\n${body}\n`, encoding: 'utf8', env });
      if (ct.status !== 0) continue;
      for (const f of files) touched.add(f);
      transplanted.push({ sha: e.sha, filesChanged: files.length, authorKey, reviewerKey: e.reviewerName ? (rawToKey.get(e.reviewerName) ?? null) : null, subject, body, transplantedSha: ct.stdout.trim() });
    }
    if (transplanted.length >= want) break;
  }
  if (transplanted.length < Math.min(2, want)) throw new Error(`Only transplanted ${transplanted.length} disjoint commits in ${sourceDir}`);
  return { defaultBranch, baseSha, members, realExtracted, scratchDir, transplanted: transplanted.reverse() };
}

function makeRepoClients({ baseUrl, owner, repoName, workDir, cliBin, pushGitDir }) {
  const tokenDir = join(workDir, 'tokens');
  mkdirSync(tokenDir, { recursive: true });
  const tokenFile = u => { const p = join(tokenDir, `${u.nameKey}.token`); if (!existsSync(p)) writeFileSync(p, u.token + '\n', { mode: 0o600 }); return p; };
  const api = async (u, method, path, body, { allowError = false } = {}) => {
    const t0 = performance.now(), res = await fetch(`${baseUrl}/-/api/v1/repos/${owner}/${repoName}${path}`, {
      method, headers: { Authorization: `Bearer ${u.token}`, 'Content-Type': 'application/json' },
      ...(body !== undefined ? { body: JSON.stringify(body) } : {}), signal: AbortSignal.timeout(60000),
    });
    const text = await res.text();
    if (!res.ok && !allowError) throw new Error(`API ${method} ${path} (${u.nameKey}) failed (${res.status}): ${text.slice(0, 300)}`);
    let data = null; try { data = JSON.parse(text); } catch {}
    return { ok: res.ok, status: res.status, ms: r1(performance.now() - t0), data, text };
  };
  const cli = async (u, args) => {
    const t0 = performance.now(), env = { ...process.env, XDG_CONFIG_HOME: join(workDir, 'xdg', u.nameKey), MOONHUB_REPOSITORY: `${owner}/${repoName}`, MOONHUB_TOKEN: '', MOONHUB_SERVER: '' };
    const r = await spawnAsync(cliBin, [...args, '--server', baseUrl, '--allow-http', '--token-file', tokenFile(u), '--json'], { cwd: workDir, env, timeoutMs: 60000 });
    if (r.status !== 0) throw new Error(`CLI [${args.slice(0, 3).join(' ')}] (${u.nameKey}) failed (${r.status}): ${r.stderr || r.stdout}`);
    return { ms: r1(performance.now() - t0), data: JSON.parse(r.stdout.trim()) };
  };
  const op = (drv, u, cliArgs, method, path, body) => drv === 'cli' ? cli(u, cliArgs) : api(u, method, path, body);
  const pushRef = async (u, sha, targetRef) => {
    const t0 = performance.now(), hdr = 'Authorization: Basic ' + Buffer.from(`${u.nameKey}:${u.token}`).toString('base64');
    const r = await spawnAsync('git', ['--git-dir', pushGitDir, '-c', `http.extraHeader=${hdr}`, '-c', 'http.postBuffer=67108864', 'push', '--quiet', `${baseUrl}/${owner}/${repoName}.git`, `${sha}:${targetRef}`]);
    if (r.status !== 0) throw new Error(`git push (${u.nameKey}) ${sha.slice(0, 10)} -> ${targetRef} failed: ${r.stderr}`);
    return r1(performance.now() - t0);
  };
  const inspectDiff = async (drv, u, num, ver, stages, rec) => {
    const m = await op(drv, u, ['mr', 'diff', num, '--version', ver, '--format', 'structured'], 'GET', `/mrs/${num}/diff?version=${ver}&format=structured`);
    stages.mr_diff_manifest.push(rec.diffManifestMs = m.ms);
    const fid = (m.data.files ?? m.data.content?.files ?? [])[0]?.id;
    if (fid) stages.mr_diff_file.push(rec.diffFileMs = (await op(drv, u, ['mr', 'diff', num, '--version', ver, '--format', 'structured', '--file-id', fid], 'GET', `/mrs/${num}/diff?version=${ver}&format=structured&file_id=${encodeURIComponent(fid)}`)).ms);
  };
  return { api, cli, op, pushRef, inspectDiff };
}

function cloneServerRepo(sourceDir, serverRepoDir, defaultBranch, baseSha, maintenance) {
  mkdirSync(join(serverRepoDir, '..'), { recursive: true });
  execFileSync('git', ['clone', '--mirror', '--quiet', sourceDir, serverRepoDir], { stdio: 'inherit' });
  git(serverRepoDir, ['update-ref', `refs/heads/${defaultBranch}`, baseSha]);
  if (maintenance) maintainRepo(serverRepoDir);
  return gitStorageStats(serverRepoDir);
}

function pickBlobFile(gitDir, rev) {
  const blobs = git(gitDir, ['ls-tree', rev]).split('\n').map(l => l.split('\t')).filter(([m, n]) => m?.includes(' blob ') && n).map(([, n]) => n);
  return blobs.includes('README.md') ? 'README.md' : (blobs[0] ?? 'README.md');
}

function startBgMonitor(server, baseUrl, bgUrls, bgReaders, { cancelDownloadTarget = null } = {}) {
  const initialMb = getRssMb(server.pid), bgLatencies = [], bgStatuses = {}, bgStart = performance.now();
  let peakMb = initialMb, stop = false, counter = 0, cancelledDownloads = 0;
  const rssTimer = setInterval(() => { peakMb = Math.max(peakMb, getRssMb(server.pid)); }, 250);
  const tasks = Array.from({ length: bgReaders }, async () => {
    while (!stop) {
      const target = bgUrls[counter++ % bgUrls.length], r = await measureReq(baseUrl, target.path, { headers: target.headers, timeoutMs: 15000 });
      bgLatencies.push(r.ms); bgStatuses[r.status] = (bgStatuses[r.status] ?? 0) + 1;
    }
  });
  if (bgReaders > 0 && cancelDownloadTarget) {
    tasks.push((async () => {
      while (!stop) {
        const ac = new AbortController(), timer = setTimeout(() => ac.abort(), 5);
        try { await (await fetch(baseUrl + cancelDownloadTarget.path, { headers: cancelDownloadTarget.headers, redirect: 'follow', signal: ac.signal })).body?.cancel(); } catch {} finally { clearTimeout(timer); cancelledDownloads++; }
        await delay(50);
      }
    })());
  }
  return async () => {
    stop = true; await Promise.all(tasks); clearInterval(rssTimer); bgLatencies.sort((a, b) => a - b);
    let postChurnDownloadStatus = null;
    if (bgReaders > 0 && cancelDownloadTarget) {
      const probe = await measureReq(baseUrl, cancelDownloadTarget.path, { headers: cancelDownloadTarget.headers, timeoutMs: 15000 });
      postChurnDownloadStatus = probe.status; bgStatuses[probe.status] = (bgStatuses[probe.status] ?? 0) + 1;
    }
    return {
      rss: { initialMb, peakMb, finalMb: getRssMb(server.pid) },
      bgRead: bgReaders > 0 ? {
        requests: bgLatencies.length, rps: r1(bgLatencies.length / Math.max(0.001, (performance.now() - bgStart) / 1000)),
        p50: percentile(bgLatencies, 50), p95: percentile(bgLatencies, 95), p99: percentile(bgLatencies, 99), max: percentile(bgLatencies, 100), statusCounts: bgStatuses,
        ...(cancelDownloadTarget ? { cancelledDownloads, postChurnDownloadStatus } : {}),
      } : null,
    };
  };
}

async function waitMrMerged(fetchMr, num) {
  const t0 = performance.now();
  for (let i = 0; i < 600; i++) {
    const poll = await fetchMr(num);
    if ((poll.data.mr?.status ?? 'open') === 'merged') return r1(performance.now() - t0);
    const failed = poll.data.activity?.find(a => a.kind === 'merge_failed');
    if (failed) throw new Error(`MR !${num} merge failed: ${failed.body ?? 'merge_failed'}`);
    await delay(50);
  }
  throw new Error(`MR !${num} timed out waiting for merge`);
}

function finishReplayReport(opts, report) {
  const budgetResult = evaluateReplayBudgets(report), md = formatReplayMarkdown(report, budgetResult);
  if (opts.outputJson) writeFileSync(resolve(opts.outputJson), JSON.stringify({ ...report, budgets: budgetResult }, null, 2));
  if (opts.outputMd) writeFileSync(resolve(opts.outputMd), md + '\n');
  console.log('\n' + md);
  if (report.errors.length) process.exitCode = 1;
  if (opts.assertBudgets && !budgetResult.ok) { console.error('Replay budget failures:\n  - ' + budgetResult.failures.join('\n  - ')); process.exitCode = 1; }
}

async function runTeamReplay(opts, { serverBin, workerBin, cliBin, assetsDir, sourceDir, workDir, reposMount, repoName }) {
  const orgName = sanitizeNameKey(`${repoName}-org`), scenario = extractTeamScenario(sourceDir, workDir, opts.commits, opts.teamSize, opts.openPrs);
  const { scratchDir, transplanted, defaultBranch, baseSha } = scenario;
  const openSet = transplanted.slice(0, Math.min(opts.openPrs, Math.max(0, transplanted.length - 1)));
  const mergeSet = transplanted.slice(openSet.length).map((c, i) => ({ ...c, index: i + 1 }));
  console.log(`Prepared team replay on ${orgName}/${repoName} (${defaultBranch}): team=${scenario.members.length} (real=${scenario.realExtracted}), openPrs=${openSet.length}, mergePrs=${mergeSet.length}, concurrency=${opts.concurrency}, mergeQueue=${opts.mergeQueue}`);
  const serverRepoDir = join(reposMount, orgName, `${repoName}.git`);
  const gitBefore = cloneServerRepo(sourceDir, serverRepoDir, defaultBranch, baseSha, opts.maintenance);
  let ctx;
  try {
    ctx = await startBenchServer({ reposMount, repoDefs: [{ name: repoName, defaultBranch }], serverBin, workerBin, assetsDir, maintenanceEnabled: opts.maintenance, workDir, org: { nameKey: orgName, displayName: `${repoName} Org`, members: scenario.members } });
    const { server, baseUrl, users, cookie, authHeaders, spaHeaders } = ctx;
    const byKey = new Map(users.map(u => [u.nameKey, u])), owners = users.filter(u => u.role === 'owner'), admins = users.filter(u => u.role === 'admin'), regularMembers = users.filter(u => u.role === 'member');
    const primaryOwner = owners[0], demoteCandidate = admins.at(-1), probeMember = regularMembers[0] ?? users.at(-1);
    const activeMaintainers = [...owners, ...admins].filter(u => u.id !== demoteCandidate?.id);
    const { api, op, pushRef, inspectDiff } = makeRepoClients({ baseUrl, owner: orgName, repoName, workDir, cliBin, pushGitDir: scratchDir });
    const bpPath = `/branch-protection?branch=${encodeURIComponent(defaultBranch)}`;
    const minBatch = (opts.mergeQueue && mergeSet.length >= 2 && mergeSet.length % 2 === 0 && opts.concurrency >= 2) ? 2 : 1;
    await api(primaryOwner, 'POST', bpPath, {
      required_approvals: '1', allow_self_approval: false, required_checks: [],
      merge_queue: opts.mergeQueue ? { merge_method: 'merge', build_concurrency: Math.min(8, Math.max(2, opts.concurrency)), timeout_minutes: 60, minimum_batch: minBatch, maximum_batch: Math.min(8, Math.max(2, opts.concurrency)), batch_wait_minutes: 1, only_passing: true } : null,
    });

    const openPrNums = [];
    for (let i = 0; i < openSet.length; i++) {
      const c = openSet[i], author = (c.authorKey && byKey.get(c.authorKey)) || regularMembers[i % regularMembers.length] || probeMember;
      const reviewer = activeMaintainers.find(u => u.id !== author.id) ?? primaryOwner, branch = `open/pr-${String(i + 1).padStart(4, '0')}`;
      await pushRef(author, c.transplantedSha, `refs/heads/${branch}`);
      const cr = await api(author, 'POST', '/mrs', { title: `[Open] ${c.subject}`, source: branch, target: defaultBranch, description: c.body });
      const num = String(cr.data.number), ver = String(cr.data.version ?? '1');
      await api(author, 'POST', `/mrs/${num}/request-review`, { version: ver, reviewer: String(reviewer.id) });
      openPrNums.push({ num });
    }

    const boundaryChecks = [], probeTarget = openPrNums[0]?.num;
    if (probeTarget) {
      const m = (await api(probeMember, 'GET', `/mrs/${probeTarget}`)).data.mr, ver = String(m.version), editVer = String(m.edit_version);
      const r1b = await api(probeMember, 'POST', `/mrs/${probeTarget}/merge`, { version: ver, edit_version: editVer }, { allowError: true });
      const r2b = await api(probeMember, 'POST', bpPath, { required_approvals: '0', allow_self_approval: true, required_checks: [], merge_queue: null }, { allowError: true });
      await pushRef(primaryOwner, mergeSet[0].transplantedSha, 'refs/heads/probe/self-approval');
      const sMr = (await api(primaryOwner, 'POST', '/mrs', { title: '[Probe] Self-approval', source: 'probe/self-approval', target: defaultBranch, description: 'Boundary check' })).data;
      const sNum = String(sMr.number), sVer = String(sMr.version ?? '1'), sEdit = String(sMr.edit_version ?? '1');
      await api(primaryOwner, 'POST', `/mrs/${sNum}/review`, { version: sVer, decision: 'approved', body: 'Self probe' }, { allowError: true });
      const r3b = await api(primaryOwner, 'POST', `/mrs/${sNum}/merge`, { version: sVer, edit_version: sEdit }, { allowError: true });
      await api(primaryOwner, 'POST', `/mrs/${sNum}/close`, { edit_version: sEdit }, { allowError: true });
      boundaryChecks.push(
        { name: 'member_merge_forbidden', expected: '403', actual: String(r1b.status), passed: r1b.status === 403 },
        { name: 'member_branch_protection_forbidden', expected: '403', actual: String(r2b.status), passed: r2b.status === 403 },
        { name: 'self_approval_blocked', expected: '400', actual: String(r3b.status), passed: r3b.status === 400 },
      );
      if (demoteCandidate && demoteCandidate.id !== primaryOwner.id) {
        const csrf = (await measureReq(baseUrl, `/${orgName}?tab=members`, { headers: authHeaders })).text.match(new RegExp(`action="/${orgName}/-/members/${demoteCandidate.id}/role"[^>]*><input[^>]*name="csrf_token"[^>]*value="([^"]+)"`))?.[1];
        const dr = csrf ? await fetch(`${baseUrl}/${orgName}/-/members/${demoteCandidate.id}/role`, { method: 'POST', redirect: 'manual', headers: { Cookie: cookie, 'Content-Type': 'application/x-www-form-urlencoded' }, body: new URLSearchParams({ csrf_token: csrf, role: 'member' }) }) : { status: 0 };
        const pd = await api(demoteCandidate, 'POST', `/mrs/${probeTarget}/merge`, { version: ver, edit_version: editVer }, { allowError: true });
        boundaryChecks.push({ name: 'demoted_admin_merge_forbidden', expected: '303->403', actual: `${dr.status}->${pd.status}`, passed: dr.status === 303 && pd.status === 403 });
      }
    }

    const teamViews = {};
    for (const [label, path, headers] of [
      ['team_home_html', `/${orgName}`, authHeaders], ['team_members_html', `/${orgName}?tab=members`, authHeaders], ['repo_home_html', `/${orgName}/${repoName}`, authHeaders],
      ...(probeTarget ? [['mr_detail_html', `/${orgName}/${repoName}/merge-requests/${probeTarget}`, authHeaders], ['mr_detail_api', `/-/api/v1/repos/${orgName}/${repoName}/mrs/${probeTarget}`, { Authorization: `Bearer ${primaryOwner.token}` }]] : []),
    ]) { const r = await measureReq(baseUrl, path, { headers }); teamViews[label] = { status: r.status, ms: r.ms, bytes: r.bytes }; }

    const blobFile = pickBlobFile(serverRepoDir, baseSha);
    const blobPath = `/${orgName}/${repoName}/blob/${defaultBranch}/${encodeURIComponent(blobFile)}`;
    const stopMonitor = startBgMonitor(server, baseUrl, [
      { path: `/${orgName}`, headers: authHeaders }, { path: `/${orgName}?tab=members`, headers: authHeaders },
      { path: `/${orgName}/${repoName}`, headers: authHeaders }, { path: `/${orgName}/${repoName}`, headers: spaHeaders },
      { path: blobPath, headers: authHeaders }, { path: `${blobPath}?download=1`, headers: authHeaders },
      { path: `/${orgName}/${repoName}/merge-requests`, headers: authHeaders }, ...(probeTarget ? [{ path: `/${orgName}/${repoName}/merge-requests/${probeTarget}`, headers: authHeaders }] : []),
    ], opts.bgReaders, { cancelDownloadTarget: { path: `${blobPath}?download=1`, headers: authHeaders } });

    const stageSamples = Object.fromEntries(['git_push', 'mr_create', 'mr_diff_manifest', 'mr_diff_file', 'mr_request_review', 'mr_view', 'mr_approve', 'mr_approve_checks', 'mr_recompare_wait', 'mr_merge_submit', 'mr_merge_wait', 'post_write_team_home'].map(k => [k, []]));
    const commitRecords = [], errors = [], replayStart = performance.now();
    const recordErr = (rec, cStart, tag, err) => { rec.error = String(err); rec.totalMs = r1(performance.now() - cStart); commitRecords.push(rec); errors.push(`${tag}: ${err.message ?? err}`); console.error(`  ${tag} ERROR: ${err.message ?? err}`); };
    const waitAdvance = async (u, num, prevVer) => {
      const t0 = performance.now();
      for (let i = 0; i < 400; i++) { const d = (await api(u, 'GET', `/mrs/${num}`)).data.mr; if (Number(d.version) > Number(prevVer)) return { ms: r1(performance.now() - t0), mr: d }; await delay(50); }
      throw new Error(`MR !${num} timed out waiting for re-comparison past version ${prevVer}`);
    };

    for (let w = 0; w < mergeSet.length; w += opts.concurrency) {
      const prepared = await Promise.all(mergeSet.slice(w, w + opts.concurrency).map(async (c, wi) => {
        const driver = opts.driver === 'mixed' ? (c.index % 2 === 1 ? 'cli' : 'api') : opts.driver;
        const rawAuthor = c.authorKey && byKey.get(c.authorKey);
        const author = (rawAuthor && rawAuthor.id !== demoteCandidate?.id ? rawAuthor : null) || regularMembers[c.index % regularMembers.length] || probeMember;
        const candRev = c.reviewerKey && byKey.get(c.reviewerKey);
        const reviewer = (candRev && candRev.id !== author.id) ? candRev : (activeMaintainers.find(u => u.id !== author.id) ?? primaryOwner);
        const maintainer = activeMaintainers[(c.index + wi) % activeMaintainers.length] ?? primaryOwner;
        const cStart = performance.now(), rec = { index: c.index, sha: c.sha, subject: c.subject, filesChanged: c.filesChanged, driver, author: author.nameKey, reviewer: reviewer.nameKey };
        try {
          const branch = `team/pr-${String(c.index).padStart(4, '0')}`, bFile = join(workDir, `body-${c.index}.md`);
          stageSamples.git_push.push(rec.pushMs = await pushRef(author, c.transplantedSha, `refs/heads/${branch}`));
          if (driver === 'cli') writeFileSync(bFile, c.body);
          const created = await op(driver, author, ['mr', 'create', '--title', c.subject, '--source', branch, '--target', defaultBranch, '--body-file', bFile], 'POST', '/mrs', { title: c.subject, source: branch, target: defaultBranch, description: c.body });
          stageSamples.mr_create.push(rec.createMs = created.ms);
          const num = (rec.mrNumber = String(created.data.number));
          let ver = String(created.data.version ?? '1'), editVer = String(created.data.edit_version ?? '1');
          await inspectDiff(driver, reviewer, num, ver, stageSamples, rec);
          stageSamples.mr_request_review.push((await api(author, 'POST', `/mrs/${num}/request-review`, { version: ver, reviewer: String(reviewer.id) })).ms);
          const viewed = await op(driver, reviewer, ['mr', 'view', num], 'GET', `/mrs/${num}`);
          stageSamples.mr_view.push(rec.viewMs = viewed.ms);
          ver = String(viewed.data.mr?.version ?? ver); editVer = String(viewed.data.mr?.edit_version ?? editVer);
          stageSamples.mr_approve.push((await api(reviewer, 'POST', `/mrs/${num}/review`, { version: ver, decision: 'approved', body: `r=${reviewer.nameKey} LGTM` })).ms);
          return { ok: true, c, cStart, rec, num, ver, editVer, reviewer, maintainer };
        } catch (err) { recordErr(rec, cStart, `#${c.index} (${c.sha.slice(0, 10)})`, err); return { ok: false }; }
      }));
      const ready = prepared.filter(p => p.ok);
      const mergeOne = async item => {
        const { c, cStart, rec, num, reviewer, maintainer } = item;
        let { ver, editVer } = item;
        try {
          if (opts.mergeQueue) {
            stageSamples.mr_approve_checks.push((await api(maintainer, 'POST', `/mrs/${num}/approve-checks`, { version: ver })).ms);
            stageSamples.mr_merge_submit.push(rec.mergeSubmitMs = (await api(maintainer, 'POST', `/mrs/${num}/merge`, { version: ver, edit_version: editVer })).ms);
          } else {
            let sub = await api(maintainer, 'POST', `/mrs/${num}/merge`, { version: ver, edit_version: editVer }, { allowError: true });
            for (let retry = 0; retry < 5 && !sub.ok; retry++) {
              if (sub.data?.error?.code !== 'stale_version' && !/approval/i.test(sub.data?.error?.message ?? '')) break;
              const cur = (await api(maintainer, 'GET', `/mrs/${num}`)).data.mr;
              if (Number(cur.version) > Number(ver)) { ver = String(cur.version); editVer = String(cur.edit_version); }
              else { const adv = await waitAdvance(maintainer, num, ver); stageSamples.mr_recompare_wait.push(rec.recompareWaitMs = (rec.recompareWaitMs ?? 0) + adv.ms); ver = String(adv.mr.version); editVer = String(adv.mr.edit_version); }
              const rv = await api(reviewer, 'POST', `/mrs/${num}/review`, { version: ver, decision: 'approved', body: 'Re-approved after target advance' }, { allowError: true });
              if (rv.ok) stageSamples.mr_approve.push(rv.ms); else if (rv.data?.error?.code === 'stale_version') { sub = rv; continue; } else throw new Error(`POST /mrs/${num}/review failed (${rv.status}): ${rv.text.slice(0, 300)}`);
              sub = await api(maintainer, 'POST', `/mrs/${num}/merge`, { version: ver, edit_version: editVer }, { allowError: true });
            }
            if (!sub.ok) throw new Error(`POST /mrs/${num}/merge failed (${sub.status}): ${sub.text.slice(0, 300)}`);
            stageSamples.mr_merge_submit.push(rec.mergeSubmitMs = sub.ms);
          }
          stageSamples.mr_merge_wait.push(rec.mergeWaitMs = await waitMrMerged(n => api(maintainer, 'GET', `/mrs/${n}`), num));
          rec.totalMs = r1(performance.now() - cStart); commitRecords.push(rec);
          console.log(`  [${String(c.index).padStart(3)}/${mergeSet.length}] (${rec.driver}) ${rec.author}->r=${rec.reviewer} !${num} files=${c.filesChanged} push=${rec.pushMs}ms create=${rec.createMs}ms${rec.recompareWaitMs != null ? ` recompare=${rec.recompareWaitMs}ms` : ''} ${opts.mergeQueue ? 'mqWait' : 'merge'}=${rec.mergeWaitMs}ms total=${rec.totalMs}ms`);
        } catch (err) { recordErr(rec, cStart, `#${c.index} (!${num})`, err); }
      };
      if (opts.mergeQueue) await Promise.all(ready.map(mergeOne)); else for (const item of ready) await mergeOne(item);
      const th = await measureReq(baseUrl, `/${orgName}`, { headers: authHeaders });
      if (th.ok) stageSamples.post_write_team_home.push(th.ms);
    }

    let openPrDrainMs = null;
    if (openPrNums.length && mergeSet.length) {
      const t0 = performance.now(), finalHead = git(serverRepoDir, ['rev-parse', defaultBranch]), seenVer = new Map(), seenTarget = new Map();
      for (let i = 0; i < 400; i++) {
        await Promise.all(openPrNums.map(async o => {
          const mr = (await api(primaryOwner, 'GET', `/mrs/${o.num}`)).data.mr;
          if (seenVer.get(o.num) !== mr.version) { seenVer.set(o.num, mr.version); seenTarget.set(o.num, (await api(primaryOwner, 'GET', `/mrs/${o.num}/diff?version=${mr.version}&format=structured`)).data.target_sha); }
        }));
        if (openPrNums.every(o => seenTarget.get(o.num) === finalHead)) { openPrDrainMs = r1(performance.now() - t0); break; }
        await delay(50);
      }
    }

    const { rss, bgRead } = await stopMonitor();
    finishReplayReport(opts, {
      timestamp: new Date().toISOString(), repoName, defaultBranch, baseSha, mode: opts.mode, driver: opts.driver, maintenance: opts.maintenance, bgReaders: opts.bgReaders,
      planned: mergeSet.length, replayed: commitRecords.filter(r => !r.error).length, failed: errors.length, totalMs: Math.round(performance.now() - replayStart), rss, gitBefore, gitAfter: gitStorageStats(serverRepoDir),
      team: { org: orgName, total: users.length, owners: owners.length, admins: admins.length, members: regularMembers.length, realExtracted: scenario.realExtracted, concurrency: opts.concurrency, openPrs: openPrNums.length, mergeQueue: opts.mergeQueue, openPrDrainMs },
      teamViews, boundaryChecks, stages: Object.fromEntries(Object.entries(stageSamples).map(([k, v]) => [k, summarizeSamples(v)])), bgRead, commits: commitRecords, errors,
    });
  } finally { await ctx?.stop(); }
}

async function main() {
  const opts = parseReplayArgs(process.argv.slice(2));
  if (opts.help) return console.log('Usage: node scripts/stress-replay.mjs [--repo <bare.git> | --synthetic] [--commits 20] [--mode pr|push|team] [--driver cli|api|mixed] [--team-size 60] [--concurrency 4] [--open-prs 6] [--merge-queue] [--bg-readers 4] [--maintenance true|false] [--work-dir <dir>] [--output-json <file>] [--output-md <file>]');
  if (!process.env.MOONHUB_TEST_POSTGRES_CONFIG) throw new Error('Set MOONHUB_TEST_POSTGRES_CONFIG (see scripts/start-test-postgres.sh)');

  const { serverBin, workerBin, cliBin, assetsDir } = resolveBenchBins(opts, { needCli: opts.driver !== 'api' });
  const baseTemp = opts.workDir ? (mkdirSync(opts.workDir, { recursive: true }), realpathSync(opts.workDir)) : realpathSync(tmpdir());
  const workDir = realpathSync(mkdtempSync(join(baseTemp, 'moonhub-replay-')));
  const reposMount = join(workDir, 'repos'), repoName = opts.repo ? basename(opts.repo, '.git') : 'synth-replay';
  let ctx;

  try {
    const synthTotal = opts.mode === 'team' ? opts.commits + opts.openPrs + 4 : opts.commits + 6;
    const sourceDir = opts.repo ? realpathSync(opts.repo) : fastImport(workDir, 'synthetic-source', () => {
      const t0 = 1700000000, out = [commitHeader('refs/heads/master', 1, t0, 'Base commit'), `M 100644 inline README.md\n${blobData('# Replay Base\n')}`];
      const langs = [
        ['tsx', n => `export function App${n}({ n = ${n} }: { n?: number }) {\n  return <main>step {n}</main>;\n}\n`],
        ['ts', n => `export const compute${n} = (x: number): number => x + ${n};\n`],
        ['rs', n => `pub fn eval_${n}(x: i64) -> i64 { x + ${n} }\n`],
        ['py', n => `def eval_step_${n}(x: int) -> int:\n    return x + ${n}\n`],
        ['go', n => `package pkg\n\nfunc Eval${n}(x int) int { return x + ${n} }\n`],
      ];
      for (let w = 0; w < 30; w++) out.push(`M 100644 inline .github/workflows/ci-${String(w).padStart(2, '0')}.yml\n${blobData(`name: CI ${w}\non:\n  push:\n    branches: [master]\n  workflow_dispatch:\njobs:\n  check:\n    runs-on: ubuntu-latest\n    steps:\n      - run: echo ${w}\n`)}`);
      for (let i = 0; i < Math.max(40, synthTotal + 2); i++) out.push(`M 100644 inline src/mod_${i}.mbt\n${blobData(`pub fn fn_${i}(x : Int) -> Int { x + ${i} }\n`)}`);
      for (let c = 2; c <= synthTotal; c++) {
        const [ext, lfn] = langs[c % langs.length], lp = `src/feat_${c}.${ext}`, dev = `dev_${(c % 12) + 1}`;
        out.push(`commit refs/heads/master\nmark :${c}\nauthor ${dev} <${dev}@bench.invalid> ${t0 + c * 60} +0000\ncommitter Bench <bench@moonhub.invalid> ${t0 + c * 60} +0000\n${blobData(`Update module ${c} and ${lp} in step ${c - 1}\n\nDetails for step ${c - 1}.`)}from :${c - 1}\n`,
          `M 100644 inline ${lp}\n${blobData(lfn(c - 1))}`,
          `M 100644 inline src/mod_${c}.mbt\n${blobData(`///| Step ${c - 1}\npub fn fn_${c}(x : Int) -> Int {\n  x + ${c}\n}\n`)}`);
      }
      return out.join('') + 'done\n';
    }).src;

    if (opts.mode === 'team') {
      await runTeamReplay(opts, { serverBin, workerBin, cliBin, assetsDir, sourceDir, workDir, reposMount, repoName });
      return;
    }

    const serverRepoDir = join(reposMount, 'bench', `${repoName}.git`);
    const { defaultBranch, baseSha, commits } = selectReplayWindow(sourceDir, opts.commits);
    console.log(`Prepared replay window on ${repoName} (${defaultBranch}): base=${baseSha.slice(0, 10)}, commits=${commits.length}, mode=${opts.mode}, driver=${opts.driver}`);
    const gitBefore = cloneServerRepo(sourceDir, serverRepoDir, defaultBranch, baseSha, opts.maintenance);

    ctx = await startBenchServer({ reposMount, repoDefs: [{ name: repoName, defaultBranch }], serverBin, workerBin, assetsDir, maintenanceEnabled: opts.maintenance, workDir });
    const { server, baseUrl, repoIds, token, authHeaders, spaHeaders } = ctx;
    const benchUser = { nameKey: 'bench', token };
    const bodyFile = join(workDir, 'mr-body.md'), commentFile = join(workDir, 'mr-comment.md');
    const { api, cli, op, pushRef, inspectDiff } = makeRepoClients({ baseUrl, owner: 'bench', repoName, workDir, cliBin, pushGitDir: sourceDir });

    const blobFile = pickBlobFile(serverRepoDir, baseSha);
    const blobPath = `/bench/${repoName}/blob/${defaultBranch}/${encodeURIComponent(blobFile)}`;
    const stopMonitor = startBgMonitor(server, baseUrl, [
      { path: `/bench/${repoName}`, headers: authHeaders }, { path: `/bench/${repoName}`, headers: spaHeaders },
      { path: `/bench/${repoName}/commits`, headers: authHeaders }, { path: `/bench/${repoName}/-/browse/refs?page=1`, headers: authHeaders },
      { path: blobPath, headers: authHeaders }, { path: `${blobPath}?download=1`, headers: authHeaders },
      { path: `/bench/${repoName}/-/browse/${baseSha}/count?repo_id=${repoIds[repoName]}`, headers: authHeaders },
    ], opts.bgReaders, { cancelDownloadTarget: { path: `${blobPath}?download=1`, headers: authHeaders } });

    const stageSamples = Object.fromEntries(['git_push', 'mr_create', 'mr_diff_manifest', 'mr_diff_file', 'mr_view', 'mr_comment', 'mr_merge_submit', 'mr_merge_wait', 'cli_repo_log', 'post_write_home_html'].map(k => [k, []]));
    const commitRecords = [], errors = [], replayStart = performance.now();

    for (const c of commits) {
      const driver = opts.driver === 'mixed' ? (c.index % 2 === 1 ? 'cli' : 'api') : opts.driver;
      const cStart = performance.now(), rec = { index: c.index, sha: c.sha, subject: c.subject, filesChanged: c.filesChanged, driver };
      try {
        if (opts.mode === 'push') {
          stageSamples.git_push.push(rec.pushMs = await pushRef(benchUser, c.sha, `refs/heads/${defaultBranch}`));
        } else {
          const branch = `replay/pr-${String(c.index).padStart(4, '0')}`;
          stageSamples.git_push.push(rec.pushMs = await pushRef(benchUser, c.sha, `refs/heads/${branch}`));
          if (driver === 'cli') writeFileSync(bodyFile, c.body);
          const created = await op(driver, benchUser, ['mr', 'create', '--title', c.subject, '--source', branch, '--target', defaultBranch, '--body-file', bodyFile], 'POST', '/mrs', { title: c.subject, source: branch, target: defaultBranch, description: c.body });
          stageSamples.mr_create.push(rec.createMs = created.ms);
          const num = (rec.mrNumber = String(created.data.number)), ver = String(created.data.version ?? '1');
          await inspectDiff(driver, benchUser, num, ver, stageSamples, rec);
          const viewed = await op(driver, benchUser, ['mr', 'view', num], 'GET', `/mrs/${num}`);
          stageSamples.mr_view.push(rec.viewMs = viewed.ms);
          const editVer = String(viewed.data.mr?.edit_version ?? created.data.edit_version ?? '1');
          if (opts.commentEvery > 0 && c.index % opts.commentEvery === 0) {
            const text = `Replay verification comment on MR !${num} (${c.sha.slice(0, 10)}).`;
            if (driver === 'cli') writeFileSync(commentFile, text);
            stageSamples.mr_comment.push((await op(driver, benchUser, ['mr', 'comment', num, '--version', ver, '--body-file', commentFile], 'POST', `/mrs/${num}/comment`, { version: ver, body: text })).ms);
          }
          stageSamples.mr_merge_submit.push(rec.mergeSubmitMs = (await op(driver, benchUser, ['mr', 'merge', num, '--version', ver, '--edit-version', editVer], 'POST', `/mrs/${num}/merge`, { version: ver, edit_version: editVer })).ms);
          stageSamples.mr_merge_wait.push(rec.mergeWaitMs = await waitMrMerged(n => api(benchUser, 'GET', `/mrs/${n}`), num));
          if (driver === 'cli' && c.index % 5 === 0) stageSamples.cli_repo_log.push((await cli(benchUser, ['repo', 'log', '--ref', defaultBranch])).ms);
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

    const { rss, bgRead } = await stopMonitor();
    const driverBreakdown = Object.fromEntries(['cli', 'api'].flatMap(drv => {
      const ds = commitRecords.filter(r => !r.error && r.driver === drv);
      const p50 = k => summarizeSamples(ds.map(d => d[k]).filter(v => v != null)).p50;
      return ds.length ? [[drv, { count: ds.length, createP50: p50('createMs'), diffManifestP50: p50('diffManifestMs'), diffFileP50: p50('diffFileMs'), viewP50: p50('viewMs'), mergeSubmitP50: p50('mergeSubmitMs'), mergeWaitP50: p50('mergeWaitMs') }]] : [];
    }));
    finishReplayReport(opts, {
      timestamp: new Date().toISOString(), repoName, defaultBranch, baseSha, mode: opts.mode, driver: opts.driver,
      maintenance: opts.maintenance, bgReaders: opts.bgReaders, planned: commits.length,
      replayed: commitRecords.filter(r => !r.error).length, failed: errors.length, totalMs: Math.round(performance.now() - replayStart),
      rss, gitBefore, gitAfter: gitStorageStats(serverRepoDir),
      stages: Object.fromEntries(Object.entries(stageSamples).map(([k, v]) => [k, summarizeSamples(v)])), driverBreakdown,
      bgRead, commits: commitRecords, errors,
    });
  } finally {
    await ctx?.stop();
    rmSync(workDir, { recursive: true, force: true });
  }
}

if (process.argv[1] && realpathSync(process.argv[1]) === realpathSync(fileURLToPath(import.meta.url))) await main();
