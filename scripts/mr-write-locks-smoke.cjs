// Exercise the real SSH forced command and Git receive-pack without an sshd.
// The pre-receive hook waits on a FIFO while SSH owns the name write lock.
// Set MOONHUB_BASELINE_BINARY for 20 samples per build and system call traces.
// Set MOONHUB_BENCHMARK_BROWSER=1 to time the visible MR heading with Playwright.
const assert = require('node:assert/strict');
const { execFileSync, spawn } = require('node:child_process');
const { createHash, randomBytes } = require('node:crypto');
const fs = require('node:fs');
const net = require('node:net');
const os = require('node:os');
const path = require('node:path');
const { createTestDatabase, migrateTestDatabase, PostgresFixture } = require('./fixtures/postgres.cjs');

const root = path.resolve(__dirname, '..');
const binary = process.env.MOONHUB_BINARY || path.join(root, '_build/native/debug/build/hackwaly/moonhub_server/moonhub_server.exe');
const baseline = process.env.MOONHUB_BASELINE_BINARY;
const samples = baseline ? 20 : 1;
const measureBrowser = process.env.MOONHUB_BENCHMARK_BROWSER === '1';
const workers = new Set();
const delay = ms => new Promise(resolve => setTimeout(resolve, ms));
const quote = s => "'" + s.replaceAll("'", "'\\''") + "'";

async function until(test, failure) {
  const deadline = performance.now() + 15000;
  do {
    if (await test()) return;
    await delay(10);
  } while (performance.now() < deadline);
  throw new Error(failure);
}

function launch(program, args, env) {
  const child = spawn(program, args, { cwd: root, env, detached: true, stdio: ['ignore', 'pipe', 'pipe'] });
  workers.add(child);
  child.output = '';
  for (const stream of [child.stdout, child.stderr]) {
    stream.on('data', chunk => { child.output += chunk; });
  }
  child.done = new Promise((resolve, reject) => {
    child.once('error', reject);
    child.once('close', status => { workers.delete(child); resolve(status); });
  });
  return child;
}

function traceLocks(trace, directory, windows) {
  const metrics = {};
  const held = new Map();
  const unfinished = new Map();
  const prefix = directory + '/.locks/repositories/';
  let mergeBase = 0;
  let mergeTree = 0;
  for (const line of trace.split('\n')) {
    const parts = /^(\d+)\s+(\d+\.\d+) (.*)$/.exec(line);
    if (!parts) continue;
    const [, pid, epoch, body] = parts;
    let time = Number(epoch) * 1000;
    let call = body;
    if (call.endsWith('<unfinished ...>')) {
      unfinished.set(pid, [time, call.slice(0, -16)]);
      continue;
    }
    const resumed = /^<\.\.\. \w+ resumed>(.*)$/.exec(call);
    if (resumed && unfinished.has(pid)) {
      const [start, earlier] = unfinished.get(pid);
      unfinished.delete(pid);
      time = start;
      call = earlier.trimEnd() + resumed[1];
    }
    if (time >= windows.burstStart && time <= windows.burstEnd && call.startsWith('execve(')) {
      if (call.includes('"merge-base", "--all"')) mergeBase += 1;
      if (call.includes('"merge-tree", "--write-tree"')) mergeTree += 1;
    }
    const lock = /^flock\((\d+)<([^>]+)>, (LOCK_[A-Z]+(?:\|LOCK_NB)?)\)\s+= 0 <([\d.]+)>/.exec(call);
    if (!lock || !lock[2].startsWith(prefix)) continue;
    const [, fd, filename, mode, seconds] = lock;
    // Web's async threads share file descriptors. SSH is traced in a separate file.
    const key = filename + ':' + fd;
    const complete = time + Number(seconds) * 1000;
    if (mode === 'LOCK_UN') {
      if (held.has(key)) {
        const [caller, started, wait] = held.get(key);
        metrics[caller] ??= { wait: [], hold: [] };
        metrics[caller].wait.push(wait);
        metrics[caller].hold.push(Math.max(0, time - started));
        held.delete(key);
      }
    } else {
      const caller = windows.ssh ? 'ssh_receive' :
        time >= windows.burstStart && time <= windows.burstEnd ? 'burst_web_process' :
        windows.pages.some(([start, end]) => time >= start && time <= end) ? 'mr_detail_sample_window' : 'other_web';
      held.set(key, [caller, complete, complete - time]);
    }
  }
  const summary = {};
  for (const [caller, times] of Object.entries(metrics)) {
    summary[caller] = { acquisitions: times.wait.length, waitP95Ms: p95(times.wait), holdP95Ms: p95(times.hold) };
  }
  return { locks: summary, mergeBase, mergeTree };
}

function p95(list) {
  const sorted = [...list].sort((a, b) => a - b);
  return sorted.length ? Number(sorted[Math.ceil(sorted.length * 0.95) - 1].toFixed(1)) : null;
}

async function fixture(label, executable) {
  const temporary = fs.mkdtempSync(path.join(os.tmpdir(), `moonhub-mr-${label}-`));
  const repos = path.join(temporary, 'repos');
  const gitDir = path.join(repos, 'root/demo.git');
  const lockPath = path.join(repos, '.locks/repositories', createHash('sha256').update('root/demo').digest('hex') + '.lock');
  const checkout = path.join(temporary, 'checkout');
  const hooks = path.join(temporary, 'hooks');
  const gate = path.join(temporary, 'gate');
  const ready = path.join(temporary, 'ready');
  const pause = path.join(temporary, 'pause');
  const committed = path.join(temporary, 'committed');
  const traceWeb = path.join(temporary, 'web.trace');
  const traceSsh = path.join(temporary, 'ssh.trace');
  const passwordFile = path.join(temporary, 'password');
  const password = randomBytes(24).toString('hex');
  fs.writeFileSync(passwordFile, password, { mode: 0o600 });
  const env = {
    ...process.env, MOONHUB_POSTGRES_CONFIG: createTestDatabase(), MOONHUB_BIN: executable,
    MOONHUB_REPO_ROOT: repos, MOONHUB_HOOKS_PATH: hooks, MAIL_OUTBOX_DIR: path.join(temporary, 'mail'),
    MOONHUB_DIFF_WORKER: process.env.MOONHUB_DIFF_WORKER || path.join(root, '_build/native/debug/build/hackwaly/moonhub_server/cmd/moonhub-diff-worker/moonhub-diff-worker.exe'),
    GIT_SSH_VARIANT: 'simple',
  };
  const traceArgs = ['-f', '-ttt', '-T', '-y', '-e', 'trace=flock,execve'];
  const run = (command, args, options = {}) => execFileSync(command, args, {
    cwd: root, env, encoding: 'utf8', timeout: 30000, stdio: ['pipe', 'pipe', 'pipe'], ...options,
  }).trim();
  const git = (...args) => run('git', ['-C', checkout, ...args]);
  const db = f => {
    const connection = new PostgresFixture(env.MOONHUB_POSTGRES_CONFIG);
    try { return f(connection); } finally { connection.close(); }
  };
  const current = () => db(c => c.query('SELECT m.current_version::int AS version, v.source_sha AS sha FROM merge_request m JOIN merge_revision v ON v.merge_request_id=m.id AND v.version=m.current_version WHERE m.number=1').rows[0]);
  const listener = net.createServer();
  await new Promise((resolve, reject) => {
    listener.once('error', reject);
    listener.listen(0, '127.0.0.1', resolve);
  });
  const port = listener.address().port;
  await new Promise(resolve => listener.close(resolve));
  let cookie = '';
  const request = async (route, fields) => {
    const response = await fetch(`http://127.0.0.1:${port}` + route, {
      method: fields ? 'POST' : 'GET', redirect: 'manual',
      headers: cookie ? { Cookie: cookie } : {}, body: fields ? new URLSearchParams(fields) : undefined,
      signal: AbortSignal.timeout(20000),
    });
    if (response.headers.get('set-cookie')) cookie = response.headers.get('set-cookie').split(';')[0];
    return { status: response.status, body: await response.text() };
  };
  fs.mkdirSync(repos);
  fs.mkdirSync(hooks);
  run('mkfifo', [gate]);
  fs.writeFileSync(path.join(hooks, 'pre-receive'), `#!/bin/sh
set -eu
"$MOONHUB_BIN" ssh-pre-receive "$MOONHUB_KEY_ID" "$MOONHUB_REPOSITORY"
if test -f ${quote(pause)}; then
  printf ready > ${quote(ready)}
  read -r release < ${quote(gate)}
fi
`, { mode: 0o700 });
  fs.writeFileSync(path.join(hooks, 'reference-transaction'), `#!/bin/sh
set -eu
"$MOONHUB_BIN" ssh-ref-transaction "$MOONHUB_KEY_ID" "$MOONHUB_REPOSITORY" "$MOONHUB_PUSH_ID" "$1"
if test "$1" = committed; then date +%s%N >> ${quote(committed)}; fi
`, { mode: 0o700 });
  if (label === 'after') migrateTestDatabase(executable, env.MOONHUB_POSTGRES_CONFIG);
  const webArgs = [repos, '--assets', path.join(root, 'assets'), '--host', '127.0.0.1', '--port', String(port),
    '--root-user', 'root', '--root-password-file', passwordFile];
  const web = baseline ? launch('strace', [...traceArgs, '-o', traceWeb, executable, ...webArgs], env) :
    launch(executable, webArgs, env);
  const detail = '/root/demo/merge-requests/1';
  const windows = { burstStart: Infinity, burstEnd: 0, pages: [] };
  let browser;
  let browserPage;
  const firstView = [];
  const freshness = [];
  let reportGate;
  const peak = { pendingMergeRequests: 0, requestedMinusProcessed: 0, pipelineEvents: 0 };
  try {
    await until(async () => {
      assert.equal(web.exitCode, null, web.output);
      try { return (await request('/-/login')).status === 200; } catch { return false; }
    }, 'Web startup');
    assert.equal((await request('/-/login', { name_key: 'root', password })).status, 303);
    assert.equal((await request('/-/change-password', { new_password: password, confirm_password: password })).status, 303);
    run(executable, ['repo-create', 'root/demo']);
    const key = path.join(temporary, 'key');
    run('ssh-keygen', ['-q', '-t', 'ed25519', '-N', '', '-f', key]);
    const credential = run(executable, ['ssh-key-add', 'root'], { input: fs.readFileSync(key + '.pub') }).split('\t')[0];
    const ssh = path.join(temporary, 'ssh');
    const command = baseline ? ['strace', ...traceArgs, '-A', '-o', traceSsh, executable] : [executable];
    fs.writeFileSync(ssh, `#!/bin/sh
for request do :; done
export SSH_ORIGINAL_COMMAND="$request"
exec ${command.map(quote).join(' ')} ssh-serve ${quote(credential)}
`, { mode: 0o700 });
    env.GIT_SSH_COMMAND = quote(ssh);
    run('git', ['init', '-b', 'master', checkout]);
    git('config', 'user.name', 'MoonHub MR fixture');
    git('config', 'user.email', 'fixture@example.invalid');
    git('remote', 'add', 'origin', 'git@fixture:root/demo.git');
    fs.mkdirSync(path.join(checkout, '.github/workflows'), { recursive: true });
    fs.writeFileSync(path.join(checkout, '.github/workflows/fixture.yml'), 'on: {push: {branches: [feature]}}\njobs:\n  fixture:\n    runs-on: [self-hosted, linux]\n    steps:\n      - run: echo fixture\n');
    const change = message => {
      fs.writeFileSync(path.join(checkout, 'README.md'), message + '\n');
      git('add', '.');
      git('commit', '-qm', message);
      return git('rev-parse', 'HEAD');
    };
    change('target');
    git('push', 'origin', 'master');
    git('switch', '-c', 'feature');
    const initial = change('saved version');
    git('push', 'origin', 'feature');
    assert.equal(run('git', ['--git-dir=' + gitDir, 'rev-parse', 'feature']), initial);
    db(c => c.query('UPDATE repository SET pipeline_push_enabled=TRUE'));
    const form = await request('/root/demo/merge-requests/new');
    assert.equal(form.status, 200, form.body);
    const csrf = form.body.match(/name="csrf_token" value="([^"]+)"/)[1];
    const created = await request('/root/demo/merge-requests', {
      csrf_token: csrf, title: 'Fixture comparison', source: 'feature', target: 'master', draft: 'on',
    });
    assert.equal(created.status, 303, web.output || created.body.slice(0, 500));
    assert.deepEqual(current(), { version: 1, sha: initial });

    if (measureBrowser) {
      const { chromium } = require(require.resolve('playwright', { paths: [path.join(root, 'js')] }));
      browser = await chromium.launch({ headless: true, executablePath: process.env.PLAYWRIGHT_CHROMIUM_EXECUTABLE_PATH });
      browserPage = await browser.newPage();
      const separator = cookie.indexOf('=');
      await browserPage.context().addCookies([{
        name: cookie.slice(0, separator), value: cookie.slice(separator + 1), url: `http://127.0.0.1:${port}`,
      }]);
    }

    const push = () => launch('git', ['-C', checkout, 'push', 'origin', 'feature'], env);
    const commits = [];
    const lastReceipt = () => Number(fs.readFileSync(committed, 'utf8').trim().split('\n').at(-1)) / 1e6;
    const view = async () => {
      const start = performance.timeOrigin + performance.now();
      if (browserPage) {
        const result = await browserPage.goto(`http://127.0.0.1:${port}` + detail, { waitUntil: 'domcontentloaded' });
        assert.equal(result.status(), 200, web.output);
        await browserPage.locator('h1').filter({ hasText: 'Fixture comparison' }).waitFor();
      } else {
        const result = await request(detail);
        assert.equal(result.status, 200, web.output || result.body.slice(0, 500));
        assert.match(result.body, /Fixture comparison/);
      }
      const end = performance.timeOrigin + performance.now();
      firstView.push(end - start);
      windows.pages.push([start, end]);
    };
    for (let index = 0; index < samples; index++) {
      const sha = change('measured push ' + index);
      commits.push(sha);
      if (index === 0) {
        fs.writeFileSync(pause, '');
        const paused = push();
        await until(() => fs.existsSync(ready), 'receive-pack did not enter the pre-receive barrier');
        try {
          run('flock', ['-n', '-E', '38', lockPath, 'true']);
          assert.fail('pre-receive did not hold the repository name lock');
        } catch (error) {
          assert.equal(error.status, 38);
        }
        const beforeGate = performance.now();
        const pages = Promise.all([
          request('/root/demo'),
          view(),
          request(detail + '/diff?version=1'),
        ]);
        if (label === 'before') {
          // The baseline readers queue on the name lock. Give each request time
          // to enter admission, then release the same receive-pack barrier.
          await delay(250);
          fs.writeFileSync(gate, 'release\n');
        }
        const [browse, , diff] = await pages;
        assert.equal(browse.status, 200, web.output || browse.body.slice(0, 500));
        assert.equal(diff.status, 200, web.output || diff.body.slice(0, 500));
        assert.match(diff.body, /README\.md/);
        reportGate = performance.now() - beforeGate;
        if (label !== 'before') {
          assert.equal(paused.exitCode, null);
          assert.equal(current().sha, initial);
          fs.writeFileSync(gate, 'release\n');
        }
        assert.equal(await paused.done, 0, paused.output);
        fs.rmSync(pause);
      } else {
        const pending = push();
        assert.equal(await pending.done, 0, pending.output);
        await view();
      }
      if (label === 'before' && current().sha !== sha) await view();
      await until(() => current().sha === sha, 'the new comparison did not publish');
      freshness.push(Date.now() - lastReceipt());
    }

    windows.burstStart = Date.now();
    const burstViews = [];
    for (let index = 0; index < 8; index++) {
      const sha = change('burst push ' + index);
      commits.push(sha);
      const pending = push();
      assert.equal(await pending.done, 0, pending.output);
      burstViews.push(request(detail).then(page => assert.equal(page.status, 200, web.output)));
      db(c => {
        const eventQueue = c.query("SELECT COUNT(*)::int AS n FROM repository_ref_event WHERE state IN ('prepared','committed','ready')").rows[0].n;
        peak.pipelineEvents = Math.max(peak.pipelineEvents, eventQueue);
        if (label !== 'before') {
          const queue = c.query('SELECT comparison_requested - comparison_processed AS n FROM merge_request WHERE number=1').rows[0].n;
          peak.pendingMergeRequests = Math.max(peak.pendingMergeRequests, Number(queue > 0));
          peak.requestedMinusProcessed = Math.max(peak.requestedMinusProcessed, queue);
        }
      });
    }
    await Promise.all(burstViews);
    if (label === 'before' && current().sha !== commits.at(-1)) await view();
    await until(() => current().sha === commits.at(-1), 'the comparison did not converge after the burst');
    await until(() => db(c => c.query('SELECT COUNT(*)::int AS n FROM pipeline_run WHERE trigger_event_id IS NOT NULL').rows[0].n) === commits.length,
      'an eligible push did not get its own pipeline run');
    assert.deepEqual(db(c => c.query('SELECT commit_sha AS sha FROM pipeline_run WHERE trigger_event_id IS NOT NULL ORDER BY trigger_event_id').rows.map(row => row.sha)), commits);
    windows.burstEnd = Date.now();
    const report = { label, firstViewMode: measureBrowser ? 'visible_heading' : 'html_response', firstViewSamples: firstView.length, firstViewP95Ms: p95(firstView),
      freshnessSamples: freshness.length, refReceiptToVisibleP95Ms: p95(freshness), peak,
      gatedPagesMs: Number(reportGate.toFixed(1)), eligiblePushes: commits.length, pipelineRuns: commits.length };
    if (baseline) {
      report.webTrace = traceLocks(fs.readFileSync(traceWeb, 'utf8'), repos, windows);
      report.sshTrace = traceLocks(fs.readFileSync(traceSsh, 'utf8'), repos, { ...windows, ssh: true });
    }
    console.log(JSON.stringify(report));
  } finally {
    await browser?.close();
    for (const child of workers) {
      try { process.kill(-child.pid, 'SIGTERM'); } catch (error) { if (error.code !== 'ESRCH') throw error; }
    }
    await Promise.allSettled([...workers].map(child => child.done));
    fs.rmSync(temporary, { recursive: true, force: true });
  }
}

(async () => {
  assert.equal(process.platform, 'linux');
  if (baseline) await fixture('before', baseline);
  await fixture('after', binary);
})().catch(error => {
  console.error(error);
  process.exitCode = 1;
});
