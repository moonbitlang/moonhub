const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const net = require('node:net');
const { randomBytes } = require('node:crypto');
const { execFileSync, spawn } = require('node:child_process');
const { once } = require('node:events');
const { createTestDatabase, migrateTestDatabase, PostgresFixture } = require('./fixtures/postgres.cjs');
const { reconcileMergeHead } = require('./fixtures/merge-reconciliation.cjs');
const { chromium } = require(require.resolve('playwright', { paths: [path.join(__dirname, '../js')] }));

const root = path.resolve(__dirname, '..');
const output = path.join(root, '_build/merge-checks-smoke');
const temp = fs.mkdtempSync(path.join(os.tmpdir(), 'moonhub-merge-checks-'));
const serverPath = '_build/native/debug/build/hackwaly/moonhub_server/moonhub_server.exe';
const baseline = process.argv[2] === '--upgrade-from' && path.resolve(process.argv[3]);
const candidate = process.env.MOONHUB_BINARY || path.join(root, serverPath);
let binary = baseline ? path.join(baseline, serverPath) : candidate;
let database = createTestDatabase();
const env = { ...process.env, MOONHUB_REPO_ROOT: path.join(temp, 'repos'),
  MOONHUB_DIFF_WORKER: process.env.MOONHUB_DIFF_WORKER || path.join(baseline || root, '_build/native/debug/build/hackwaly/moonhub_server/cmd/moonhub-diff-worker/moonhub-diff-worker.exe'),
  MOONHUB_POSTGRES_CONFIG: database, MAIL_OUTBOX_DIR: path.join(temp, 'mail') };
// This trusted fixture uses the checkout adapter and shell steps only.
const localActions = ['--unsafe-local', '--local-actions', temp];
const password = randomBytes(24).toString('hex');
const { enrollVmWorker, readyVmWorker } = require('./fixtures/vm-worker.cjs');
const provider = randomBytes(32).toString('hex');
let vmWorker;
const moonbitVersion = process.env.MOONHUB_SMOKE_MOONBIT_VERSION || '';
let server, browser, base, cookie, port;
const pageErrors = [];
const delay = ms => new Promise(resolve => setTimeout(resolve, ms));

async function until(f, message) {
  for (let i = 0; i < 150; i++) {
    const result = await f();
    if (result) return result;
    await delay(100);
  }
  throw new Error(message);
}

function query(sql, ...params) {
  const db = new PostgresFixture(database);
  try { return db.query(sql, params).rows; } finally { db.close(); }
}

async function startServer() {
  const log = fs.openSync(path.join(output, 'server.log'), 'a', 0o600);
  server = spawn(binary, [env.MOONHUB_REPO_ROOT, '--assets', path.join(root, 'assets'),
    '--host', '127.0.0.1', '--port', String(port), '--root-user', 'root',
    '--root-password-file', path.join(temp, 'password')], {
    cwd: temp, env, stdio: ['ignore', log, log],
  });
  fs.closeSync(log);
  await until(async () => {
    if (server.exitCode !== null) throw new Error(fs.readFileSync(path.join(output, 'server.log'), 'utf8'));
    try { return (await fetch(base + '/-/login')).ok; } catch { return false; }
  }, 'server did not start');
}

async function stopServer() {
  if (!server || server.exitCode !== null) return;
  const child = server;
  const stopped = once(child, 'exit');
  const timer = setTimeout(() => child.kill('SIGKILL'), 5000);
  child.kill('SIGTERM');
  try { await stopped; } finally { clearTimeout(timer); server = null; }
}

async function form(route, fields, expected = 303) {
  const response = await fetch(base + route, { method: 'POST', redirect: 'manual',
    headers: cookie ? { Cookie: cookie } : {}, body: new URLSearchParams(fields),
    signal: AbortSignal.timeout(10000) });
  if (response.headers.get('set-cookie')) cookie = response.headers.get('set-cookie').split(';')[0];
  const text = await response.text();
  assert.equal(response.status, expected, text);
}

async function api(route, token, fields) {
  const response = await fetch(base + '/-/runner-api/v1' + route, { method: 'POST',
    headers: { Authorization: `Bearer ${token}`, 'Content-Type': 'application/json' },
    body: JSON.stringify({ version: 1, ...fields }), signal: AbortSignal.timeout(10000) });
  const body = await response.json();
  assert.equal(response.status, 200, JSON.stringify(body));
  return body;
}

async function executeCheck(expected, expectedWorkflow, setup = false) {
  await readyVmWorker(api, vmWorker);
  const token = randomBytes(32).toString('hex');
  const { assignment_version, capabilities } = JSON.parse(execFileSync(candidate,
    ['runner', '--probe-environment', ...localActions], { cwd: temp, env, encoding: 'utf8' }));
  const { assignment } = await api('/claims', vmWorker, { assignment_version, capabilities, request_id: randomBytes(16).toString('hex'), attempt_token: token });
  assert.ok(assignment, 'no queued check');
  const directory = path.join(temp, 'attempt-' + assignment.attempt_id);
  fs.mkdirSync(directory);
  const workspace = path.join(directory, 'workspace');
  fs.mkdirSync(workspace);
  const assignmentFile = path.join(directory, 'assignment.json');
  fs.writeFileSync(assignmentFile, JSON.stringify(assignment), { mode: 0o600 });
  // Only this script's trusted fixture runs locally, never user repositories.
  const runner = spawn(candidate, ['runner', '--server', base, '--assignment', assignmentFile,
    '--workspace', workspace, '--launcher', path.join(temp, 'step-launcher'),
    '--allow-http', ...localActions], { cwd: temp, env, stdio: ['pipe', 'pipe', 'pipe'] });
  let stdout = '', stderr = '';
  runner.stdout.on('data', chunk => { stdout += chunk; });
  runner.stderr.on('data', chunk => { stderr += chunk; });
  runner.stdin.end(token + '\n');
  const timer = setTimeout(() => runner.kill('SIGKILL'), setup ? 300000 : 30000);
  let code;
  try { [code] = await once(runner, 'close'); } finally { clearTimeout(timer); }
  assert.equal(code, expected === 'success' ? 0 : 1, stdout + stderr);
  const report = JSON.parse(stdout.trim());
  assert.equal(report.reported, true, stdout);
  assert.equal(report.conclusion, expected, stdout);
  assert.equal(assignment.version, 20);
  assert.deepEqual(assignment.job.steps[0].kind[1].reference, { kind: 'github', repository: 'actions/checkout', path: null, revision: 'v4' });
  assert.equal(report.steps[0].state, 'success');
  const run = query('SELECT * FROM pipeline_run WHERE id = $1', assignment.run_id)[0];
  const context = JSON.parse(run.context_json);
  assert.equal(context.repository, 'root/demo');
  assert.equal(context.sha, run.commit_sha);
  assert.equal(context.event_name, 'pull_request');
  assert.equal(context.head_ref, 'feature');
  assert.equal(context.base_ref, 'main');
  assert.equal(run.workflow_source, expectedWorkflow);
  assert.equal(assignment.commit_sha, run.commit_sha);
  const plan = JSON.parse(run.definition_json);
  assert.deepEqual(assignment.job.steps.map(step => step.kind),
    plan.jobs[0].steps.map(step => step.kind));
  const step = assignment.job.steps.at(-1);
  assert.deepEqual(step.settings.bindings.TESTED_SHA[1], ['Literal', context.sha]);
  assert.deepEqual(step.settings.bindings.SOURCE_BRANCH[1], ['Literal', context.head_ref]);
  const logs = query('SELECT step_id, content AS text FROM pipeline_log_chunk WHERE attempt_id = $1 ORDER BY sequence', assignment.attempt_id);
  if (setup) {
    assert.deepEqual(assignment.job.steps[1].kind, ['SetupMoonBit', moonbitVersion]);
    assert.equal(report.steps[1].state, 'success');
    assert.ok(logs.some(log => log.step_id === 'setup' && log.text.includes('Installing MoonBit ' + moonbitVersion)));
    assert.ok(logs.some(log => log.step_id === 'check' && log.text.includes('verified-candidate-toolchain')));
  }
  if (expected === 'success') {
    assert.ok(logs.some(log => log.step_id === 'check' && log.text.includes('verified-candidate-workflow')));
  }
  fs.writeFileSync(path.join(output, `run-${run.number}.json`), JSON.stringify({
    number: run.number, candidate: run.commit_sha, workflow: run.workflow_source,
    plan, context, steps: report.steps, logs,
  }, null, 2));
  return run;
}

// Used only by the isolated PostgreSQL 16 rehearsal. Run the workflow on
// schema 87, then restore the same backup into independent scratch databases.
async function rehearseUpgrade(git, workflow, source, featureTree) {
  const detail = '/root/demo/merge-requests/1';
  const html = async route => {
    const response = await fetch(base + route, { headers: { Cookie: cookie } });
    assert.equal(response.status, 200);
    return response.text();
  };
  query("INSERT INTO branch_rule(repository_id,branch,required_approvals) VALUES (1,'main',0)");
  query("INSERT INTO branch_required_check(repository_id,branch,workflow_path) VALUES (1,'main','.github/workflows/build.yml')");
  query("INSERT INTO branch_required_result(repository_id,branch,workflow_path,kind,name) VALUES (1,'main','.github/workflows/build.yml','job','Verified job')");
  const csrf = (await html('/root/demo/merge-requests/new')).match(/name="csrf_token" value="([^"]+)"/)[1];
  await form('/root/demo/merge-requests', { csrf_token: csrf, title: 'Upgrade CI', source: 'feature', target: 'main' });
  await until(() => query('SELECT id FROM pipeline_run').length === 1, 'schema 87 check was not queued');
  const first = await executeCheck('success', workflow);
  await stopServer();
  const snapshot = () => query(`SELECT
    (SELECT jsonb_agg(to_jsonb(p) ORDER BY id) FROM pipeline_run p) AS runs,
    (SELECT count(*) FROM collaboration_event) AS events,
    (SELECT count(*) FROM collaboration_notification) AS notifications,
    (SELECT count(*) FROM pipeline_workflow_event) AS workflows,
    (SELECT count(*) FROM webhook_event) AS webhooks`)[0];
  const before = snapshot();
  const refs = git(['show-ref']);
  const check = query('SELECT id, state, conclusion, run_number FROM merge_check');
  const grants = query('SELECT user_id, generation, source_sha FROM merge_execution_approval');
  assert.equal(grants.length, 1);
  const dump = path.join(temp, 'old.dump');
  const config = JSON.parse(fs.readFileSync(database, 'utf8'));
  assert.equal(config.database, 'worker');
  execFileSync('pg_dump', ['-Fc', '-f', dump, config.database], { env });
  const backup = path.join(temp, 'pre-upgrade');
  fs.cpSync(path.join(temp, 'repos'), backup, { recursive: true });
  fs.symlinkSync(candidate, path.join(temp, 'moonhub'));
  env.PATH = temp + path.delimiter + env.PATH;
  const migration = action => execFileSync('python3', ['scripts/pr-sha-refs.py', action], { cwd: root, env });
  let upgraded;
  for (const name of ['worker', 'worker_restored', 'worker_uncertain']) {
    const uncertain = name === 'worker_uncertain';
    if (name !== 'worker') {
      execFileSync('pg_restore', ['-e', '-d', name, dump], { env });
      database = path.join(temp, name + '.json');
      fs.writeFileSync(database, JSON.stringify({ ...config, database: name }), { mode: 0o600 });
      env.MOONHUB_POSTGRES_CONFIG = database;
      env.MOONHUB_REPO_ROOT = path.join(temp, name);
      fs.cpSync(backup, env.MOONHUB_REPO_ROOT, { recursive: true });
      execFileSync(binary, ['migrate'], { cwd: baseline, env });
      assert.equal(git(['show-ref']), refs);
      assert.deepEqual(snapshot(), before);
      assert.deepEqual(query('SELECT user_id, generation, source_sha FROM merge_execution_approval'), grants);
    }
    // A valid earlier push from the same manager must not silently restore
    // execution permission when a published result lost its original grant.
    if (uncertain) {
      query('DELETE FROM merge_execution_approval');
      query(`INSERT INTO repository_ref_event(repository_id,actor_id,source_key,reference,old_sha,new_sha,state)
        SELECT repository_id,author_id,'saved','refs/heads/feature',repeat('0',40),$1,'processed' FROM merge_request`, source);
    }
    migration('preflight');
    migration('upgrade');
    assert.deepEqual(snapshot(), before);
    assert.deepEqual(query('SELECT id, state, conclusion, run_number FROM merge_check WHERE id=$1', first.merge_check_id), check);
    if (upgraded) assert.equal(git(['show-ref']), upgraded);
    upgraded = git(['show-ref']);
    binary = candidate;
    env.MOONHUB_DIFF_WORKER = path.join(path.dirname(binary), 'cmd/moonhub-diff-worker/moonhub-diff-worker.exe');
    await startServer();
    // A claim advances the cursor before reading Git. Observe two complete
    // intervals by waiting for the third distinct claim.
    let cursor = query('SELECT checks_poll_after FROM merge_request')[0].checks_poll_after;
    for (let poll = 0; poll < 3; poll++) {
      cursor = await until(() => {
        const next = query('SELECT checks_poll_after FROM merge_request')[0].checks_poll_after;
        return Number(next) > Number(cursor) && next;
      }, 'check worker did not poll');
    }
    assert.deepEqual(snapshot(), before);
    const page = await html(detail);
    const button = page.match(/<button[^>]*>Merge pull request<\/button>/)?.[0];
    assert.ok(button);
    assert.equal(button.includes('disabled'), uncertain);
    if (!uncertain) {
      assert.deepEqual(query('SELECT id, state, conclusion, run_number FROM merge_check WHERE active'), check);
      assert.deepEqual(query('SELECT user_id, generation, source_sha FROM merge_execution_approval'), grants);
      await stopServer();
      binary = path.join(baseline, serverPath);
      continue;
    }
    const checks = await html(detail + '?tab=checks');
    assert.match(checks, /could not be verified during upgrade/);
    const approval = checks.match(/<form method="post" action="[^"]+\/approve-checks[^"]*">([\s\S]*?)<\/form>/)[1];
    const fields = Object.fromEntries([...approval.matchAll(/name="([^"]+)" value="([^"]*)"/g)].map(m => [m[1], m[2]]));
    await form(detail + '/approve-checks', fields);
    await form(detail + '/approve-checks', fields);
    await until(() => query('SELECT id FROM pipeline_run').length === 2, 'explicit approval did not queue a run');
    await executeCheck('success', workflow);
    assert.equal(query('SELECT id FROM pipeline_run').length, 2);
    // Use receive-pack through the deployed hooks. Only the SSH transport is stubbed.
    const key = execFileSync(binary, ['ssh-key-add', 'root'], { env, cwd: temp, encoding: 'utf8',
      input: 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEB\n' }).split('\t')[0];
    const ssh = path.join(temp, 'ssh');
    fs.writeFileSync(ssh, '#!/bin/sh\nfor arg do SSH_ORIGINAL_COMMAND=$arg; done\nexport SSH_ORIGINAL_COMMAND\nexec "$MOONHUB_BIN" ssh-serve "$MOONHUB_TEST_KEY_ID"\n', { mode: 0o700 });
    const next = git(['commit-tree', featureTree, '-p', source, '-m', 'New source after cutover']);
    const hooks = path.join(temp, 'hooks');
    fs.cpSync(path.join(root, 'deploy/hooks'), hooks, { recursive: true });
    fs.chmodSync(path.join(hooks, 'pre-receive'), 0o700);
    const checkout = path.join(temp, 'push.git');
    execFileSync('git', ['clone', '--bare', '--no-hardlinks', path.join(env.MOONHUB_REPO_ROOT, 'root/demo.git'), checkout]);
    execFileSync('git', ['push', 'fixture:/root/demo.git', next + ':refs/heads/feature'], {
      cwd: checkout, env: { ...env, GIT_SSH: ssh, GIT_SSH_VARIANT: 'simple', MOONHUB_TEST_KEY_ID: key,
        MOONHUB_BIN: binary, MOONHUB_HOOKS_PATH: hooks },
    });
    await until(() => query('SELECT id FROM pipeline_run').length === 3, 'new push did not schedule checks');
    assert.equal(query('SELECT head_sha FROM merge_check WHERE active')[0].head_sha, next);
    const previous = git(['rev-parse', 'refs/heads/main']);
    const target = git(['commit-tree', git(['rev-parse', previous + '^{tree}']), '-p', previous, '-m', 'Target advances']);
    git(['update-ref', 'refs/heads/main', target, previous]);
    query('UPDATE merge_request SET comparison_poll_after=0');
    await until(() => query('SELECT target_sha FROM merge_check WHERE active AND run_number IS NOT NULL')[0]?.target_sha === target,
      'target advance did not schedule the new candidate');
    assert.equal(query('SELECT id FROM pipeline_run').length, 4);
  }
  console.log('Schema 87 real workflow, restore, worker polling, approval, source push and target advance passed');
}

async function main() {
  fs.mkdirSync(output, { recursive: true });
  fs.mkdirSync(path.join(temp, 'repos'));
  fs.symlinkSync(process.execPath, path.join(temp, 'node'));
  fs.symlinkSync(process.env.MOONHUB_ACTION_NODE20 || process.execPath, path.join(temp, 'node20'));
  fs.symlinkSync(path.join(root, 'moonhub_runner_runtime/runner/actions/runtime.mjs'), path.join(temp, 'runtime.mjs'));
  fs.writeFileSync(path.join(temp, 'password'), password, { mode: 0o600 });
  execFileSync('cc', ['-std=c11', '-Wall', '-Wextra', '-Werror', path.join(root, 'moonhub_runner_runtime/runner/step-launcher.c'), '-o', path.join(temp, 'step-launcher')]);
  const listener = net.createServer();
  await new Promise((resolve, reject) => { listener.once('error', reject); listener.listen(0, '127.0.0.1', resolve); });
  port = listener.address().port;
  await new Promise(resolve => listener.close(resolve));
  base = `http://127.0.0.1:${port}`;
  if (baseline) execFileSync(binary, ['migrate'], { cwd: baseline, env });
  else migrateTestDatabase(binary, env.MOONHUB_POSTGRES_CONFIG);
  await startServer();
  await form('/-/login', { name_key: 'root', password });
  await form('/-/change-password', { new_password: password, confirm_password: password });
  const cli = args => execFileSync(binary, args, { cwd: temp, env, stdio: 'pipe' });
  cli(['repo-create', 'root/demo']);
  const git = (args, input) => execFileSync('git', ['--git-dir=' + path.join(env.MOONHUB_REPO_ROOT, 'root/demo.git'),
    '-c', 'user.name=Check fixture', '-c', 'user.email=fixture@example.invalid', ...args], { input, encoding: 'utf8' }).trim();
  const workflow = ['name: MR checks acceptance', 'on: {pull_request: {types: [opened, synchronize, reopened]}}',
    'env:', '  TESTED_SHA: ${{ github.sha }}', '  SOURCE_BRANCH: ${{ github.head_ref }}',
    '  TARGET_BRANCH: ${{ github.base_ref }}', '  EVENT_NAME: ${{ github.event_name }}', '  REPOSITORY: ${{ github.repository }}',
    'jobs:', '  check:', ...(baseline ? ['    name: Verified job'] : []),
    '    runs-on: [self-hosted, linux]', '    steps:', '      - uses: actions/checkout@v4', '      - id: check', '        run: |',
    '          test -f target-only.txt', '          test "$TESTED_SHA" = "$GITHUB_SHA"',
    '          test "$SOURCE_BRANCH" = feature', '          test "$TARGET_BRANCH" = main',
    '          test "$EVENT_NAME" = pull_request', '          test "$REPOSITORY" = root/demo',
    '          grep -q PASS README.md', '          echo verified-merged-tree', ''].join('\n');
  const blob = text => git(['hash-object', '-w', '--stdin'], text);
  const tree = entries => git(['mktree'], entries.join('\n') + '\n');
  const workflowTree = tree([`100644 blob ${blob(workflow)}\tbuild.yml`]);
  const githubTree = tree([`040000 tree ${workflowTree}\tworkflows`]);
  const baseTree = tree([`040000 tree ${githubTree}\t.github`]);
  const ancestor = git(['commit-tree', baseTree, '-m', 'Target policy']);
  const targetTree = tree([`040000 tree ${githubTree}\t.github`, `100644 blob ${blob('only on target\n')}\ttarget-only.txt`]);
  const target = git(['commit-tree', targetTree, '-p', ancestor, '-m', 'Target advanced']);
  git(['update-ref', 'refs/heads/main', target]);
  const proposedWorkflow = workflow.replace('echo verified-merged-tree', 'echo verified-candidate-workflow');
  const setupWorkflow = proposedWorkflow
    .replace('      - id: check', `      - id: setup\n        uses: moonhub/setup-moonbit@v1\n        with: {version: ${moonbitVersion}}\n      - id: check`)
    .replace('          echo verified-candidate-workflow', [
      '          test "$(command -v moon)" = "$MOON_HOME/bin/moon"',
      '          test -x "$MOON_HOME/bin/moonc"',
      '          moon version --all',
      '          moonc -v',
      '          echo verified-candidate-toolchain',
      '          echo verified-candidate-workflow',
    ].join('\n'));
  const candidateWorkflow = moonbitVersion ? setupWorkflow : proposedWorkflow;
  const candidateGithub = source => tree([`040000 tree ${tree([`100644 blob ${blob(source)}\tbuild.yml`])}\tworkflows`]);
  const featureTree = tree([`040000 tree ${candidateGithub(candidateWorkflow)}\t.github`, `100644 blob ${blob('PASS\n')}\tREADME.md`]);
  let source = git(['commit-tree', featureTree, '-p', ancestor, '-m', 'Source changes workflow']);
  git(['update-ref', 'refs/heads/feature', source]);
  const tokenFile = path.join(temp, 'provider');
  fs.writeFileSync(tokenFile, provider, { mode: 0o600 });
  cli(['pipeline-provider-create', '--name', 'mr-checks', '--token-file', tokenFile, '--repositories', 'root/demo']);
  vmWorker = await enrollVmWorker(api, 'mr-checks', provider);
  if (baseline) return rehearseUpgrade(git, candidateWorkflow, source, featureTree);
  browser = await chromium.launch({ headless: true, executablePath: process.env.PLAYWRIGHT_CHROMIUM_EXECUTABLE_PATH });
  const context = await browser.newContext({ viewport: { width: 1440, height: 1000 } });
  const split = cookie.indexOf('=');
  await context.addCookies([{ name: cookie.slice(0, split), value: cookie.slice(split + 1), url: base }]);
  const page = await context.newPage();
  page.setDefaultTimeout(10000);
  page.on('pageerror', error => pageErrors.push(error.message));
  await page.goto(base + '/root/demo/settings/branches');
  await page.getByLabel('Branch name', { exact: true }).fill('main');
  await page.getByLabel('Required approvals', { exact: true }).selectOption('0');
  await page.getByLabel('Required results (one per line)', { exact: true }).fill('.github/workflows/build.yml');
  await page.getByRole('button', { name: 'Protect branch', exact: true }).click();
  await page.waitForURL('**/settings/branches');
  await page.goto(base + '/root/demo/merge-requests/new');
  await page.getByLabel('Compare branch', { exact: true }).selectOption('feature');
  await page.getByLabel('Base branch', { exact: true }).selectOption('main');
  await page.getByLabel('Title', { exact: true }).fill('Verify merged source before merge');
  await page.getByRole('button', { name: 'Create pull request', exact: true }).click();
  await page.waitForURL('**/merge-requests/1');
  await until(() => query('SELECT id FROM pipeline_run').length === 1, 'first check was not queued');
  await stopServer();
  await startServer();
  const first = await executeCheck('success', candidateWorkflow, Boolean(moonbitVersion));
  assert.equal(git(['show', first.commit_sha + ':.github/workflows/build.yml']), candidateWorkflow.trim());
  assert.equal(git(['show', '-s', '--format=%P', first.commit_sha]), target + ' ' + source);
  assert.equal(query('SELECT COUNT(*)::int AS n FROM pipeline_run')[0].n, 1, 'restart duplicated a check');
  await page.reload();
  async function approveChecks() {
    await until(() => query("SELECT id FROM merge_check WHERE active AND state = 'awaiting_approval'").length === 1,
      'current check did not reach manager approval');
    await page.goto(base + '/root/demo/merge-requests/1?tab=checks');
    await page.getByRole('button', { name: 'Approve and run checks', exact: true }).click();
  }
  const mergeButton = page.getByRole('button', { name: 'Merge pull request', exact: true });
  assert.ok(await mergeButton.isEnabled());
  const staleMerge = await mergeButton.evaluate(button => Object.fromEntries(new FormData(button.form)));
  const old = source;
  const failingTree = tree([`040000 tree ${candidateGithub(proposedWorkflow)}\t.github`, `100644 blob ${blob('FAIL\n')}\tREADME.md`]);
  source = git(['commit-tree', failingTree, '-p', old, '-m', 'Fail required check']);
  git(['update-ref', 'refs/heads/feature', source]);
  await reconcileMergeHead(database, 1, source);
  await page.reload();
  assert.ok(await mergeButton.isDisabled());
  await form('/root/demo/merge-requests/1/merge', staleMerge, 409);
  await approveChecks();
  await until(() => query('SELECT id FROM pipeline_run').length === 2, 'updated check was not queued');
  const failed = await executeCheck('failure', proposedWorkflow);
  await page.reload();
  const mrToken = staleMerge.csrf_token;
  await form('/root/demo/merge-requests/1/merge', { csrf_token: mrToken, version: '2' }, 400);
  for (const width of [1440, 390]) {
    await page.setViewportSize({ width, height: 1000 });
    if (width === 390) {
      const checks = page.getByRole('region', { name: 'Checks', exact: true });
      await checks.getByRole('link', { name: 'Refresh checks', exact: true }).click();
      await checks.getByText('Required for merge', { exact: true }).waitFor();
    }
    await page.screenshot({ path: path.join(output, `checks-failed-${width}.png`), fullPage: true, animations: 'disabled' });
    assert.equal(await page.evaluate(() => document.documentElement.scrollWidth > document.documentElement.clientWidth), false);
  }
  await page.getByRole('region', { name: 'Checks', exact: true }).getByRole('link', { name: 'MR checks acceptance', exact: true }).click();
  await page.waitForURL('**/pipelines/' + failed.number);
  const pull = page.getByRole('link', { name: 'Pull request #1', exact: true });
  await pull.waitFor();
  assert.ok((await pull.getAttribute('href')).includes('head_sha=' + source));
  await page.getByRole('button', { name: 'Re-run all jobs', exact: true }).waitFor();
  await page.getByRole('button', { name: 'Re-run all jobs', exact: true }).press('Enter');
  await until(() => query('SELECT id FROM pipeline_run').length === 3, 'rerun not created');
  const rerun = await executeCheck('failure', proposedWorkflow);
  assert.equal(rerun.commit_sha, failed.commit_sha);
  assert.equal(rerun.definition_json, failed.definition_json);
  const fixedTree = tree([`040000 tree ${candidateGithub(proposedWorkflow)}\t.github`, `100644 blob ${blob('PASS\n')}\tREADME.md`]);
  const fixed = git(['commit-tree', fixedTree, '-p', source, '-m', 'Fix required check']);
  git(['update-ref', 'refs/heads/feature', fixed]);
  await reconcileMergeHead(database, 1, fixed);
  await approveChecks();
  await until(() => query('SELECT id FROM pipeline_run').length === 4, 'fixed check not queued');
  await executeCheck('success', proposedWorkflow);
  await page.goto(base + '/root/demo/merge-requests/1');
  await page.getByRole('button', { name: 'Merge pull request', exact: true }).click();
  await until(() => query('SELECT status FROM merge_request')[0].status === 'merged', 'merge did not finish');
  assert.equal(git(['rev-parse', 'main^{tree}']), git(['rev-parse', query('SELECT commit_sha FROM pipeline_run WHERE number = 4')[0].commit_sha + '^{tree}']));
  assert.deepEqual(pageErrors, []);
  const receipt = { checks: ['pull_request workflow', 'built-in checkout', 'immutable run context', 'env field references', 'candidate workflow and persisted step logs', 'merged-tree execution', 'restart deduplication', 'stale success rejected',
    'failure blocks merge', 'MR check rerun', 'desktop/mobile layout', 'successful gated merge'], runs: 4 };
  if (moonbitVersion) receipt.checks.push('candidate MoonBit setup ' + moonbitVersion, 'job-local toolchain verification');
  fs.writeFileSync(path.join(output, 'receipt.json'), JSON.stringify(receipt, null, 2));
  console.log(JSON.stringify(receipt));
}

main().catch(error => { console.error(error); process.exitCode = 1; }).finally(async () => {
  if (browser) await browser.close();
  await stopServer();
  fs.rmSync(temp, { recursive: true, force: true });
});
