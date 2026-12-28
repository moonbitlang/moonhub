const { createTestDatabase, migrateTestDatabase } = require('./fixtures/postgres.cjs');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const net = require('node:net');
const { randomBytes } = require('node:crypto');
const { execFileSync, spawn } = require('node:child_process');
const { chromium } = require('../js/node_modules/playwright');

const root = path.resolve(__dirname, '..');
const output = process.env.MOONHUB_SCREENSHOT_DIR || path.join(root, '_build', 'pipeline-logs-browser');
const temp = fs.mkdtempSync(path.join(os.tmpdir(), 'moonhub-pipeline-logs-'));
const binary = process.env.MOONHUB_BINARY || path.join(root, '_build/native/debug/build/hackwaly/moonhub_server/moonhub_server.exe');
const env = { ...process.env, MOONHUB_DIFF_WORKER: process.env.MOONHUB_DIFF_WORKER || path.join(root, '_build/native/debug/build/hackwaly/moonhub_server/cmd/moonhub-diff-worker/moonhub-diff-worker.exe'), MOONHUB_POSTGRES_CONFIG: createTestDatabase({ previewDir: temp }), MAIL_OUTBOX_DIR: path.join(temp, 'mail') };
const password = randomBytes(24).toString('hex');
let server, browser, base, cookie, keep = false;
const errors = [];

async function form(route, fields) {
  const response = await fetch(base + route, {
    method: 'POST', redirect: 'manual', headers: cookie ? { Cookie: cookie } : {},
    body: new URLSearchParams(fields), signal: AbortSignal.timeout(10000),
  });
  if (response.headers.get('set-cookie')) cookie = response.headers.get('set-cookie').split(';')[0];
  await response.text();
  assert.equal(response.status, 303);
}

const { enrollVmWorker, readyVmWorker } = require('./fixtures/vm-worker.cjs');

async function api(route, token, fields = {}) {
  const response = await fetch(base + '/-/runner-api/v1' + route, {
    method: 'POST', headers: { Authorization: `Bearer ${token}`, 'Content-Type': 'application/json' },
    body: JSON.stringify({ version: 1, ...fields }), signal: AbortSignal.timeout(10000),
  });
  const body = await response.json();
  assert.equal(response.status, 200, JSON.stringify(body));
  return body;
}

async function context(options = {}) {
  const context = await browser.newContext(options);
  const split = cookie.indexOf('=');
  await context.addCookies([{ name: cookie.slice(0, split), value: cookie.slice(split + 1), url: base }]);
  context.on('page', page => {
    page.setDefaultTimeout(10000);
    page.on('pageerror', error => errors.push(error.message));
  });
  return context;
}

async function dispatch(page) {
  await page.goto(base + '/root/demo/pipelines/new');
  await page.getByLabel('Branch', { exact: true }).selectOption('main');
  await page.getByLabel('Workflow', { exact: true }).selectOption('.github/workflows/build.yml');
  await page.getByRole('button', { name: 'Run workflow', exact: true }).click();
  await page.waitForURL(/\/pipelines\/\d+$/);
  return new URL(page.url()).pathname;
}

async function main() {
  fs.mkdirSync(output, { recursive: true });
  fs.mkdirSync(path.join(temp, 'repos'));
  fs.writeFileSync(path.join(temp, 'password'), password, { mode: 0o600 });
  const listener = net.createServer();
  await new Promise((resolve, reject) => { listener.once('error', reject); listener.listen(0, '127.0.0.1', resolve); });
  const port = listener.address().port;
  await new Promise(resolve => listener.close(resolve));
  base = `http://127.0.0.1:${port}`;
  const serverLog = fs.openSync(path.join(output, 'server.log'), 'w', 0o600);
  migrateTestDatabase(binary, env.MOONHUB_POSTGRES_CONFIG);
  server = spawn(binary, [path.join(temp, 'repos'), '--assets', path.join(root, 'assets'), '--host', '127.0.0.1', '--port', String(port), '--root-user', 'root', '--root-password-file', path.join(temp, 'password')], {
    cwd: temp, env, detached: true, stdio: ['ignore', serverLog, serverLog],
  });
  fs.closeSync(serverLog);
  let ready = false;
  for (let i = 0; i < 100; i++) {
    if (server.exitCode !== null) throw new Error(fs.readFileSync(path.join(output, 'server.log'), 'utf8'));
    try { ready = (await fetch(base + '/-/login')).ok; } catch {}
    if (ready) break;
    await new Promise(resolve => setTimeout(resolve, 100));
  }
  assert.ok(ready, 'local test server never started');
  await form('/-/login', { name_key: 'root', password });
  await form('/-/change-password', { new_password: password, confirm_password: password });
  const cli = args => execFileSync(binary, args, { cwd: temp, env, stdio: 'pipe' });
  cli(['repo-create', 'root/demo']);
  const git = (args, input) => execFileSync('git', ['--git-dir=' + path.join(temp, 'repos/root/demo.git'), '-c', 'user.name=Preview', '-c', 'user.email=preview@example.invalid', ...args], { input, encoding: 'utf8' }).trim();
  const workflow = 'name: Continuous integration\nrun-name: Verify the Actions run experience\non: workflow_dispatch\njobs:\n' + ['build', 'lint'].map(job =>
    `  ${job}:\n    name: ${job === 'build' ? 'Build and test' : 'Code quality'}\n    runs-on: [self-hosted, linux]\n    steps:\n      - id: setup\n        name: Prepare workspace\n        run: echo setup\n      - id: check\n        name: Run checks\n        run: echo preview\n      - id: report\n        name: Publish report\n        run: echo report\n`).join('') + `  deploy:\n    name: Deploy preview\n    needs: [build, lint]\n    runs-on: [self-hosted, linux]\n    steps: [{id: deploy, name: Deploy application, run: echo deploy}]\n`;
  const blob = git(['hash-object', '-w', '--stdin'], workflow);
  const workflows = git(['mktree'], `100644 blob ${blob}\tbuild.yml\n`);
  const github = git(['mktree'], `040000 tree ${workflows}\tworkflows\n`);
  const tree = git(['mktree'], `040000 tree ${github}\t.github\n`);
  const commit = git(['commit-tree', tree, '-m', 'Log refresh preview']);
  git(['update-ref', 'refs/heads/main', commit]);
  const providers = await Promise.all(['build', 'lint'].map(async name => {
    const token = randomBytes(32).toString('hex');
    const file = path.join(temp, name + '-token');
    fs.writeFileSync(file, token, { mode: 0o600 });
    cli(['pipeline-provider-create', '--name', name, '--token-file', file, '--repositories', 'root/demo']);
    return enrollVmWorker(api, name, token);
  }));
  browser = await chromium.launch({ headless: true, executablePath: process.env.PLAYWRIGHT_CHROMIUM_EXECUTABLE_PATH });
  const setup = await context();
  const setupPage = await setup.newPage();
  const route = await dispatch(setupPage);
  const attempts = [];
  const setupLogs = [
    { text: '\x1b[1;31mPreparing workspace\r\nWorkspace ready\x1b[m\n\x1b[', stream: 'stdout' },
    { text: 'Checking environment\n', stream: 'stderr' },
    { text: '32m\x9d8;;https://', stream: 'stdout' },
    { text: 'example.org\x9cEnvironment ready\x9bm\n', stream: 'stdout' },
  ];
  async function step(attempt, step_id, state, exit_code = 0) { await api(attempt.endpoint + '/steps', attempt.token, { step_id, state, exit_code }); }
  async function log(attempt, text, step_id = 'check', stream = 'stdout') { await api(attempt.endpoint + '/logs', attempt.token, { sequence: String(++attempt.sequence), step_id, stream, text }); }
  for (const provider of providers) {
    const token = randomBytes(32).toString('hex');
    const { assignment } = await api('/claims', provider, { assignment_version:20,capabilities:['scripts','actions','checkout','moonbit','oidc','api','dependencies','secrets','reports','containers'], request_id: randomBytes(16).toString('hex'), attempt_token: token });
    assert.ok(assignment);
    const attempt = { token, endpoint: '/attempts/' + assignment.attempt_id, sequence: 0, execution: randomBytes(16).toString('hex') };
    await api(attempt.endpoint + '/start', token, { execution_id: attempt.execution });
    await log(attempt, 'Runner connected.\n', '');
    await step(attempt, 'setup', 'running');
    for (const { text, stream } of setupLogs) await log(attempt, text, 'setup', stream);
    await step(attempt, 'setup', 'success');
    await step(attempt, 'check', 'running');
    await log(attempt, Array.from({ length: 220 }, (_, i) => `preview log line ${i}\n`).join(''));
    attempts.push(attempt);
  }
  await setup.close();
  const active = attempts[0];
  for (const width of [1440, 1280, 900, 390]) {
    // Keep both simulated runners leased while checking multiple viewports.
    for (const attempt of attempts) await api(attempt.endpoint + '/heartbeat', attempt.token);
    const ctx = await context({ viewport: { width, height: 900 }, permissions: ['clipboard-read', 'clipboard-write'] });
    const page = await ctx.newPage();
    const requests = [];
    let navigations = 0;
    page.on('request', request => {
      if (request.isNavigationRequest() && request.frame() === page.mainFrame()) navigations++;
      if (request.url().startsWith(base + route + '/') && /\/live\/updates$|\/logs\?/.test(request.url())) requests.push(request.url());
    });
    const response = await page.goto(base + route);
    await page.waitForFunction(() => document.querySelector('[data-pipeline-run]').dataset.polling);
    assert.equal(response.headers()['refresh'], undefined);
    assert.equal(await page.locator('#app-sidebar').count(), 0, 'global sidebar crowds run navigation');
    assert.equal(await page.locator('[data-run-summary]').isVisible(), true, 'run URL should show Summary');
    assert.equal(await page.locator('[data-pipeline-job]:visible').count(), 0);
    assert.equal(await page.locator('[data-graph-job]').count(), 3);
    assert.ok((await page.locator('[data-run-summary]').textContent()).includes('Build and test'));
    assert.ok((await page.locator('[data-run-summary]').textContent()).includes('Deploy preview'));
    await page.screenshot({ path: path.join(output, `summary-running-${width}.png`), fullPage: true });
    const navigation = page.locator('.run-navigation');
    const toggle = page.locator('.run-navigation > summary');
    const jobLinks = navigation.locator('.job-navigation [data-job-select]');
    assert.equal(await navigation.evaluate(e => e.open), width > 900, 'initial run navigation state');
    if (width === 900) {
      await page.setViewportSize({ width: 901, height: 900 });
      await page.locator('.run-navigation[open]').waitFor();
      await jobLinks.first().focus();
      await page.setViewportSize({ width: 900, height: 900 });
      await page.locator('.run-navigation:not([open])').waitFor();
      assert.ok(await toggle.evaluate(e => e === document.activeElement), 'resize hid the focused link');
    }
    async function selectJob(index) {
      if (width <= 900 && !await navigation.evaluate(e => e.open)) await toggle.click();
      await jobLinks.nth(index).click();
    }
    await selectJob(0);
    if (width === 900) {
      assert.equal(await navigation.evaluate(e => e.open), false, 'job selection should close navigation');
      assert.ok(await toggle.evaluate(e => e === document.activeElement), 'job selection hid the focused link');
    }
    const job = page.locator('[data-pipeline-job]').nth(0);
    const check = job.locator('[data-step-id="check"]');
    const prepare = job.locator('[data-step-id="setup"]');
    const panel = job.locator('.pipeline-logs');
    assert.equal(await job.isVisible(), true);
    assert.equal(await check.evaluate(e => e.open), true, 'running step should expand');
    assert.equal(await prepare.evaluate(e => e.open), false, 'successful step should collapse');
    await prepare.locator('summary').click();
    assert.equal(await check.evaluate(e => e.open), true, 'opening a step collapsed another step');
    const setupRows = prepare.locator('[data-line-text]');
    await setupRows.nth(3).waitFor();
    const setupText = ['Preparing workspace\n', 'Workspace ready\n', 'Checking environment\n', 'Environment ready\n'];
    assert.deepEqual(await setupRows.allTextContents(), setupText);
    assert.deepEqual(await setupRows.locator('span').evaluateAll(spans => spans.map(span => {
      const style = getComputedStyle(span);
      return [style.color, style.fontWeight];
    })), [['rgb(164, 14, 38)', '700'], ['rgb(164, 14, 38)', '700'], ['rgb(17, 99, 41)', '400']]);
    assert.ok(await check.locator('pre').evaluate(e => e.scrollHeight <= e.clientHeight + 1), 'nested vertical scroll');
    assert.equal(await page.evaluate(() => document.documentElement.scrollWidth > innerWidth), false);
    await page.evaluate(() => { window.originalLog = document.querySelector('[data-pipeline-job] .pipeline-logs'); window.scrollTo(0, 180); });
    await log(active, `new output ${width} <script>window.logExecuted=true</script>\n`);
    await page.waitForFunction(text => document.querySelector('[data-pipeline-job] [data-step-id="check"] pre').textContent.includes(text), `new output ${width}`);
    assert.equal(await page.evaluate(() => window.scrollY), 180, 'polling reset reading position');
    assert.equal(await page.evaluate(() => window.logExecuted), undefined);
    assert.equal(await page.evaluate(() => window.originalLog === document.querySelector('[data-pipeline-job] .pipeline-logs')), true);
    // Search only expanded steps; partial lines are joined across chunks.
    await log(active, 'split nee'); await log(active, `dle ${width} <b>literal</b>\n`);
    await page.waitForFunction(text => document.querySelector('[data-pipeline-job] [data-step-id="check"] pre').textContent.includes(text), `split needle ${width}`);
    const search = panel.getByPlaceholder('Search logs', { exact: true });
    if (width === 1440) {
      const serverPreview = await context({ javaScriptEnabled: false });
      const previewPage = await serverPreview.newPage();
      await previewPage.goto(page.url());
      assert.equal(await previewPage.locator('[data-step-id="setup"] pre').first().textContent(), setupText.join(''));
      await serverPreview.close();
      await log(active, 'ANSI split \x1b[');
      const ansiLine = check.locator('[data-line-text]').filter({ hasText: 'ANSI split' });
      await ansiLine.waitFor();
      assert.equal(await ansiLine.textContent(), 'ANSI split ');
      await log(active, '32mgreen\x1b[0m plain\x1b[2K\x1b]8;;https://');
      await ansiLine.getByText('green', { exact: true }).waitFor();
      assert.equal(await ansiLine.textContent(), 'ANSI split green plain');
      await log(active, 'example.org\x07 link\x1b]8;;\x07\n');
      await ansiLine.getByText('ANSI split green plain link', { exact: true }).waitFor();
      assert.equal(await ansiLine.textContent(), 'ANSI split green plain link\n');
      assert.equal(await ansiLine.locator('span').evaluate(span => getComputedStyle(span).color), 'rgb(17, 99, 41)');
      await search.fill('split green');
      assert.equal(await check.locator('mark[data-current]').textContent(), 'split green');
      await search.fill('32m');
      assert.equal(await panel.locator('[data-log-matches]').textContent(), '0/0');
      await panel.locator('.run-menu > summary').click();
      await panel.getByRole('button', { name: 'Copy expanded logs', exact: true }).click();
      await panel.getByText('Logs copied.', { exact: true }).waitFor();
      const copied = await page.evaluate(() => navigator.clipboard.readText());
      assert.ok(copied.includes('Preparing workspace\nWorkspace ready\n'));
      assert.ok(copied.includes('ANSI split green plain link\n'));
      assert.ok(!copied.includes('\x1b'));
      await panel.locator('.run-menu > summary').click();
      await log(active, '\x1b[43mANSI warning\x1b[m\n');
      const warning = check.getByText('ANSI warning', { exact: true });
      await warning.waitFor();
      assert.deepEqual(await warning.evaluate(span => {
        const style = getComputedStyle(span);
        return [style.color, style.backgroundColor];
      }), ['rgb(255, 255, 255)', 'rgb(99, 60, 1)']);
    }
    await search.fill(`needle ${width}`);
    assert.equal(await panel.locator('[data-log-matches]').textContent(), '1/1');
    await page.waitForResponse(r => r.url() === base + route + '/live/updates');
    assert.equal(await search.inputValue(), `needle ${width}`);
    assert.equal(await search.evaluate(e => e === document.activeElement), true, 'polling stole search focus');
    if (width > 900) assert.ok(await page.evaluate(() => document.querySelector('.job-navigation').getBoundingClientRect().top >= document.querySelector('.repository-tabs').getBoundingClientRect().bottom), 'sticky run navigation overlaps repository tabs');
    await page.screenshot({ path: path.join(output, `job-search-${width}.png`), fullPage: false });
    await check.locator('summary').click();
    await page.waitForFunction(() => document.querySelector('[data-pipeline-job] [data-log-matches]').textContent === '0/0');
    await check.locator('summary').click();
    await search.fill('preview log line');
    assert.equal(await panel.locator('[data-log-matches]').textContent(), '1/220');
    await panel.getByRole('button', { name: 'Next match', exact: true }).click();
    assert.equal(await panel.locator('[data-log-matches]').textContent(), '2/220');
    await search.fill('');
    // The SPA shell owns URL history for jobs, steps and line links.
    const permalink = check.locator('.log-line-number').nth(7);
    const url = await permalink.getAttribute('href');
    await permalink.click();
    assert.equal(new URL(page.url()).searchParams.get('line'), '8');
    await log(active, `permalink retained ${width}\n`);
    await page.waitForFunction(text => document.querySelector('[data-pipeline-job] [data-step-id="check"] pre').textContent.includes(text), `permalink retained ${width}`);
    assert.equal(await check.locator('[data-line="8"]').getAttribute('data-selected'), 'true');
    await page.reload();
    await page.waitForFunction(() => document.querySelector('[data-step-id="check"] .log-line[data-selected]'));
    assert.equal(await job.isVisible(), true);
    await page.screenshot({ path: path.join(output, `job-permalink-${width}.png`), fullPage: false });
    await selectJob(1); await page.goBack();
    await job.waitFor({ state: 'visible' });
    await page.goForward();
    await page.locator('[data-pipeline-job]').nth(1).waitFor({ state: 'visible' });
    await selectJob(0);
    await panel.locator('.run-menu > summary').click();
    await panel.locator('[data-log-follow]').check();
    await log(active, `follow tail ${width}\n`.repeat(20));
    await page.waitForFunction(text => document.querySelector('[data-pipeline-job] [data-step-id="check"] pre').textContent.includes(text), `follow tail ${width}`);
    assert.ok(await check.locator('pre').evaluate(e => e.getBoundingClientRect().bottom - innerHeight <= 40), 'follow lost tail');
    await page.mouse.wheel(0, -300);
    await page.waitForFunction(() => !document.querySelector('[data-pipeline-job] [data-log-follow]').checked);
    await page.evaluate(() => window.scrollTo(0, 0));
    await page.screenshot({ path: path.join(output, `job-running-${width}.png`), fullPage: false });
    if (width === 390) {
      // Reports refresh without replacing the mounted step logs or search control.
      await api(active.endpoint + '/reports', active.token, { execution_id: active.execution, report: { revision: 1, truncated: false, entries: [{step_id: 'check', summary: '## Test results\n\nAll checks passed. <script>window.reportUnsafe=true</script>', annotations: []}] } });
      await job.getByRole('heading', {name: 'Test results', exact: true}).waitFor();
      assert.equal(await page.evaluate(() => window.reportUnsafe), undefined);
      assert.equal(await check.evaluate(e => e.open), true);
      await page.screenshot({path: path.join(output, 'job-report-390.png'), fullPage: false});
      // Bounded rendering keeps full output available through window controls/search.
      const colorFlood = '\x1b[31mR\x1b[32mG'.repeat(600);
      for (let batch = 0; batch < 4; batch++) await log(active, colorFlood);
      await log(active, ' colored line end\n');
      const coloredLine = check.locator('[data-line-text]').filter({ hasText: 'colored line end' });
      await coloredLine.waitFor();
      assert.equal(await coloredLine.textContent(), 'RG'.repeat(2400) + ' colored line end\n');
      assert.ok(await check.locator('[data-line-text] > span').count() <= 4096);
      for (let batch=0;batch<6;batch++) await log(active, Array.from({length:400},(_,i)=>`long output ${batch*400+i}\n`).join(''));
      await log(active, 'End of long output.\n' + ' '.repeat(128) + '\n');
      await search.fill('long output 2399');
      await panel.locator('mark[data-current]').waitFor();
      assert.ok(await check.locator('[data-line]').count() <= 1200);
      await page.screenshot({ path: path.join(output, 'job-long-output-390.png'), fullPage: false });
      await search.fill('');
      await step(active, 'check', 'success');
      await step(active, 'report', 'running');
      await log(active, 'Report published\n', 'report');
      await step(active, 'report', 'success');
      await api(active.endpoint + '/complete', active.token, { conclusion: 'success', last_log_sequence: String(active.sequence) });
      await page.waitForFunction(() => document.querySelector('[data-pipeline-job] .pipeline-logs').dataset.logComplete === 'true');
      const count = requests.filter(url => url.includes(active.endpoint + '/logs')).length;
      for (let n = 0; n < 2; n++) await page.waitForResponse(r => r.url() === base + route + '/live/updates');
      assert.equal(requests.filter(url => url.includes(active.endpoint + '/logs')).length, count, 'completed job kept polling');
      await page.screenshot({ path: path.join(output, 'job-success-390.png'), fullPage: false });
      // Pause, finish with > 100 chunks and no trailing newline, then drain to EOF.
      await page.evaluate(() => { Object.defineProperty(document, 'hidden', { configurable: true, get: () => true }); document.dispatchEvent(new Event('visibilitychange')); });
      const pausedCount = requests.length; await page.waitForTimeout(2200); assert.equal(requests.length, pausedCount);
      const last = attempts[1];
      await api(last.endpoint + '/heartbeat', last.token);
      for (let i = 0; i < 105; i++) await log(last, `backlog ${i}\n`);
      const tail = 'EOF:final-log-tail'; await log(last, tail);
      await step(last, 'check', 'failure', 1);
      await step(last, 'report', 'skipped');
      await api(last.endpoint + '/complete', last.token, { conclusion: 'failure', last_log_sequence: String(last.sequence) });
      await page.evaluate(() => { delete document.hidden; document.dispatchEvent(new Event('visibilitychange')); });
      await page.waitForFunction(() => document.querySelector('[data-pipeline-run]').dataset.polling === 'stopped');
      await selectJob(1);
      const failed = page.locator('[data-pipeline-job]').nth(1);
      const logText = await failed.locator('[data-step-id="check"] [data-line-text]').allTextContents().then(parts => parts.join(''));
      assert.ok(logText.includes('backlog 0\n')); assert.ok(logText.includes('backlog 104\n'));
      assert.ok(logText.endsWith(tail), 'stopped before reading the final flushed log tail');
      assert.equal(logText.split('backlog 0\n').length, 2, 'duplicate chunks');
      assert.equal(await failed.locator('[data-step-id="report"] [data-step-state]').getAttribute('data-state'), 'skipped');
      await page.screenshot({ path: path.join(output, 'job-failure-390.png'), fullPage: false });
      await page.getByRole('button', { name: 'Re-run all jobs', exact: true }).waitFor();
      assert.equal(await page.getByRole('button', { name: 'Cancel workflow', exact: true }).isVisible(), false);
      const stoppedCount = requests.length; await page.waitForTimeout(2500); assert.equal(requests.length, stoppedCount);
      await page.reload();
      await page.waitForFunction(() => document.querySelector('[data-pipeline-run]').dataset.polling === 'stopped');
      assert.equal(await page.evaluate(() => window.logExecuted), undefined);
      // Download is the complete job text, independent of expansion/window size.
      await failed.locator('.run-menu > summary').click();
      await failed.getByRole('button', {name: 'Collapse all steps', exact: true}).click();
      await page.waitForFunction(() => [...document.querySelectorAll('[data-pipeline-job]:not([hidden]) [data-step-id]')].every(e => !e.open));
      await failed.getByRole('button', {name: 'Expand all steps', exact: true}).click();
      const downloadPromise = page.waitForEvent('download');
      await failed.getByRole('button', { name: 'Download job log', exact: true }).click();
      const download = await downloadPromise;
      assert.ok(download.suggestedFilename().endsWith('.txt'));
      const downloaded = fs.readFileSync(await download.path(), 'utf8');
      assert.ok(downloaded.endsWith(tail)); assert.ok(downloaded.includes('preview log line 80\n'));
      assert.ok(downloaded.includes(setupLogs.map(({ text }) => text).join('')), 'download changed ANSI sequences or line endings');
      await failed.locator('.run-menu > summary').click();
      // Capture finished layouts and settings at all requested widths.
      for (const captureWidth of [1440, 1280, 390]) {
        await page.setViewportSize({ width: captureWidth, height: 900 });
        await page.goto(base + route);
        await page.screenshot({ path: path.join(output, `summary-failure-${captureWidth}.png`), fullPage: true });
        await page.goto(base + route + '?job=1');
        await page.screenshot({ path: path.join(output, `job-success-collapsed-${captureWidth}.png`), fullPage: true });
        await page.goto(base + route + '?job=2');
        await page.screenshot({ path: path.join(output, `job-failure-${captureWidth}.png`), fullPage: false });
        await page.locator('[data-pipeline-job]:visible .run-menu > summary').click();
        await page.screenshot({ path: path.join(output, `log-settings-${captureWidth}.png`), fullPage: false });
      }
      await page.setViewportSize({width: 390, height: 900});
      const next = await dispatch(page);
      await page.screenshot({ path: path.join(output, 'summary-queued-390.png'), fullPage: true });
      const updatesUrl = base + next + '/live/updates';
      await page.route(updatesUrl, request => request.fulfill({ status: 503, body: 'Unavailable' }));
      await page.waitForFunction(() => document.querySelector('[data-pipeline-run]').dataset.polling === 'retrying');
      await page.screenshot({ path: path.join(output, 'connection-retry-390.png'), fullPage: true });
      await page.unroute(updatesUrl);
      await page.waitForFunction(() => document.querySelector('[data-update-error]').hidden);
      const queued = await (await page.waitForResponse(r => r.url() === updatesUrl)).json();
      assert.deepEqual(queued.run, { status: 'queued', conclusion: null });
      assert.equal(queued.jobs[0].job.attempt_id, null);
      assert.equal(queued.jobs[0].job.scheduling_error, null);
      // Exercise notices that require scheduler failures or continue-on-error.
      Object.assign(queued.jobs[0].job, { status: 'completed', conclusion: 'success', actual_conclusion: 'failure' });
      queued.jobs[1].job.scheduling_error = 'No matching runner';
      await page.route(updatesUrl, request => request.fulfill({ json: queued }));
      await page.waitForFunction(() => !document.querySelector('[data-allowed-failure]').hidden &&
        document.querySelectorAll('[data-scheduling-error]')[1].textContent === 'No matching runner');
      await page.unroute(updatesUrl);
      await page.route(updatesUrl, request => request.fulfill({ status: 403, body: 'Forbidden' }));
      await page.waitForFunction(() => document.querySelector('[data-pipeline-run]').dataset.polling === 'stopped');
      await page.unroute(updatesUrl);
      await page.getByRole('button', { name: 'Cancel workflow', exact: true }).click();
      await page.waitForFunction(() => document.querySelector('[data-pipeline-run]').dataset.polling === 'stopped');
      await page.screenshot({ path: path.join(output, 'summary-cancelled-390.png'), fullPage: true });
    }
    await ctx.close();
  }
  // Expand a real dynamic matrix while the user is reading the producer's log.
  const matrixWorkflow = [
    'name: Matrix checks', 'run-name: Test all supported targets', 'on: workflow_dispatch', 'jobs:',
    '  prepare:', '    name: Prepare test matrix', '    runs-on: [self-hosted, linux]',
    '    outputs: {matrix: "${{ steps.plan.outputs.matrix }}"}',
    '    steps: [{id: plan, name: Generate matrix, run: echo matrix}]',
    '  tests:', '    needs: prepare',
    '    runs-on: [self-hosted, linux]', '    strategy:', '      matrix: ${{ fromJSON(needs.prepare.outputs.matrix) }}',
    '    steps: [{id: check, name: Check target, run: echo target}]', '',
  ].join('\n');
  const matrixBlob = git(['hash-object', '-w', '--stdin'], matrixWorkflow);
  const matrixFiles = git(['mktree'], `100644 blob ${matrixBlob}\tbuild.yml\n`);
  const matrixGithub = git(['mktree'], `040000 tree ${matrixFiles}\tworkflows\n`);
  const matrixTree = git(['mktree'], `040000 tree ${matrixGithub}\t.github\n`);
  git(['update-ref', 'refs/heads/main', git(['commit-tree', matrixTree, '-p', commit, '-m', 'Add dynamic target checks'])]);
  const matrixContext = await context({ viewport: { width:1440, height:900 } });
  const matrixPage = await matrixContext.newPage();
  const matrixRoute = await dispatch(matrixPage);
  async function claim(provider) {
    await readyVmWorker(api, provider);
    const token = randomBytes(32).toString('hex');
    const {assignment} = await api('/claims', provider, {assignment_version:20,capabilities:['scripts','actions','checkout','moonbit','oidc','api','dependencies','secrets','reports','containers'], request_id:randomBytes(16).toString('hex'),attempt_token:token});
    assert.ok(assignment);
    const attempt = {token,endpoint:'/attempts/'+assignment.attempt_id,sequence:0,job:assignment.job_id};
    await api(attempt.endpoint+'/start', token, {execution_id:randomBytes(16).toString('hex')});
    return attempt;
  }
  const producer = await claim(providers[0]);
  await step(producer,'plan','running'); await log(producer,'Preparing matrix\n','plan');
  await matrixPage.goto(base+matrixRoute+'?job='+producer.job);
  await matrixPage.locator('[data-pipeline-job]:visible [data-log-search]').fill('matrix');
  await matrixPage.evaluate(() => {window.matrixSearch=document.querySelector('[data-pipeline-job]:not([hidden]) [data-log-search]');});
  let matrixNavigations=0; matrixPage.on('framenavigated', frame => {if(frame===matrixPage.mainFrame()) matrixNavigations++;});
  await step(producer,'plan','success');
  await api(producer.endpoint+'/complete', producer.token, {conclusion:'success',last_log_sequence:String(producer.sequence),outputs:{matrix:JSON.stringify({include:[{target:'stable'},{target:'edge'}]})}});
  await matrixPage.waitForFunction(() => document.querySelectorAll('[data-pipeline-job]').length===4);
  assert.equal(matrixNavigations,0,'matrix expansion reloaded the page');
  assert.equal(await matrixPage.evaluate(() => window.matrixSearch===document.querySelector('[data-pipeline-job]:not([hidden]) [data-log-search]')),true);
  assert.equal(await matrixPage.locator('[data-pipeline-job]:visible [data-log-search]').inputValue(),'matrix');
  assert.ok((await matrixPage.locator('.job-navigation').textContent()).includes('tests (stable)'));
  assert.ok((await matrixPage.locator('.job-navigation').textContent()).includes('tests (edge)'));
  const children = [await claim(providers[0]),await claim(providers[1])];
  for (const child of children) {await step(child,'check','running');await log(child,'Checking target\nAll checks passed\n');}
  for (const width of [1440,1280,390]) {
    await matrixPage.setViewportSize({width,height:900});
    await matrixPage.goto(base+matrixRoute);
    await matrixPage.screenshot({path:path.join(output,`summary-matrix-${width}.png`),fullPage:true});
    await matrixPage.goto(base+matrixRoute+'?job='+children[0].job);
    await matrixPage.screenshot({path:path.join(output,`job-matrix-${width}.png`),fullPage:false});
  }
  for (const child of children) {await step(child,'check','success');await api(child.endpoint+'/complete',child.token,{conclusion:'success',last_log_sequence:String(child.sequence)});}
  for (const width of [1440,390]) {
    await matrixPage.setViewportSize({width,height:900}); await matrixPage.goto(base+matrixRoute);
    await matrixPage.screenshot({path:path.join(output,`summary-success-${width}.png`),fullPage:true});
  }
  await matrixPage.getByRole('button',{name:'Re-run all jobs',exact:true}).click();
  await matrixPage.getByText('Attempt 2',{exact:true}).first().waitFor();
  await matrixPage.locator('.run-actions .run-menu > summary').click();
  await matrixPage.screenshot({path:path.join(output,'run-attempt-menu-390.png'),fullPage:true});
  await matrixContext.close();
  assert.deepEqual(errors, []);
  if (process.env.MOONHUB_KEEP_PREVIEW === '1') {
    fs.writeFileSync(path.join(output, 'preview.json'), JSON.stringify({ base, run: base + route, pid: server.pid, directory: temp, username: 'root', passwordFile: path.join(temp, 'password') }, null, 2), { mode: 0o600 });
    keep = true;
    server.unref();
    console.log(`Pipeline log preview retained: ${base}${route}; login details: ${path.join(output, 'preview.json')}`);
  }
  console.log('Pipeline run browser tests passed: Summary, responsive navigation, independent steps, search, SPA history, line links, bounded logs, report refresh, tail following, per-job stop, final-tail draining, downloads, hidden-tab pause, retry and access failure.');
}
main().catch(error => { console.error(error); process.exitCode = 1; }).finally(async () => {
  if (browser) await browser.close();
  if (!keep) {
    if (server && server.exitCode === null) {
      const exited = new Promise(resolve => server.once('exit', resolve));
      process.kill(-server.pid, 'SIGTERM');
      await exited;
    }
    fs.rmSync(temp, { recursive: true, force: true });
  }
});
