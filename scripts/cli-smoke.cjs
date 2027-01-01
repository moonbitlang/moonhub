// Isolated local acceptance: no production data or email service is touched.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const net = require('node:net');
const { randomBytes } = require('node:crypto');
const { execFileSync, spawn, spawnSync } = require('node:child_process');
const { once } = require('node:events');
const { createTestDatabase, migrateTestDatabase, PostgresFixture } = require('./fixtures/postgres.cjs');
const { reconcileMergeHead } = require('./fixtures/merge-reconciliation.cjs');
const { fillMarkdown } = require('./markdown-browser-helpers.cjs');
const root = path.resolve(__dirname, '..');
const output = path.join(root, '_build/cli-smoke');
const temp = fs.mkdtempSync(path.join(os.tmpdir(), 'moonhub-cli-'));
const serverBinary = process.env.MOONHUB_SERVER_BINARY || process.env.MOONHUB_BINARY ||
  path.join(root, '_build/native/debug/build/hackwaly/moonhub_server/moonhub_server.exe');
const binary = path.join(root, '_build/native/debug/build/hackwaly/moonhub/cmd/moonhub/moonhub.exe');
const database = createTestDatabase();
const password = randomBytes(24).toString('hex');
const env = {
  ...process.env,
  MOONHUB_POSTGRES_CONFIG: database,
  MOONHUB_REPO_ROOT: path.join(temp, 'repos'),
  MAIL_OUTBOX_DIR: path.join(temp, 'mail'),
  MOONHUB_DIFF_WORKER: process.env.MOONHUB_DIFF_WORKER ||
    path.join(root, '_build/native/debug/build/hackwaly/moonhub_server/cmd/moonhub-diff-worker/moonhub-diff-worker.exe'),
  MOONHUB_SSH_PUBLIC_URL: 'ssh://git@127.0.0.2:2222',
  MOONHUB_RELEASE_ORIGIN: 'https://release.example.invalid',
};
let server, browser;
async function until(f, message) {
  for (let i = 0; i < 150; i++) { const result = await f(); if (result) return result; await new Promise(r => setTimeout(r, 100)); }
  throw new Error(message);
}
function query(sql, values) {
  const db = new PostgresFixture(database);
  try { return db.query(sql, values).rows; } finally { db.close(); }
}
async function main() {
  fs.mkdirSync(output, { recursive: true });
  fs.mkdirSync(path.join(temp, 'repos'));
  fs.writeFileSync(path.join(temp, 'password'), password, { mode: 0o600 });
  const listener = net.createServer();
  await new Promise((resolve, reject) => { listener.once('error', reject); listener.listen(0, '127.0.0.1', resolve); });
  const port = listener.address().port;
  await new Promise(resolve => listener.close(resolve));
  const base = `http://127.0.0.1:${port}`;
  const webArgs = [path.join(temp, 'repos'), '--assets', path.join(root, 'assets'), '--host', '127.0.0.1', '--port', String(port), '--root-user', 'root', '--root-password-file', path.join(temp, 'password')];
  const empty = spawnSync(serverBinary, webArgs, { cwd: root, env, encoding: 'utf8', timeout: 15000 });
  assert.equal(empty.status, 1, empty.stderr);
  assert.match(empty.stderr, /moonhub migrate/);
  assert.equal(query("SELECT to_regclass('moonhub_schema') AS schema")[0].schema, null);
  migrateTestDatabase(serverBinary, database);
  assert.equal(query('SELECT COUNT(*)::int AS n FROM invitation')[0].n, 0);
  const log = fs.openSync(path.join(output, 'server.log'), 'w', 0o600);
  server = spawn(serverBinary, webArgs, { cwd: temp, env, stdio: ['ignore', 'pipe', log] });
  fs.closeSync(log);
  await until(async () => { if (server.exitCode !== null) throw new Error(fs.readFileSync(path.join(output, 'server.log'), 'utf8')); try { return (await fetch(base + '/-/login')).ok; } catch { return false; } }, 'server did not start');
  let cookie;
  async function form(route, data, expected = 303) {
    const response = await fetch(base + route, { method: 'POST', body: new URLSearchParams(data), headers: cookie ? { Cookie: cookie } : {}, redirect: 'manual' });
    if (response.headers.get('set-cookie')) cookie = response.headers.get('set-cookie').split(';')[0];
    const text = await response.text();
    assert.equal(response.status, expected, text);
    return text;
  }
  await form('/-/login', { name_key: 'root', password });
  await form('/-/change-password', { new_password: password, confirm_password: password });
  execFileSync(serverBinary, ['repo-create', 'root/demo'], { cwd: temp, env, stdio: 'pipe' });
  const db = new PostgresFixture(database);
  db.query(`INSERT INTO "user"(name_key, display_name, password_hash) SELECT 'reviewer', 'Reviewer', password_hash FROM "user" WHERE name_key = 'root';
    INSERT INTO repository_collaborator(repository_id, user_id, role) SELECT r.id, u.id, 'write' FROM repository r JOIN namespace n ON n.id = r.namespace_id CROSS JOIN "user" u WHERE n.name_key = 'root' AND u.name_key = 'reviewer';
    UPDATE repository SET default_branch = 'main' WHERE name = 'demo' AND namespace_id = (SELECT id FROM namespace WHERE name_key = 'root');`);
  db.close();
  async function tokenFile(permission, name) {
    const page = await (await fetch(base + '/-/settings/tokens', { headers: { Cookie: cookie } })).text();
    const csrf = page.match(/name="csrf_token" value="([^"]+)"/)[1];
    const permissionField = 'permission_' + permission.replace(':', '_');
    const created = await form('/-/settings/tokens', { csrf_token: csrf, name, [permissionField]: 'on', days: '1' }, 200);
    const token = created.match(/value="(mh_[a-f0-9]{64})"/)[1];
    const file = path.join(temp, name + '.token');
    fs.writeFileSync(file, token, { mode: 0o600 });
    return file;
  }
  const write = await tokenFile('write', 'author');
  const execute = await tokenFile('execute', 'runner');
  const merge = await tokenFile('merge', 'merger');
  const cliEnv = { ...env, XDG_CONFIG_HOME: path.join(temp, 'config'), MOONHUB_TOKEN: '', MOONHUB_SERVER: '', MOONHUB_REPOSITORY: '' };
  function cli(args, token = write, expected = 0, extra = {}, json = true) {
    const r = require('node:child_process').spawnSync(binary, [...args, '--server', base, '--allow-http', '--token-file', token, ...(json ? ['--json'] : [])], { cwd: temp, env: { ...cliEnv, MOONHUB_REPOSITORY: 'root/demo', ...extra }, encoding: 'utf8', timeout: 30000 });
    assert.equal(r.status, expected, r.stdout + r.stderr);
    assert.ok(!r.stdout.includes(fs.readFileSync(token, 'utf8')), 'token exposed on stdout');
    return expected === 0 ? (json ? JSON.parse(r.stdout.trim()) : r.stdout.trim()) : r;
  }
  const git = (args, input) => execFileSync('git', ['--git-dir=' + path.join(temp, 'repos/root/demo.git'), '-c', 'user.name=Fixture', '-c', 'user.email=fixture@example.invalid', ...args], { input, encoding: 'utf8' }).trim();
  const blob = text => git(['hash-object', '-w', '--stdin'], text);
  const tree = lines => git(['mktree'], lines.join('\n') + '\n');
  const workflow = ['name: CLI fixture', 'on: workflow_dispatch', 'jobs:', '  check:', '    runs-on: self-hosted', '    steps:', '      - run: echo fixture', ''].join('\n');
  const workflows = tree([`100644 blob ${blob(workflow)}\tbuild.yml`]);
  const github = tree([`040000 tree ${workflows}\tworkflows`]);
  const firstTree = tree([`040000 tree ${github}\t.github`, `100644 blob ${blob('base\n')}\tREADME.md`]);
  const initial = git(['commit-tree', firstTree, '-m', 'Base']);
  git(['update-ref', 'refs/heads/main', initial]);
  const featureTree = tree([`040000 tree ${github}\t.github`, `100644 blob ${blob('feature\n')}\tREADME.md`]);
  const source = git(['commit-tree', featureTree, '-p', initial, '-m', 'Feature']);
  git(['update-ref', 'refs/heads/feature', source]);
  cli(['auth', 'status']);
  cli(['auth', 'login']);
  const credentials = path.join(cliEnv.XDG_CONFIG_HOME, 'moonhub/auth.json');
  assert.equal(fs.statSync(credentials).mode & 0o777, 0o600);
  cli(['auth', 'login']); // replacement must also work
  fs.writeFileSync(credentials, '{broken', { mode: 0o600 });
  cli(['auth', 'login']); // explicit credentials must recover corrupt saved state
  assert.equal(cli(['auth', 'status']).username, 'root');
  assert.equal(cli(['auth', 'status'], write, 0, { XDG_CONFIG_HOME: '', HOME: path.join(temp, 'home') }).username, 'root');
  cli(['auth', 'login'], write, 0, { XDG_CONFIG_HOME: '', HOME: path.join(temp, 'home') });
  assert.equal(fs.statSync(path.join(temp, 'home/.config/moonhub/auth.json')).mode & 0o777, 0o600);
  const saved = execFileSync(binary, ['auth', 'status', '--allow-http', '--json'], { cwd: temp, env: cliEnv, encoding: 'utf8' });
  assert.equal(JSON.parse(saved).username, 'root');
  const schedules = execFileSync(binary, ['api', 'GET', '/repos/root/demo/schedules', '--allow-http'],
    { cwd: temp, env: cliEnv, encoding: 'utf8' });
  assert.equal(JSON.parse(schedules).enabled, false);
  const dispatchInput = path.join(temp, 'dispatch.json');
  fs.writeFileSync(dispatchInput, JSON.stringify({
    event_type: 'cli-api-smoke', request_id: 'cli-api-smoke',
    client_payload: { source: 'cli', enabled: true },
  }));
  const dispatch = ['api', 'POST', '/repos/root/demo/dispatches', '--input', dispatchInput];
  assert.equal(JSON.parse(cli(dispatch, write, 1).stderr).error.code, 'forbidden');
  const dispatchResult = cli(dispatch, execute);
  assert.match(dispatchResult.event_id, /^[1-9][0-9]*$/);
  assert.deepEqual(cli(dispatch, execute), dispatchResult);
  const body = path.join(temp, 'body.md');
  fs.writeFileSync(body, 'Review this CLI workflow.\nSecond line.');
  const mr = cli(['mr', 'create', '--title', 'CLI MR', '--source', 'feature', '--target', 'main', '--body-file', body]);
  const reader = await tokenFile('read', 'repository-reader');
  const reviewHead = cli(['mr', 'diff', mr.number], reader).head_sha;
  assert.equal(reviewHead, source);
  assert.deepEqual(cli(['repo', 'branches'], reader).items.map(item => item.name), ['feature', 'main']);
  git(['update-ref', 'refs/heads/feature', initial, source]);
  const pinnedTree = cli(['repo', 'tree', '--ref', reviewHead], reader);
  assert.equal(pinnedTree.sha, source);
  assert.deepEqual(pinnedTree.items.map(item => item.name), ['.github', 'README.md']);
  assert.deepEqual(cli(['repo', 'file', 'README.md', '--ref', reviewHead], reader), {
    sha: source, path: 'README.md', size: '8', encoding: 'utf-8', content: 'feature\n',
  });
  assert.deepEqual(cli(['repo', 'log', '--ref', reviewHead], reader).items.map(item => item.sha), [source, initial]);
  git(['update-ref', 'refs/heads/feature', source, initial]);
  const ruleFile = path.join(temp, 'branch-policy.json');
  const rule = { required_approvals: '1', allow_self_approval: false, required_checks: [{ kind: 'workflow', workflow: '.github/workflows/build.yml' }] };
  fs.writeFileSync(ruleFile, JSON.stringify(rule));
  const setRule = ['branch-protection', 'set', 'release/stable', '--rules-file', ruleFile];
  assert.equal(JSON.parse(cli(setRule, reader, 1).stderr).error.code, 'forbidden');
  assert.deepEqual(cli(setRule), { branch: 'release/stable', protected: true });
  assert.deepEqual(cli(['branch-protection', 'list'], reader).items, [{ branch: 'release/stable', merge_queue: null, check_policy: 'candidate', dismiss_stale_approvals: true, require_last_push_approval: false, preserve_approvals_on_equivalent_rebase: false, ...rule }]);
  const replacement = { required_approvals: '0', allow_self_approval: true, check_policy: 'strict', dismiss_stale_approvals: false, require_last_push_approval: true, required_checks: [] };
  fs.writeFileSync(ruleFile, JSON.stringify(replacement));
  cli(setRule);
  assert.deepEqual(cli(['branch-protection', 'list'], reader).items, [{ branch: 'release/stable', merge_queue: null, preserve_approvals_on_equivalent_rebase: false, ...replacement }]);
  assert.deepEqual(cli(['branch-protection', 'remove', 'release/stable']), { branch: 'release/stable', protected: false });
  assert.deepEqual(cli(['branch-protection', 'list'], reader).items, []);
  const delegated = path.join(temp, 'delegated.token');
  const delegation = cli(['auth', 'token', 'create', '--name', 'repo-review', '--permission', 'read', '--minutes', '15', '--output', delegated]);
  assert.equal(delegation.permission, 'read');
  assert.ok(!Object.hasOwn(delegation, 'token'));
  assert.match(fs.readFileSync(delegated, 'utf8'), /^mhr_[a-f0-9]{64}\n$/);
  assert.equal(cli(['repo', 'file', 'README.md', '--ref', source], delegated).content, 'feature\n');
  assert.equal(JSON.parse(cli(['auth', 'status'], delegated, 1).stderr).error.code, 'unauthorized');
  if (process.argv.includes('--contract-only') || process.argv.includes('--repository-only')) {
    cli(['issue', 'create', '--title', 'Activity']);
    const fixture = new PostgresFixture(database);
    try {
      for (const [command, table, parent] of [['issue', 'issue_activity', 'issue'], ['mr', 'merge_activity', 'merge_request']]) {
        const view = [command, 'view', '1'];
        const initial = cli(view).activity.length;
        fixture.query(`INSERT INTO ${table}(${parent}_id, actor_id, kind, body)
          SELECT id, author_id, 'comment', 'page-' || n FROM ${parent}
          CROSS JOIN generate_series(1, ${51 - initial}) n WHERE number = 1`);
        const first = cli(view);
        const second = cli([...view, '--page', '2']);
        assert.deepEqual([first.activity.length, first.has_more, second.activity.length, second.has_more], [50, true, 1, false]);
        const all = [...first.activity, ...second.activity];
        assert.equal(new Set(all.map(a => JSON.stringify(a))).size, 51);
      }
      const dispatch = ['ci', 'run', '--branch', 'main', '--workflow', '.github/workflows/build.yml'];
      const run = cli(dispatch, execute);
      cli(['ci', 'cancel', run.number], execute);
      fixture.seedNumberedRows(() => fixture.query(`INSERT INTO pipeline_run(repository_id,number,requested_by_user_id,workflow_path,workflow_name,
        source_branch,commit_sha,source_ref,definition_version,workflow_source,definition_json,status,conclusion,context_json)
        SELECT repository_id,n,requested_by_user_id,workflow_path,workflow_name,source_branch,commit_sha,
        source_ref || '-' || n,definition_version,workflow_source,definition_json,status,conclusion,
        jsonb_set(context_json::jsonb,'{variables}',jsonb_build_object('A',repeat('x',45000),'B',repeat('y',45000)))::text
        FROM pipeline_run CROSS JOIN generate_series(2,51) n WHERE number=1`));
      const compact = cli(['ci', 'list']);
      const last = cli(['ci', 'list', '--page', '2']);
      assert.deepEqual(compact.items.map(item => item.number), Array.from({ length: 50 }, (_, i) => String(51 - i)));
      assert.ok(compact.has_more && compact.items.every(item => !('context' in item)));
      assert.deepEqual(last.items.map(item => item.number), ['1']);
      assert.equal(last.has_more, false);
      assert.equal(cli(['ci', 'view', '51']).run.context.variables.A.length, 45000);
      for (const query of ['', '?view=full']) {
        const response = await fetch(base + '/-/api/v1/repos/root/demo/runs' + query,
          { headers: { Authorization: 'Bearer ' + fs.readFileSync(reader, 'utf8').trim() } });
        const text = await response.text();
        assert.ok(Buffer.byteLength(text) > 4194304);
        assert.equal(JSON.parse(text).items[49].context.variables.B.length, 45000);
      }
      // Repeating the sync and removing the highest run must preserve 51.
      fixture.seedNumberedRows(() => {});
      assert.deepEqual(fixture.query('SELECT last_number FROM pipeline_run_counter').rows, [{ last_number: '51' }]);
      fixture.seedNumberedRows(() => fixture.query('DELETE FROM pipeline_run WHERE number = 51'));

      // Fail the attempt sync after the run counter has advanced. Both the
      // fixture edit and the earlier counter update must roll back.
      assert.throws(() => fixture.seedNumberedRows(() => {
        fixture.query('ALTER TABLE run_attempt_counter ADD CONSTRAINT fixture_failure CHECK (last_number = 1)');
        fixture.query(`INSERT INTO pipeline_run(repository_id,number,requested_by_user_id,workflow_path,workflow_name,
          source_branch,commit_sha,source_ref,definition_version,workflow_source,definition_json,public_run_id,run_attempt)
          SELECT repository_id,53,requested_by_user_id,workflow_path,workflow_name,source_branch,commit_sha,
          source_ref || '-retry',definition_version,workflow_source,definition_json,id,2 FROM pipeline_run WHERE number=1`);
      }), /fixture_failure/);
      assert.deepEqual(fixture.query('SELECT MAX(number) AS n FROM pipeline_run').rows, [{ n: '50' }]);
      const next = cli(dispatch, execute);
      assert.equal(next.number, '52');
      cli(['ci', 'cancel', next.number], execute);
      const escaped = path.join(temp, 'escaped.txt');
      fs.writeFileSync(escaped, '\x01'.repeat(16384));
      const secret = ['secret', 'set', 'FIXTURE', '--branch', 'main', '--workflow', '.github/workflows/build.yml'];
      const saved = cli([...secret, '--version', '0', '--body-file', escaped]);
      cli([...secret, '--version', saved.version]);
      assert.ok(fixture.query("SELECT value FROM repository_secret WHERE name='FIXTURE'").rows[0].value === fs.readFileSync(escaped, 'utf8'));
      fs.writeFileSync(escaped, '\x01'.repeat(65536));
      const draft = cli(['release', 'create', 'v0.1', '--target', 'main', '--body-file', escaped]);
      assert.ok(draft.body === fs.readFileSync(escaped, 'utf8'));
      fs.appendFileSync(escaped, 'a');
      cli(['release', 'create', 'v0.2', '--target', 'main', '--body-file', escaped], write, 2);
      const rejected = await fetch(base + '/-/api/v1/repos/root/demo/releases', {
        method: 'POST',
        headers: { Authorization: 'Bearer ' + fs.readFileSync(write, 'utf8').trim(), 'Content-Type': 'application/json' },
        body: JSON.stringify({ tag: 'v0.2', target: 'main', body: fs.readFileSync(escaped, 'utf8') }),
      });
      assert.equal(rejected.status, 400);
      assert.match((await rejected.json()).error.message, /invalid release text/);
      console.log('Native v1 activity pages, compact runs, escaped release and secret writes passed.');
    } finally { fixture.close(); }
    if (process.argv.includes('--contract-only')) return;

    await repositoryAcceptance(base, cliEnv, write, tokenFile);
    return;
  }
  const issue = cli(['issue', 'create', '--title', 'Track CLI', '--body-file', body, '--assignee', '1']);
  assert.equal(issue.number, '1');
  assert.equal(cli(['issue', 'list']).items.length, 1);
  cli(['issue', 'comment', '1', '--body-file', body]);
  cli(['issue', 'edit', '1', '--title', 'Renamed CLI', '--edit-version', '1']);
  const edited = cli(['issue', 'view', '1']).issue;
  assert.equal(edited.description, fs.readFileSync(body, 'utf8'));
  assert.equal(edited.assignee.id, '1');
  const emptyBody = path.join(temp, 'empty.md');
  fs.writeFileSync(emptyBody, '');
  cli(['issue', 'edit', '1', '--edit-version', edited.edit_version, '--body-file', emptyBody, '--assignee', '0']);
  const cleared = cli(['issue', 'view', '1']).issue;
  assert.equal(cleared.title, 'Renamed CLI');
  assert.equal(cleared.description, '');
  assert.equal(cleared.assignee, null);
  cli(['issue', 'close', '1', '--edit-version', cleared.edit_version]);
  assert.equal(cli(['issue', 'view', '1']).issue.status, 'closed');
  assert.equal(mr.number, '1');
  assert.deepEqual(mr.head, { ref: 'feature', sha: source });
  assert.deepEqual(mr.base, { ref: 'main', sha: initial });
  assert.equal(mr.merge_base_sha, initial);
  assert.ok(!('version' in mr));
  cli(['mr', 'merge', '1', '--version', '1'], merge, 2);
  assert.equal(cli(['mr', 'list']).items.length, 1);
  const allDiff = cli(['mr', 'diff', '1']);
  assert.ok(allDiff.patch.includes('+feature'));
  const structuredDiff = ['mr', 'diff', '1', '--format', 'structured'];
  const manifest = cli(structuredDiff);
  assert.equal(manifest.protocol, 'moonhub-diff/1');
  const fileDiff = cli([...structuredDiff, '--file-id', manifest.files[0].id]);
  assert.equal(fileDiff.file.id, manifest.files[0].id);
  assert.equal(fileDiff.error, null);
  assert.ok(fileDiff.document.sections.length);
  assert.equal(allDiff.comparison, 'all');
  assert.equal(allDiff.commit_sha, null);
  const commitDiff = cli(['mr', 'diff', '1', '--commit', source]);
  assert.equal(commitDiff.comparison, 'commit');
  assert.equal(commitDiff.commit_sha, source);
  assert.equal(typeof commitDiff.commit_sha, 'string');
  const annotated = git(['mktag'], 'object ' + source + '\ntype commit\ntag review-tag\ntagger Fixture <fixture@example.invalid> 1704153600 +0000\n\nTag note\n');
  cli(['mr', 'diff', '1', '--commit', annotated], write, 1);
  const rejectedTag = await fetch(base + '/root/demo/merge-requests/1?tab=changes&commit=' + annotated, {headers: {Cookie: cookie}});
  assert.equal(rejectedTag.status, 404);

  assert.equal(commitDiff.base_sha, initial);
  assert.equal(commitDiff.head_sha, source);
  assert.equal(commitDiff.parent_count, 1);
  cli(['mr', 'diff', '1', '--commit', initial], write, 1);
  cli(['mr', 'diff', '1', '--commit', 'HEAD'], write, 1);
  assert.equal(cli(['mr', 'view', '1']).mr.description, fs.readFileSync(body, 'utf8'));
  cli(['mr', 'edit', '1', '--edit-version', '1'], write, 2);
  cli(['mr', 'edit', '1', '--edit-version', '1', '--title', 'English MR title']);
  assert.equal(cli(['mr', 'view', '1']).mr.description, fs.readFileSync(body, 'utf8'));
  cli(['mr', 'edit', '1', '--edit-version', '1', '--title', 'Stale'], write, 1);
  cli(['mr', 'edit', '1', '--edit-version', '2', '--body-file', emptyBody]);
  assert.equal(cli(['mr', 'view', '1']).mr.title, 'English MR title');
  assert.equal(cli(['mr', 'view', '1']).mr.description, '');
  cli(['mr', 'comment', '1', '--body-file', body]);
  const comment = cli(['mr', 'view', '1']).activity.find(a => a.kind === 'comment');
  assert.equal(typeof comment.id, 'string');
  assert.equal(comment.actor_id, '1');
  assert.equal(comment.discussion_id, comment.id);
  let discussion = cli(['mr', 'discussions', '1', '--discussion', comment.id]).discussion;
  assert.equal(discussion.state_version, '1');
  const replyFile = path.join(temp, 'reply.md');
  fs.writeFileSync(replyFile, 'The discussion reply survives deleting the root.');
  const replied = cli(['mr', 'reply', '1', '--discussion', comment.id, '--body-file', replyFile]);
  assert.equal(typeof replied.reply_id, 'string');
  assert.equal(replied.discussion.reply_count, '1');
  assert.equal(replied.discussion.replies[0].id, replied.reply_id);
  discussion = cli(['mr', 'resolve-discussion', '1', '--discussion', comment.id, '--state-version', '1']).discussion;
  assert.equal(discussion.resolved, true);
  assert.equal(discussion.state_version, '2');
  cli(['mr', 'reopen-discussion', '1', '--discussion', comment.id, '--state-version', '1'], write, 1);
  assert.equal(cli(['mr', 'discussions', '1', '--filter', 'resolved']).items.length, 1);
  cli(['mr', 'reply', '1', '--discussion', comment.id, '--body-file', replyFile]);
  assert.equal(cli(['mr', 'discussions', '1', '--discussion', comment.id]).discussion.resolved, true);
  cli(['mr', 'reopen-discussion', '1', '--discussion', comment.id, '--state-version', '2']);
  assert.equal(cli(['mr', 'discussions', '1', '--filter', 'unresolved']).items.length, 1);

  cli(['mr', 'delete-comment', '1', '--comment', comment.id, '--version', '2'], write, 1);
  cli(['mr', 'delete-comment', '1', '--comment', comment.id, '--version', comment.version]);
  const deleted = cli(['mr', 'view', '1']).activity.find(a => a.id === comment.id);
  assert.equal(deleted.kind, 'comment_deleted');
  assert.equal(deleted.body, '');
  assert.equal(cli(['mr', 'discussions', '1', '--discussion', comment.id]).discussion.replies.length, 2);

  const deletedPage = await (await fetch(base + '/root/demo/merge-requests/1', { headers: { Cookie: cookie } })).text();
  assert.ok(!deletedPage.includes('Review this CLI workflow.'), 'deleted comment leaked into browser HTML');
  cli(['mr', 'restore-comment', '1', '--comment', comment.id, '--version', comment.version]);
  assert.equal(cli(['mr', 'view', '1']).activity.find(a => a.id === comment.id).body, fs.readFileSync(body, 'utf8'));
  cli(['mr', 'delete-comment', '1', '--comment', comment.id, '--version', comment.version]);

  const reviewerId = query("SELECT id FROM \"user\" WHERE name_key='reviewer'")[0].id;
  cli(['mr', 'request-review', '1', '--reviewer', String(reviewerId)]);
  const rootCookie = cookie;
  cookie = undefined;
  await form('/-/login', { name_key: 'reviewer', password });
  const reviewToken = await tokenFile('write', 'reviewer');
  const rangeFlags = mr => ['--target', mr.base.ref, '--merge-base-sha', mr.merge_base_sha, '--check-generation', mr.check_generation];
  const reviewArgs = mr => ['mr', 'review', mr.number, '--decision', 'approved', '--commit', mr.head.sha, ...rangeFlags(mr)];
  const mergeArgs = mr => ['mr', 'merge', mr.number, '--match-head-commit', mr.head.sha, ...rangeFlags(mr), '--edit-version', mr.edit_version];
  const reviewed = cli(['mr', 'view', '1']).mr;
  cli(['mr', 'review', '1', '--decision', 'approved', '--commit', source], reviewToken, 2);
  cli(reviewArgs(reviewed), reviewToken);
  cli(reviewArgs({ ...reviewed, head: { sha: initial } }), reviewToken, 1);
  assert.equal(cli(['inbox', 'list']).items.length, 1);
  const notification = cli(['inbox', 'list']).items[0];
  cli(['inbox', 'read', notification.id]);
  assert.equal(cli(['inbox', 'list']).unread, '0');
  const closingIssue = cli(['issue', 'create', '--title', 'Close through CLI merge']);
  const closingBody = path.join(temp, 'closing.md');
  fs.writeFileSync(closingBody, `Closes #${closingIssue.number}`);
  const observedMR = cli(['mr', 'view', '1']).mr;
  const closingMR = cli(['mr', 'edit', '1', '--edit-version', observedMR.edit_version, '--body-file', closingBody]);
  assert.deepEqual(closingMR.closing_issue_numbers, [closingIssue.number]);
  assert.equal(closingMR.head.sha, observedMR.head.sha);
  assert.equal(closingMR.merged_by, null);
  cli(mergeArgs(closingMR), write, 1);
  cli(['mr', 'merge', '1', '--match-head-commit', source], merge, 2);
  assert.equal(JSON.parse(cli(mergeArgs(observedMR), merge, 1).stderr).error.code, 'stale_edit_version');
  assert.equal(cli(['issue', 'view', closingIssue.number]).issue.status, 'open');
  cli(mergeArgs(closingMR), merge);
  await until(() => query('SELECT status FROM merge_request')[0].status === 'merged', 'CLI merge did not complete');
  const mergedMR = cli(['mr', 'view', '1']).mr;
  const merger = query(`SELECT id::text, display_name FROM "user" WHERE name_key = 'root'`)[0];
  assert.deepEqual(mergedMR.merged_by, merger);
  assert.deepEqual(cli(['mr', 'list', '--status', 'merged']).items[0].merged_by, merger);
  assert.equal(git(['rev-parse', 'main']), mergedMR.merged_sha);
  const signature = 'root|' + merger.id + '+root@users.noreply.moonhub.invalid';
  assert.equal(git(['show', '-s', '--format=%an|%ae|%cn|%ce', mergedMR.merged_sha]), signature + '|' + signature);
  assert.equal(cli(['issue', 'view', closingIssue.number]).issue.status, 'closed');
  const run = cli(['ci', 'run', '--branch', 'main', '--workflow', '.github/workflows/build.yml'], execute);
  assert.equal(cli(['ci', 'view', run.number]).run.status, 'queued');
  cli(['ci', 'cancel', run.number], execute);
  assert.equal(cli(['ci', 'view', run.number]).run.conclusion, 'cancelled');
  assert.equal(cli(['ci', 'list']).items.length, 1);
  cli(['ci', 'rerun', run.number], execute);

  // Use a real stalled HTTP peer to exercise the CLI's request deadline and exit code.
  const stalledSockets = new Set();
  const stalled = net.createServer(socket => {
    stalledSockets.add(socket);
    socket.on('close', () => stalledSockets.delete(socket));
    socket.on('data', () => {});
  });
  await new Promise(resolve => stalled.listen(0, '127.0.0.1', resolve));
  try {
    const client = spawn(binary, ['auth', 'status', '--server', `http://127.0.0.1:${stalled.address().port}`, '--allow-http', '--token-file', write, '--json'], { cwd: temp, env: cliEnv, stdio: ['ignore', 'pipe', 'pipe'] });
    let stdout = '', stderr = '';
    client.stdout.on('data', data => { stdout += data; });
    client.stderr.on('data', data => { stderr += data; });
    const timer = setTimeout(() => client.kill('SIGKILL'), 35000);
    try {
      const [code] = await once(client, 'exit');
      assert.equal(code, 1, stderr);
      assert.equal(stdout, '');
      assert.match(stderr, /API request timed out/);
    } finally { clearTimeout(timer); }
  } finally {
    for (const socket of stalledSockets) socket.destroy();
    await new Promise(resolve => stalled.close(resolve));
  }
  const { chromium } = require(path.join(root, 'js/node_modules/playwright'));
  browser = await chromium.launch({ headless: true, executablePath: process.env.PLAYWRIGHT_CHROMIUM_EXECUTABLE_PATH });
  const context = await browser.newContext({ viewport: { width: 1440, height: 1000 } });
  const split = rootCookie.indexOf('=');
  await context.addCookies([{ name: rootCookie.slice(0, split), value: rootCookie.slice(split + 1), url: base }]);
  const page = await context.newPage();
  page.on('pageerror', error => console.error('Browser error:', error.message));
  if (process.env.MOONHUB_ATTACHMENTS_SMOKE === '1') {
    await require('./attachments-smoke.cjs')({ page, cli, query, base, root, temp, browser, context, git, blob, tree, github, initial });
    return;
  }

  // Real browser controls, per-discussion drafts, resolved disclosure and mobile layout.
  fs.writeFileSync(replyFile, 'Please confirm the follow-up behavior.');
  cli(['mr', 'comment', '1', '--body-file', replyFile]);
  const uiThread = cli(['mr', 'discussions', '1']).items[0].id;
  const mrUrl = base + '/root/demo/merge-requests/1';
  await page.goto(mrUrl);
  const firstThread = page.locator('#discussion-' + comment.id);
  const secondThread = page.locator('#discussion-' + uiThread);
  await firstThread.locator('.discussion-reply > summary').click();
  await secondThread.locator('.discussion-reply > summary').click();
  await fillMarkdown(firstThread.locator('textarea[name=body]'), 'Draft for the first thread');
  await fillMarkdown(secondThread.locator('textarea[name=body]'), 'Draft for the second thread');
  await page.reload();
  assert.equal(await firstThread.locator('textarea[name=body]').inputValue(), 'Draft for the first thread');
  assert.equal(await secondThread.locator('textarea[name=body]').inputValue(), 'Draft for the second thread');
  // Restoring a draft opens its reply form. Clicking the summary would close it.
  assert.equal(await secondThread.locator('details.discussion-reply').evaluate(element => element.open), true);
  await secondThread.getByRole('button', { name: 'Send reply', exact: true }).click();
  await page.waitForURL(url => url.searchParams.has('discussion') && url.searchParams.has('comment'));
  await secondThread.getByText('Draft for the second thread', { exact: true }).waitFor();
  await secondThread.getByRole('button', { name: 'Resolve discussion', exact: true }).click();
  await page.waitForURL(url => url.searchParams.get('discussion') === uiThread && !url.searchParams.has('comment'));
  await page.locator('#discussion-' + uiThread).getByText(/^Resolved by/).waitFor();
  await page.goto(mrUrl);
  assert.equal(await page.locator('#discussion-' + uiThread).getAttribute('open'), null);
  await firstThread.locator('.discussion-reply > summary').click();
  const reviewDir = path.join(output, 'discussions');
  fs.mkdirSync(reviewDir, { recursive: true });
  await page.evaluate(() => window.scrollTo(0, 0));
  await page.screenshot({ path: path.join(reviewDir, 'desktop.png'), fullPage: true });
  await page.setViewportSize({ width: 390, height: 844 });
  await page.waitForFunction(() => (document.querySelector('#app-sidebar')?.getBoundingClientRect().right ?? 0) <= 1);
  assert.ok(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth), 'discussion overflow mobile');
  await page.evaluate(() => window.scrollTo(0, 0));
  await page.screenshot({ path: path.join(reviewDir, 'mobile.png'), fullPage: true });
  await secondThread.getByText(/^Resolved by/).waitFor();
  await page.locator('#discussion-' + uiThread).getByRole('button', { name: 'Reopen discussion', exact: true }).click();
  await page.waitForURL(url => url.searchParams.get('discussion') === uiThread && !url.searchParams.has('comment'));
  const reopenedThread = page.locator('#discussion-' + uiThread);
  await reopenedThread.locator('.inline-comment-menu > summary').first().click();
  await reopenedThread.getByRole('button', { name: 'Delete comment', exact: true }).first().click();
  await page.waitForURL(url => url.searchParams.get('comment') === uiThread);
  await reopenedThread.getByText('Comment deleted.', { exact: true }).waitFor();
  assert.equal(await reopenedThread.getByText('Draft for the second thread', { exact: true }).isVisible(), true);
  await reopenedThread.locator('.inline-comment-menu > summary').first().click();
  await reopenedThread.getByRole('button', { name: 'Restore comment', exact: true }).click();
  await reopenedThread.getByText('Please confirm the follow-up behavior.', { exact: true }).waitFor();
  const noScript = await browser.newContext({ javaScriptEnabled: false });
  await noScript.addCookies([{ name: rootCookie.slice(0, split), value: rootCookie.slice(split + 1), url: base }]);
  const nativePage = await noScript.newPage();
  await nativePage.goto(mrUrl + '?discussion=' + uiThread);
  await nativePage.locator('#discussion-' + uiThread + ' .discussion-reply > summary').click();
  await nativePage.getByRole('textbox', { name: 'Reply to discussion #' + uiThread }).fill('Reply without JavaScript');
  await nativePage.getByRole('button', { name: 'Send reply', exact: true }).click();
  await nativePage.getByText('Reply without JavaScript', { exact: true }).first().waitFor();
  await noScript.close();
  // Commit review retains the MR context and supports native GET navigation.
  const comparisonTree = tree(['040000 tree ' + github + '\t.github', '100644 blob ' + blob('follow-up\n') + '\tREADME.md']);
  const longSubject = 'Fix review feedback ' + '长提交主题'.repeat(35);
  const reviewBase = git(['commit-tree', featureTree, '-p', source, '-m', 'Prepare commit review']);
  const followUp = git(['commit-tree', comparisonTree, '-p', reviewBase, '-m', longSubject]);
  git(['update-ref', 'refs/heads/commit-review', followUp]);
  const commitMr = cli(['mr', 'create', '--title', 'Review changes by commit', '--source', 'commit-review', '--target', 'main']);
  const commitMrUrl = base + '/root/demo/merge-requests/' + commitMr.number;
  const selectedDiff = cli(['mr', 'diff', commitMr.number, '--commit', followUp]);
  assert.equal(selectedDiff.base_sha, reviewBase);
  assert.ok(selectedDiff.patch.includes('-feature\n+follow-up'));
  await page.setViewportSize({ width: 1440, height: 1000 });
  await page.goto(commitMrUrl + '?tab=commits');
  await page.locator('.mr-main a.pr-commit-subject[href*="commit=' + followUp + '"]').click();
  await page.waitForURL(url => url.searchParams.get('commit') === followUp);
  assert.equal(await page.locator('#mr-commit').inputValue(), followUp);
  await page.locator('.workspace-toolbar [data-review-open]').click();
  await page.getByText('Reviews apply to the full pull request.', { exact: false }).waitFor();
  await page.keyboard.press('Escape');
  await page.locator('.structured-file-body .diff-source').first().waitFor();
  const commitReviewDir = path.join(root, '_build/cli-smoke/mr-commit-diffs');
  fs.mkdirSync(commitReviewDir, { recursive: true });
  await page.evaluate(() => window.scrollTo(0, 0));
  await page.screenshot({ path: path.join(commitReviewDir, 'desktop.png'), fullPage: true });
  await page.locator('#mr-commit').selectOption(reviewBase);
  await page.waitForURL(url => url.searchParams.get('commit') === reviewBase);
  await page.reload();
  assert.equal(await page.locator('#mr-commit').inputValue(), reviewBase);
  await page.goBack();
  assert.equal(new URL(page.url()).searchParams.get('commit'), followUp);
  await page.goForward();
  assert.equal(new URL(page.url()).searchParams.get('commit'), reviewBase);
  await page.locator('#mr-commit').selectOption('');
  await page.waitForURL(url => url.searchParams.get('commit') === '');
  await page.locator('.mr-range-summary code[title="' + followUp + '"]').waitFor();
  assert.deepEqual(await page.locator('.mr-range-summary code').evaluateAll(nodes => nodes.map(el => el.title)), [commitMr.merge_base_sha, followUp]);
  await page.locator('#mr-commit').selectOption(followUp);
  await page.waitForURL(url => url.searchParams.get('commit') === followUp);
  await page.setViewportSize({ width: 390, height: 844 });
  await page.waitForFunction(() => (document.querySelector('#app-sidebar')?.getBoundingClientRect().right ?? 0) <= 1);
  await page.locator('.structured-file-body .diff-source').first().waitFor();
  assert.ok(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth), 'per-commit changes overflow mobile');
  await page.evaluate(() => window.scrollTo(0, 0));
  await page.screenshot({ path: path.join(commitReviewDir, 'mobile.png'), fullPage: true });
  const newer = git(['commit-tree', featureTree, '-p', followUp, '-m', 'New revision']);
  git(['update-ref', 'refs/heads/commit-review', newer]);
  await reconcileMergeHead(database, Number(commitMr.number), newer);
  await page.reload();
  await page.getByText('Viewing a saved comparison.', { exact: false }).waitFor();
  assert.equal(await page.locator('#mr-commit').inputValue(), followUp);
  await page.getByRole('link', { name: 'View current pull request' }).click();
  await page.waitForURL(url => !url.searchParams.has('head_sha') && !url.searchParams.has('commit'));
  await page.locator('.mr-range-summary code[title="' + newer + '"]').waitFor();
  assert.equal(await page.locator('#mr-commit').inputValue(), '');
  const nativeChanges = await browser.newContext({ javaScriptEnabled: false });
  await nativeChanges.addCookies([{ name: rootCookie.slice(0, split), value: rootCookie.slice(split + 1), url: base }]);
  const nativeDiff = await nativeChanges.newPage();
  await nativeDiff.goto(commitMrUrl + '?tab=changes&' + new URLSearchParams({ base_sha: commitMr.merge_base_sha, head_sha: followUp, target: 'main', target_sha: commitMr.base.sha }));
  await nativeDiff.locator('#mr-commit').selectOption(followUp);
  await nativeDiff.locator('.mr-comparison-form').getByRole('button', { name: 'View', exact: true }).click();
  await nativeDiff.waitForURL(url => url.searchParams.get('commit') === followUp);
  await nativeDiff.locator('[data-diff-fallback] a[href*="file_id="]').first().click();
  assert.match(await nativeDiff.locator('[data-diff-fallback]').textContent(), /feature[\s\S]*follow-up/);
  await nativeChanges.close();
  // Immutable anchors use a separate fixture so discussion counts stay stable.
  const inlineTree = tree(['040000 tree ' + github + '\t.github', '100644 blob ' + blob('alpha\nbeta\ngamma\n') + '\t评审 name.md']);
  const inlineBase = git(['commit-tree', inlineTree, '-p', initial, '-m', 'Prepare inline review']);
  const inlineChangedTree = tree(['040000 tree ' + github + '\t.github', '100644 blob ' + blob('inserted\nalpha\nchanged\ngamma\n') + '\t评审 name.md']);
  const inlineHead = git(['commit-tree', inlineChangedTree, '-p', inlineBase, '-m', 'Review exact lines']);
  git(['update-ref', 'refs/heads/inline-review', inlineHead]);
  const inlineMr = cli(['mr', 'create', '--title', 'Review code at its exact location', '--source', 'inline-review', '--target', 'main']);
  cli(['mr', 'request-review', inlineMr.number, '--reviewer', String(reviewerId)]);
  const inlineUrl = base + '/root/demo/merge-requests/' + inlineMr.number;
  const anchored = cli(['mr', 'inline-comment', inlineMr.number, '--base-sha', inlineMr.merge_base_sha, '--head-sha', inlineHead, '--target', 'main', '--target-sha', inlineMr.base.sha, '--commit', inlineHead, '--path', '评审 name.md', '--side', 'old', '--start-line', '2', '--end-line', '2', '--body-file', replyFile]).discussion;
  assert.equal(anchored.anchor.base_sha, inlineBase);
  assert.equal(anchored.anchor.head_sha, inlineHead);
  assert.equal(anchored.anchor.context, '2: beta\n');
  assert.equal(anchored.anchor.start_line, '2');
  const inlineReviewDir = path.join(root, '_build/cli-smoke/mr-inline-editor');
  fs.mkdirSync(inlineReviewDir, {recursive:true});
  await page.setViewportSize({width:1440,height:1000});
  await page.goto(inlineUrl + '?tab=changes&commit=' + inlineHead);
  await page.locator('.structured-file-body .diff-source').first().waitFor();
  await page.locator('.structured-inline-thread').first().waitFor();
  const line = (side, number) => page.getByRole('button', { name: side + ' line ' + number, exact: true });
  await line('new', 1).click();
  const editor = page.getByRole('region', {name:'New code discussion',exact:true});
  const inlineForm = page.locator('[data-inline-form]');
  await editor.waitFor();
  assert.equal(await inlineForm.locator('[name=path]').inputValue(), '评审 name.md');
  assert.ok(Number(await inlineForm.locator('[name=start_line]').inputValue()) > 0);
  assert.equal(await inlineForm.locator('[name=path]').isVisible(), false, 'location fields should be bound automatically');
  await until(() => inlineForm.locator('textarea[name=body]').evaluate(node => node.closest('.markdown-editor').querySelector('.CodeMirror')?.CodeMirror.hasFocus()), 'inline editor did not focus');
  const draftAnchor = await inlineForm.evaluate(form => Object.fromEntries(['path','side','start_line','end_line'].map(name => [name,form.elements.namedItem(name).value])));
  let releaseUpload;
  const uploadGate = new Promise(resolve => { releaseUpload = resolve; });
  await page.route('**/root/demo/attachments?*', async route => { await uploadGate; await route.continue(); });
  await inlineForm.locator('input[type=file]').setInputFiles({ name: 'anchor.png', mimeType: 'image/png', buffer: Buffer.from('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jWZkAAAAASUVORK5CYII=', 'base64') });
  await page.waitForFunction(() => document.querySelector('[data-inline-form] textarea').dataset.imageUploadPending === 'true');
  await editor.getByRole('button', {name:'Cancel',exact:true}).click();
  await editor.waitFor({state:'detached'});
  await line('new', 1).click(); await editor.waitFor();
  assert.deepEqual(await inlineForm.evaluate(form => Object.fromEntries(['path','side','start_line','end_line'].map(name => [name,form.elements.namedItem(name).value]))), draftAnchor);
  await editor.getByRole('button', {name:'Discard draft',exact:true}).click();
  assert.ok((await inlineForm.locator('.markdown-editor-status').textContent()).includes('Wait for file uploads'));
  releaseUpload();
  await page.waitForFunction(() => document.querySelector('[data-inline-form] textarea').value.includes('/attachments/'));
  await page.unroute('**/root/demo/attachments?*');
  await fillMarkdown(inlineForm.locator('textarea[name=body]'), 'Retained draft at original lines.');
  await editor.getByRole('button', {name:'Cancel',exact:true}).click();
  await editor.waitFor({state:'detached'});
  assert.equal(await inlineForm.locator('textarea[name=body]').inputValue(), 'Retained draft at original lines.');
  await line('new', 1).click();
  await editor.waitFor();
  await line('new', 4).click();
  await editor.getByText(/Your draft keeps its original comparison/).waitFor();
  assert.deepEqual(await inlineForm.evaluate(form => Object.fromEntries(['path','side','start_line','end_line'].map(name => [name,form.elements.namedItem(name).value]))), draftAnchor, 'new selection retargeted an existing draft');
  await page.getByRole('button', {name:'Unified',exact:true}).click();
  await editor.waitFor();
  assert.equal(await inlineForm.locator('textarea[name=body]').inputValue(), 'Retained draft at original lines.');
  await fillMarkdown(inlineForm.locator('textarea[name=body]'), 'Check this exact line in the selected commit.');
  const assertInlineLayout = async () => {
    await until(() => page.locator('.structured-file-body').first().evaluate(host => {
      const bounds = host.getBoundingClientRect();
      const annotations = host.querySelectorAll('.structured-inline-composer, .structured-inline-thread');
      return annotations.length > 0 && [...annotations].every(node => node.getBoundingClientRect().bottom <= bounds.bottom + 1);
    }), 'inline content clipped by diff height');
  };
  await assertInlineLayout();
  assert.equal(await editor.locator('[data-inline-discard]').evaluate(node => getComputedStyle(node).backgroundColor), 'rgba(0, 0, 0, 0)', 'discard must remain a secondary action');
  await page.evaluate(() => window.scrollTo(0,0));
  await page.screenshot({path:path.join(inlineReviewDir,'editor-desktop.png'),fullPage:true});
  await page.setViewportSize({width:390,height:844});
  await page.waitForFunction(() => (document.querySelector('#app-sidebar')?.getBoundingClientRect().right ?? 0) <= 1);
  assert.ok(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth), 'inline editor overflow mobile');
  await assertInlineLayout();
  await page.evaluate(() => window.scrollTo(0,0));
  await page.screenshot({path:path.join(inlineReviewDir,'editor-mobile.png'),fullPage:true});
  await page.setViewportSize({width:1440,height:1000});
  await inlineForm.getByRole('button', { name: 'Comment', exact: true }).click();
  const created = page.locator('.structured-inline-thread .mr-discussion').filter({hasText:'Check this exact line in the selected commit.'});
  await created.waitFor();
  const createdDiscussionId = (await created.getAttribute('id')).slice('discussion-'.length);
  const thread = page.locator('.structured-inline-thread #discussion-' + createdDiscussionId);
  assert.equal(await page.locator('#discussion-' + createdDiscussionId).count(), 1, 'duplicate discussion IDs');
  await thread.locator('.discussion-reply > summary').click();
  await fillMarkdown(thread.locator('.discussion-reply textarea[name=body]'), 'Reply beside the exact code.');
  await assertInlineLayout();
  await thread.getByRole('button', {name:'Send reply',exact:true}).click();
  await thread.locator('.discussion-replies').getByText('Reply beside the exact code.',{exact:true}).waitFor();
  assert.equal(new URL(page.url()).searchParams.get('commit'), inlineHead);
  await page.reload();
  await thread.locator('.discussion-replies').getByText('Reply beside the exact code.',{exact:true}).waitFor();
  await thread.getByRole('button', {name:'Resolve comment',exact:true}).click();
  await thread.locator('.discussion-state[data-resolved=true]').waitFor();
  if (!await thread.evaluate(node => node.open)) await thread.locator(':scope > summary').click();
  await thread.getByRole('button', {name:'Reopen comment',exact:true}).click();
  await until(() => page.locator('.structured-inline-thread #discussion-' + createdDiscussionId).getByRole('button', {name:'Resolve comment',exact:true}).isVisible(), 'discussion did not reopen');
  await page.goto(inlineUrl + '?tab=changes&commit=' + inlineHead);
  await line('new', 1).click();
  await editor.waitFor();
  await fillMarkdown(inlineForm.locator('textarea[name=body]'), 'Discard only this draft.');
  await editor.getByRole('button',{name:'Discard draft',exact:true}).click();
  await editor.waitFor({state:'detached'});
  assert.equal(await inlineForm.locator('textarea[name=body]').inputValue(), '');
  await page.getByRole('button', {name:'Unified',exact:true}).click();
  await line('old', 2).click();
  await line('new', 4).click({modifiers:['Shift']});
  await editor.waitFor();
  assert.equal(await inlineForm.locator('[name=side]').inputValue(), 'new');
  assert.equal(await inlineForm.locator('[name=start_line]').inputValue(), '4');
  assert.equal(await inlineForm.locator('[name=end_line]').inputValue(), '4');
  await editor.getByRole('button',{name:'Cancel',exact:true}).click();
  await line('new', 2).click();
  await line('new', 4).click({modifiers:['Shift']});
  await editor.waitFor();
  assert.equal(await inlineForm.locator('[name=side]').inputValue(), 'new');
  assert.equal(await inlineForm.locator('[name=start_line]').inputValue(), '2');
  assert.equal(await inlineForm.locator('[name=end_line]').inputValue(), '4');
  await fillMarkdown(inlineForm.locator('textarea[name=body]'), 'Keep this selected range after reload.');
  await page.reload();
  await line('new', 4).click();
  await editor.waitFor();
  assert.equal(await inlineForm.locator('textarea[name=body]').inputValue(), 'Keep this selected range after reload.');
  assert.equal(await inlineForm.locator('[name=start_line]').inputValue(), '2');
  assert.equal(await inlineForm.locator('[name=end_line]').inputValue(), '4');
  const collapse = page.getByRole('button', {name: 'Collapse 评审 name.md', exact:true});
  await collapse.click();
  await page.getByText('Send or discard this draft before collapsing the file.').waitFor();
  assert.equal(await inlineForm.locator('textarea[name=body]').inputValue(), 'Keep this selected range after reload.');
  await editor.getByRole('button',{name:'Discard draft',exact:true}).click();
  await editor.waitFor({state:'detached'});
  assert.equal(await inlineForm.locator('textarea[name=body]').inputValue(), '');
  await collapse.click();
  await page.getByRole('button',{name:'Expand 评审 name.md',exact:true}).click();
  await page.locator('.structured-inline-thread #discussion-' + anchored.id).waitFor();
  await page.goto(inlineUrl);
  await page.locator('#discussion-' + anchored.id + ' .discussion-anchor a').click();
  await page.waitForURL(url => url.searchParams.get('code') === anchored.id);
  await page.locator('.structured-file-body .diff-source').first().waitFor();
  await page.locator('.structured-inline-thread #discussion-' + anchored.id).waitFor();
  await assertInlineLayout();
  await page.evaluate(() => window.scrollTo(0,0));
  await page.screenshot({path:path.join(inlineReviewDir,'desktop.png'),fullPage:true});
  await page.setViewportSize({width:390,height:844});
  await page.waitForFunction(() => (document.querySelector('#app-sidebar')?.getBoundingClientRect().right ?? 0) <= 1);
  await page.locator('.structured-file-body .diff-source').first().waitFor();
  assert.ok(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth), 'inline review overflow mobile');
  await assertInlineLayout();
  await page.evaluate(() => window.scrollTo(0,0));
  await page.screenshot({path:path.join(inlineReviewDir,'mobile.png'),fullPage:true});
  const nativeInline = await browser.newContext({javaScriptEnabled:false});
  await nativeInline.addCookies([{name:rootCookie.slice(0,split),value:rootCookie.slice(split+1),url:base}]);
  const nativeInlinePage = await nativeInline.newPage();
  await nativeInlinePage.goto(inlineUrl + '?tab=changes&commit=' + inlineHead);
  await nativeInlinePage.getByText('Comment on a line range', { exact: true }).click();
  const nativeForm = nativeInlinePage.locator('details.inline-composer form');
  await nativeForm.getByLabel('File path').fill('评审 name.md');
  await nativeForm.getByLabel('Side').selectOption('new');
  await nativeForm.getByLabel('Start line').fill('2');
  await nativeForm.getByLabel('End line').fill('999');
  await nativeForm.getByLabel('Comment').fill('A range discussion without JavaScript.');
  const submitRange = () => Promise.all([
    nativeInlinePage.waitForResponse(response => response.request().method() === 'POST' &&
      new URL(response.url()).pathname.endsWith('/inline-comment')),
    nativeForm.getByRole('button', { name: 'Comment', exact: true }).click(),
  ]);
  const [invalidRange] = await submitRange();
  assert.equal(invalidRange.status(), 400);
  assert.equal(await nativeForm.getByLabel('File path').inputValue(), '评审 name.md');
  assert.equal(await nativeForm.getByLabel('Start line').inputValue(), '2');
  assert.equal(await nativeForm.getByLabel('Comment').inputValue(), 'A range discussion without JavaScript.');
  await nativeForm.getByLabel('End line').fill('3');
  const [posted] = await submitRange();
  assert.equal(posted.status(), 303);
  const submitted = new URL(posted.headers().location, inlineUrl);
  assert.equal(submitted.searchParams.get('commit'), inlineHead);
  assert.equal(submitted.searchParams.get('head_sha'), inlineHead);
  assert.equal(submitted.searchParams.get('base_sha'), inlineMr.merge_base_sha);
  await nativeInlinePage.getByText('A range discussion without JavaScript.',{exact:true}).waitFor();
  await nativeInline.close();
  const inboxInline = cli(['inbox','--filter','all'],reviewToken).items.find(item => item.number === inlineMr.number && item.comment_id);
  assert.ok(inboxInline,'inline notification missing');
  await page.goto(base+inboxInline.url);
  assert.equal(new URL(page.url()).searchParams.get('commit'), inlineHead);
  const retained = cli(['mr','discussions',inlineMr.number,'--discussion',anchored.id]).discussion;
  assert.equal(retained.anchor.context,'2: beta\n');
  // Large subjects must not make small diffs inaccessible through the selector.
  let metadataHead = reviewBase;
  const hugeSubject = '中'.repeat(8000);
  for (let i = 0; i < 90; i++) metadataHead = git(['commit-tree', comparisonTree, '-p', metadataHead], hugeSubject + ' ' + i + '\n');
  git(['update-ref', 'refs/heads/large-metadata', metadataHead]);
  const metadataMr = cli(['mr', 'create', '--title', 'Bounded metadata previews', '--source', 'large-metadata', '--target', 'main']);
  const metadataUrl = base + '/root/demo/merge-requests/' + metadataMr.number;
  for (const query of ['?tab=changes', '?tab=changes&commit=' + metadataHead, '?tab=changes&commit=' + reviewBase, '?tab=commits']) {
    const response = await fetch(metadataUrl + query, {headers: {Cookie: cookie}});
    assert.equal(response.status, 200);
    const html = await response.text();
    assert.ok(Buffer.byteLength(html) < 500000, `${query} returned ${Buffer.byteLength(html)} bytes`);
    assert.ok(!html.includes('Git output is too large'));
  }
  const metadataDiff = cli(['mr', 'diff', metadataMr.number, '--commit', metadataHead]);
  assert.equal(metadataDiff.commit_sha, metadataHead);
  assert.equal(typeof metadataDiff.commit_sha, 'string');
  // Discussion responses must fit the CLI budget, and notification targets must
  // still find an old thread/reply after it falls outside the overview page.
  const rootToken = fs.readFileSync(write, 'utf8').trim();
  const reviewerToken = fs.readFileSync(reviewToken, 'utf8').trim();
  const apiBase = base + '/-/api/v1/repos/root/demo/mrs/1/';
  async function discussionPost(action, payload, secret = rootToken) {
    const response = await fetch(apiBase + action, { method: 'POST', headers: { Authorization: 'Bearer ' + secret, 'Content-Type': 'application/json' }, body: JSON.stringify(payload) });
    assert.equal(response.status, 200);
    return response.json();
  }
  const largeBody = '中'.repeat(19999);
  for (let i = 0; i < 18; i++) {
    await discussionPost('comment', { body: largeBody });
    const id = String(query('SELECT MAX(id) AS id FROM merge_discussion')[0].id);
    for (let j = 0; j < 3; j++) await discussionPost('reply', { discussion: id, body: largeBody });
  }
  const previews = cli(['mr', 'discussions', '1']);
  assert.ok(Buffer.byteLength(JSON.stringify(previews)) < 4194304);
  assert.equal(previews.items[0].root.body_truncated, true);
  assert.equal([...previews.items[0].root.body].length, 512);
  assert.equal(cli(['mr', 'discussions', '1', '--discussion', previews.items[0].id]).discussion.root.body, largeBody);
  for (let i = 0; i < 33; i++) await discussionPost('comment', { body: 'Newer notification fixture ' + i });
  for (let i = 0; i < 51; i++) await discussionPost('reply', { discussion: comment.id, body: 'Paged follow-up ' + i }, reviewerToken);
  const targetNotification = cli(['inbox', 'list', '--filter', 'all']).items.find(item => item.comment_id && item.discussion_id === comment.id);
  assert.ok(targetNotification.url.includes('discussion=' + comment.id + '&comment='));
  let landing = await (await fetch(base + targetNotification.url, { headers: { Cookie: rootCookie } })).text();
  assert.ok(landing.includes('id="comment-' + targetNotification.comment_id + '"'));
  const token = landing.match(/name="csrf_token" value="([^"]+)"/)[1];
  for (const action of ['delete-comment', 'restore-comment']) {
    const response = await fetch(base + '/root/demo/merge-requests/1/' + action, { method: 'POST', redirect: 'manual', headers: { Cookie: rootCookie }, body: new URLSearchParams({ csrf_token: token, discussion: comment.id, comment: targetNotification.comment_id, version: '1' }) });
    assert.equal(response.status, 303);
    const location = response.headers.get('location');
    assert.ok(location.includes('discussion_page=2&comment=' + targetNotification.comment_id + '#comment-' + targetNotification.comment_id));
    landing = await (await fetch(base + location, { headers: { Cookie: rootCookie } })).text();
    assert.ok(landing.includes('id="comment-' + targetNotification.comment_id + '"'));
    if (action === 'delete-comment') assert.ok(landing.includes('Restore comment'));
  }
  const state = cli(['mr', 'discussions', '1', '--discussion', comment.id]).discussion;
  await discussionPost('resolve-discussion', { discussion: comment.id, state_version: state.state_version });
  const resolvedEvent = cli(['inbox', 'list', '--filter', 'all'], reviewToken).items.find(item => item.kind === 'discussion_resolved');
  assert.ok(resolvedEvent.url.includes('discussion=' + comment.id));
  assert.ok((await (await fetch(base + resolvedEvent.url, { headers: { Cookie: rootCookie } })).text()).includes('id="discussion-' + comment.id + '"'));


  await page.setViewportSize({ width: 1440, height: 1000 });
  await page.goto(base + '/-/settings/tokens');
  await page.screenshot({ path: path.join(output, 'tokens-desktop.png'), fullPage: true });
  await page.setViewportSize({ width: 390, height: 844 });
  await page.waitForFunction(() => (document.querySelector('#app-sidebar')?.getBoundingClientRect().right ?? 0) <= 1);
  assert.ok(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth), 'tokens overflow mobile');
  await page.screenshot({ path: path.join(output, 'tokens-mobile.png'), fullPage: true });
  await page.setViewportSize({ width: 1440, height: 1000 });
  await page.getByLabel('Name', { exact: true }).fill('Retain this token request');
  await page.getByLabel('Run CI').check();
  await page.getByLabel('Expires in days', { exact: true }).evaluate(el => el.removeAttribute('max'));
  await page.getByLabel('Expires in days', { exact: true }).fill('366');
  const [invalidToken] = await Promise.all([
    page.waitForResponse(response => response.request().method() === 'POST' &&
      new URL(response.url()).pathname === '/-/settings/tokens'),
    page.getByRole('button', { name: 'Create token', exact: true }).click(),
  ]);
  assert.equal(invalidToken.status(), 400);
  await page.getByRole('alert').waitFor();
  assert.equal(await page.getByLabel('Name', { exact: true }).inputValue(), 'Retain this token request');
  assert.equal(await page.getByLabel('Run CI').isChecked(), true);
  assert.equal(await page.getByLabel('Expires in days', { exact: true }).inputValue(), '366');
  await page.screenshot({ path: path.join(output, 'tokens-error-desktop.png'), fullPage: true });
  await page.setViewportSize({ width: 390, height: 844 });
  await page.waitForFunction(() => (document.querySelector('#app-sidebar')?.getBoundingClientRect().right ?? 0) <= 1);
  await page.screenshot({ path: path.join(output, 'tokens-error-mobile.png'), fullPage: true });
  // Exercise actual CLI serialization of --target with a fresh comparison.
  git(['update-ref', 'refs/heads/retarget-base', initial]);
  git(['update-ref', 'refs/heads/retarget-release', initial]);
  const retargetMR = cli(['mr', 'create', '--title', 'Retarget CLI', '--source', 'feature', '--target', 'retarget-base', '--body-file', body]);
  const retargeted = cli(['mr', 'edit', retargetMR.number, '--target', 'retarget-release', '--edit-version', '1']);
  assert.equal(retargeted.base.ref, 'retarget-release');
  assert.equal(retargeted.title, 'Retarget CLI');
  assert.equal(retargeted.description, fs.readFileSync(body, 'utf8'));
  assert.equal(retargeted.head.sha, retargetMR.head.sha);
  assert.equal(retargeted.edit_version, '2');
  cli(['mr', 'edit', retargetMR.number, '--target', 'retarget-base', '--edit-version', '1'], write, 1);
  assert.equal(cli(['mr', 'diff', retargetMR.number, '--base-sha', retargetMR.merge_base_sha, '--head-sha', retargetMR.head.sha, '--target', retargetMR.base.ref, '--target-sha', retargetMR.base.sha]).target, 'retarget-base');
  assert.equal(cli(['mr', 'edit', retargetMR.number, '--target', 'retarget-release', '--edit-version', '2']).edit_version, '2');
  for (const code of ['stale_target', 'stale_generation']) {
    if (code === 'stale_generation') {
      cli(['mr', 'edit', retargetMR.number, '--target', 'retarget-base', '--edit-version', retargeted.edit_version]);
    }
    assert.equal(JSON.parse(cli(reviewArgs(retargetMR), reviewToken, 1).stderr).error.code, code);
    assert.equal(JSON.parse(cli(mergeArgs(retargetMR), merge, 1).stderr).error.code, code);
    assert.equal(git(['rev-parse', 'retarget-base']), initial);
    assert.equal(git(['rev-parse', 'retarget-release']), initial);
  }
  cookie = rootCookie;
  const tokenPage = await (await fetch(base + '/-/settings/tokens', { headers: { Cookie: cookie } })).text();
  const csrf = tokenPage.match(/name="csrf_token" value="([^"]+)"/)[1];
  const id = query("SELECT id FROM access_token WHERE name='author'")[0].id;
  await form(`/-/settings/tokens/${id}/revoke`, { csrf_token: csrf });
  cli(['mr', 'list'], write, 1);
  execFileSync(binary, ['auth', 'logout'], { cwd: temp, env: cliEnv, stdio: 'pipe' });
  assert.ok(!fs.existsSync(credentials));
  fs.writeFileSync(path.join(output, 'receipt.json'), JSON.stringify({ status: 'passed', cases: ['token UI create/revoke and form preservation', 'login replacement corrupt-state recovery empty-XDG fallback and private storage', 'MR create/view/partial edit/clear/stale rejection/request/review/merge', 'MR target edit serialization, stale rejection, history and no-op', 'MR discussion CLI reply/resolve/reopen/filter/stale state and delete compatibility', 'browser replies, separate drafts, resolve/reopen, deletion, mobile layout and no-script forms', 'Issue partial edit explicit field clearing comment/close', 'Inbox read', 'CI run/view/cancel/rerun', 'real HTTP deadline and transport exit code', 'desktop/mobile token settings', 'bounded multibyte discussion previews and complete detail', 'old-thread notification links and page-two delete/restore anchors', 'per-commit MR CLI diff, in-context navigation, selection, history, historical SHA ranges, desktop/mobile and no-script forms', 'nullable string commit SHA, annotated tag rejection, bounded large commit metadata and small diff access', 'inline CLI anchors, gutter and range editors, fixed draft anchors across cancel/reload/collapse, complete in-diff reply/resolve/reopen, desktop/mobile layout and no-script ranges'], secretsPrinted: false }, null, 2));
  console.log('Collaboration CLI acceptance passed.');
}
async function repositoryAcceptance(base, cliEnv, write, tokenFile) {
  // Exercise account keys, repository provisioning, Git push and MR creation.
  function accountCli(args, token = write, expected = 0, { cwd = temp, extraEnv = {} } = {}) {
    const result = spawnSync(binary, [
      ...args, '--server', base, '--allow-http', '--token-file', token,
    ], { cwd, env: { ...cliEnv, ...extraEnv }, encoding: 'utf8', timeout: 65000 });
    assert.ifError(result.error);
    const secret = fs.readFileSync(token, 'utf8');
    assert.ok(!result.stdout.includes(secret) && !result.stderr.includes(secret), 'CLI exposed a token');
    assert.equal(result.status, expected, result.stdout + result.stderr);
    return result.stdout;
  }
  const serverHelp = execFileSync(serverBinary, ['--help'], { cwd: temp, env: cliEnv, encoding: 'utf8' });
  assert.match(serverHelp, /\bserve\b/);
  assert.match(serverHelp, /\brepo-create\b/);
  assert.doesNotMatch(serverHelp, /^\s+(repo|mr|issue|auth)\s/m);
  const help = execFileSync(binary, ['--help'], { cwd: temp, env: cliEnv, encoding: 'utf8' });
  for (const name of ['auth', 'repo', 'mr', 'issue']) {
    assert.match(help, new RegExp('\\b' + name + '\\b'));
  }
  assert.doesNotMatch(help, /^\s+(serve|repo-create|storage-check)\s/m);
  const reader = await tokenFile('read', 'reader');
  const sshToken = await tokenFile('ssh', 'ssh');
  const keyFile = path.join(temp, 'cli-key');
  execFileSync('ssh-keygen', ['-q', '-t', 'ed25519', '-N', '', '-f', keyFile]);
  accountCli(['ssh-key', 'add', '--title', 'CLI smoke', '--key-file', keyFile], sshToken, 2);
  accountCli(['ssh-key', 'list', '--json'], write, 1);
  const added = JSON.parse(accountCli([
    'ssh-key', 'add', '--title', 'CLI smoke', '--key-file', keyFile + '.pub', '--json',
  ], sshToken));
  const listed = JSON.parse(accountCli(['ssh-key', 'list', '--json'], sshToken));
  assert.ok(listed.items.some(key => key.id === added.id && key.revoked_at === null));
  const repoName = 'root/cli-created.git';
  accountCli(['repo', 'create', repoName], reader, 1);
  const createdJson = JSON.parse(accountCli([
    'repo', 'create', repoName, '--visibility', 'public', '--json',
  ]));
  const listedRepos = JSON.parse(accountCli(['repo', 'list', '--namespace', 'root', '--json'], reader));
  assert.ok(listedRepos.items.includes(repoName));
  assert.equal(listedRepos.has_more, false);
  assert.equal(createdJson.full_name, repoName);
  assert.equal(createdJson.visibility, 'public');
  assert.equal(createdJson.state, 'ready');
  assert.equal(createdJson.default_branch, 'main');
  assert.equal(createdJson.clone_url, 'ssh://git@127.0.0.2:2222/root/cli-created.git.git');
  assert.ok(fs.existsSync(path.join(temp, 'repos', repoName + '.git', 'HEAD')));
  assert.match(accountCli(['repo', 'view', repoName]), /^root\/cli-created\.git\tpublic\tready$/m);
  accountCli(['repo', 'edit', repoName, '--visibility', 'private'], write, 2);
  accountCli(['repo', 'edit', repoName, '--visibility', 'private', '--accept-visibility-change-consequences'], reader, 1);
  const editedPrivate = JSON.parse(accountCli([
    'repo', 'edit', repoName, '--visibility', 'private', '--accept-visibility-change-consequences', '--json',
  ]));
  assert.equal(editedPrivate.full_name, repoName);
  assert.equal(editedPrivate.visibility, 'private');
  assert.match(accountCli(['repo', 'view', repoName]), /^root\/cli-created\.git\tprivate\tready$/m);
  assert.match(
    accountCli(['repo', 'edit', repoName, '--visibility', 'public', '--accept-visibility-change-consequences']),
    /^Updated root\/cli-created\.git \(public\)\.$/m,
  );
  assert.match(accountCli(['repo', 'view', repoName]), /^root\/cli-created\.git\tpublic\tready$/m);
  accountCli(['repo', 'create', repoName], write, 1);

  // Route Git's SSH command to the local server entry point and production hooks.
  const transport = path.join(temp, 'ssh');
  const hooks = path.join(temp, 'hooks');
  fs.mkdirSync(hooks);
  for (const name of ['pre-receive', 'reference-transaction']) {
    const target = path.join(hooks, name);
    fs.copyFileSync(path.join(root, 'deploy/hooks', name), target);
    fs.chmodSync(target, 0o755);
  }
  fs.writeFileSync(transport,
    '#!/bin/sh\nfor arg do SSH_ORIGINAL_COMMAND=$arg; done\nexport SSH_ORIGINAL_COMMAND\nexec "$MOONHUB_BIN" ssh-serve "$MOONHUB_TEST_KEY_ID"\n',
    { mode: 0o700 });
  const repoCheckout = path.join(temp, 'source');
  fs.mkdirSync(repoCheckout);
  const pushEnv = {
    ...env,
    GIT_SSH: transport,
    GIT_SSH_VARIANT: 'ssh',
    GIT_CONFIG_GLOBAL: '/dev/null',
    GIT_CONFIG_NOSYSTEM: '1',
    MOONHUB_BIN: serverBinary,
    MOONHUB_HOOKS_PATH: hooks,
    MOONHUB_TEST_KEY_ID: added.id,
  };
  delete pushEnv.GIT_SSH_COMMAND;
  const gitInNewRepo = args => execFileSync('git', [
    '-c', 'user.name=CLI smoke', '-c', 'user.email=cli@example.invalid', ...args,
  ], { cwd: repoCheckout, env: pushEnv, stdio: 'pipe', timeout: 30000 });
  gitInNewRepo(['init', '-q', '-b', 'main']);
  gitInNewRepo(['remote', 'add', 'origin', createdJson.clone_url]);
  gitInNewRepo(['commit', '-qm', 'Base', '--allow-empty']);
  gitInNewRepo(['switch', '-qc', 'feature']);
  fs.writeFileSync(path.join(repoCheckout, 'README.md'), 'First feature\n');
  gitInNewRepo(['add', 'README.md']);
  gitInNewRepo(['commit', '-qm', 'Feature']);
  // Two received packs and plenty of loose refs would make receive-pack's
  // automatic GC run pack-refs under MoonHub's push hooks and write lock.
  const bareRepo = path.join(temp, 'repos', repoName + '.git');
  const serverGit = (args, input) => execFileSync('git', ['--git-dir=' + bareRepo, ...args], {
    env: pushEnv, input, encoding: 'utf8', timeout: 30000,
  }).trim();
  for (const [key, value] of [
    ['receive.unpackLimit', '1'], ['receive.autogc', 'true'],
    ['maintenance.auto', 'true'], ['maintenance.autoDetach', 'false'], ['maintenance.strategy', 'gc'],
    ['gc.auto', '6700'], ['gc.autoDetach', 'false'], ['gc.autoPackLimit', '1'], ['gc.packRefs', 'true'],
  ]) serverGit(['config', key, value]);
  gitInNewRepo(['push', '-q', 'origin', 'main']);
  const mainSha = serverGit(['rev-parse', 'refs/heads/main']);
  serverGit(['update-ref', '--stdin'], Array.from({ length: 20 }, (_, index) =>
    `create refs/tags/fixture-${index} ${mainSha}\n`).join(''));
  gitInNewRepo(['tag', '-am', 'Local tag', 'local-only']);
  gitInNewRepo(['config', 'push.followTags', 'true']);
  const featureSha = gitInNewRepo(['rev-parse', 'HEAD']).toString().trim();
  const gitOptions = { cwd: repoCheckout, extraEnv: pushEnv };
  const createdMr = JSON.parse(accountCli([
    'mr', 'create', '--repo', createdJson.full_name, '--title', 'First feature',
    '--body', 'CLI default branch and URL acceptance', '--push', '--json',
  ], write, 0, gitOptions));
  assert.equal(createdMr.number, '1');
  assert.equal(createdMr.base.ref, 'main');
  assert.equal(createdMr.head.ref, 'feature');
  assert.equal(fs.existsSync(path.join(bareRepo, 'packed-refs')), false,
    'receive-pack ran automatic ref packing under the push hooks');
  assert.match(serverGit(['count-objects', '-v']), /^packs: 2$/m);
  assert.match(createdMr.url, /\/root\/cli-created\.git\/merge-requests\/1$/);
  assert.equal(gitInNewRepo(['ls-remote', 'origin', 'refs/tags/local-only']).toString(), '');
  const checkout = [
    'mr', 'checkout', '1', '--repo', createdJson.full_name, '--branch', 'review-1', '--json',
  ];
  const localChange = path.join(repoCheckout, 'local-change.txt');
  fs.writeFileSync(localChange, 'Keep my work');
  accountCli(checkout, reader, 2, gitOptions);
  assert.equal(fs.readFileSync(localChange, 'utf8'), 'Keep my work');
  fs.unlinkSync(localChange);
  gitInNewRepo(['switch', '-q', 'main']);
  const readme = path.join(repoCheckout, 'README.md');
  fs.appendFileSync(path.join(repoCheckout, '.git/info/exclude'), '\nREADME.md\n');
  fs.writeFileSync(readme, 'Ignored local data');
  accountCli(checkout, reader, 2, gitOptions);
  assert.equal(fs.readFileSync(readme, 'utf8'), 'Ignored local data');
  fs.unlinkSync(readme);
  const checkedOut = JSON.parse(accountCli(checkout, reader, 0, gitOptions));
  assert.equal(checkedOut.branch, 'review-1');
  assert.equal(checkedOut.sha, featureSha);
  assert.equal(execFileSync('git', ['symbolic-ref', '--short', 'HEAD'], { cwd: repoCheckout, encoding: 'utf8' }).trim(), 'review-1');
  const releaseBody = path.join(temp, 'release.md');
  const releaseAsset = path.join(temp, 'release.tar.gz');
  fs.writeFileSync(releaseBody, 'CLI release notes\n');
  fs.writeFileSync(releaseAsset, Buffer.from('release payload'));
  const release = JSON.parse(accountCli([
    'release', 'create', 'v1.0.0', '--repo', createdJson.full_name,
    '--body-file', releaseBody, '--json',
  ]));
  assert.equal(release.tag, 'v1.0.0');
  assert.equal(release.draft, true);
  const uploaded = JSON.parse(accountCli([
    'release', 'upload', release.id, '--repo', createdJson.full_name,
    '--file', releaseAsset, '--json',
  ]));
  assert.equal(uploaded.name, 'release.tar.gz');
  assert.equal(uploaded.size, String(Buffer.byteLength('release payload')));
  const published = JSON.parse(accountCli([
    'release', 'publish', release.id, '--repo', createdJson.full_name, '--json',
  ]));
  assert.equal(published.draft, false);
  assert.equal(published.tag, 'v1.0.0');
  assert.equal(JSON.parse(accountCli(['ssh-key', 'delete', added.id, '--json'], sshToken)).revoked, true);
  const revokedKey = spawnSync('git', ['ls-remote', createdJson.clone_url],
    { cwd: repoCheckout, env: pushEnv, stdio: 'pipe', timeout: 30000 });
  assert.ifError(revokedKey.error);
  assert.notEqual(revokedKey.status, 0, 'a revoked key still authenticates');
  console.log('CLI repository, SSH key, MR checkout and release acceptance passed.');
}

main().catch(error => { console.error(error); process.exitCode = 1; }).finally(async () => {
  await browser?.close();
  if (server && server.exitCode === null) {
    const ended = once(server, 'exit'); const timer = setTimeout(() => server.kill('SIGKILL'), 5000);
    server.kill('SIGTERM'); try { await ended; } finally { clearTimeout(timer); }
  }
  fs.rmSync(temp, { recursive: true, force: true });
});
