// Exercise the standalone CLI entry point against an isolated API.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const http = require('node:http');
const os = require('node:os');
const path = require('node:path');
const { randomBytes } = require('node:crypto');
const { execFileSync, spawn } = require('node:child_process');

const root = path.resolve(__dirname, '..');
const moduleRoot = path.join(root, 'moonhub');
const version = fs.readFileSync(path.join(moduleRoot, 'moon.mod'), 'utf8').match(/^version\s*=\s*"([^"]+)"/m)[1];
const temp = fs.mkdtempSync(path.join(os.tmpdir(), 'moonhub-wasm-'));
const token = 'mh_' + randomBytes(32).toString('hex');
const windows = process.platform === 'win32';
const tokenFile = path.join(temp, '令牌 file');
fs.writeFileSync(tokenFile, '\uFEFF  ' + token + '\r\n', { mode: 0o600 });
const env = {
  ...process.env,
  HOME: windows ? undefined : temp,
  XDG_CONFIG_HOME: windows ? undefined : path.join(temp, 'config'),
  ...(windows && { LOCALAPPDATA: path.join(temp, '配置 folder'), USERPROFILE: temp, APPDATA: path.join(temp, 'roaming') }),
  MOONHUB_TOKEN: '',
  MOONHUB_SERVER: '',
};
delete env.MOONHUB_REPOSITORY;
const native = process.argv.includes('--native');
const published = native ? undefined : process.env.MOONHUB_CLI_PACKAGE;
const runtime = native ? 'Native' : 'Wasm';
const executable = published || path.join(root, native
  ? '_build/native/debug/build/hackwaly/moonhub/cmd/moonhub/moonhub.exe'
  : '_build/wasm/debug/build/hackwaly/moonhub/cmd/moonhub/moonhub.wasm');
const requests = [];
let repositoryReads = 0;
let revokedAt = null;
const publicKey = 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEB';
const author = { id: '1', display_name: 'Fixture' };
const issue = { number: '1', title: 'Wasm CLI', status: 'open', description: '', author, assignee: null, edit_version: '1', updated_at: '2026-11-27T00:00:00Z' };
const sshKey = { id: '12', title: 'Fixture', fingerprint: 'SHA256:fixture' };
const repository = (name, state) => ({
  owner: 'fixture',
  future_field: { preserved: true },
  name,
  full_name: 'fixture/' + name,
  visibility: 'private',
  state,
  default_branch: state === 'ready' ? 'main' : null,
  clone_url: 'ssh://git@[::1]:2222/fixture/' + name + '.git',
});
const checksReads = new Map();
const sha = 'a'.repeat(40);
const run = (number, status, conclusion = null) => ({
  number, run_id: '1', run_attempt: '1', workflow: 'ci.yml', name: 'demo', branch: 'main',
  commit_sha: sha, created_at: 'a', status, conclusion, context: null,
});
const runDetail = (number, conclusion = null, deployments = []) => ({
  run: run(number, conclusion ? 'completed' : 'running', conclusion), attempts: [], jobs: [], deployments,
});
const watchPayloads = new Map([
  ['/runs/1', [runDetail('1'), runDetail('1', 'success')]],
  ['/runs/2', [runDetail('2', 'failure')]],
  ['/runs/3', [runDetail('3', 'cancelled')]],
  ['/runs/4', [runDetail('4', null, [{
    job_id: '1', job_key: 'deploy', environment_id: '1', name: 'prod', url: '', policy_version: '1',
    state: 'pending', can_review: false, reviews: [],
  }])]],
  ['/mrs/1/checks', [
    { version: '1', checks: [], merge_readiness: { status: 'waiting', code: 'checks_pending', message: 'Checks pending' } },
    { version: '1', checks: [], merge_readiness: { status: 'ready' } },
  ]],
  ['/mrs/2/checks', [
    { version: '1', checks: [], merge_readiness: { status: 'waiting', code: 'checks_pending', message: 'Checks pending' } },
    { version: '2', checks: [], merge_readiness: { status: 'ready' } },
  ]],
  ['/mrs/3/checks', [{ version: '1', checks: [], merge_readiness: {
    status: 'blocked', code: 'review_required', message: 'Waiting for a review.',
  } }]],
  ['/mrs/4/checks', [{ version: '1', checks: [], merge_readiness: {
    status: 'waiting', code: 'checks_pending', message: 'Checks pending',
  } }]],
]);
const unapproved = 'sensitive-' + randomBytes(16).toString('hex');
const secretMetadata = { name: 'TOKEN', branch: 'main', workflow: 'ci.yml', version: '1', created_at: 'a', updated_at: 'b' };
const delegatedValue = 'mhr_' + randomBytes(32).toString('hex');
const repositoryPrefix = '/-/api/v1/repos/fixture/demo';
const mirror = {
  id: '6', version: '4', url: 'git@github.com:fixture/demo.git', branch: 'main',
  active: false, attempts: '0', host_check: null, last_success_at: null, next_attempt_at: '2026-12-08T00:00:00Z',
  public_key: publicKey, status: 'disabled', error: '', force_push: false, prune: false, fingerprints: [],
};
const mirrors = repositoryPrefix + '/mirrors';
const mirrorPath = mirrors + '/6';
let scannedKeys = ['SHA256:fixture'];
let nextResponse;
const server = http.createServer(async (request, response) => {
  const chunks = [];
  for await (const chunk of request) chunks.push(chunk);
  const bytes = Buffer.concat(chunks);
  requests.push({
    method: request.method,
    url: request.url,
    authorized: request.headers.authorization === 'Bearer ' + token,
    bytes, body: bytes.toString('utf8'),
  });
  response.setHeader('Content-Type', 'application/json');
  if (request.headers.authorization !== 'Bearer ' + token) {
    response.writeHead(401).end(JSON.stringify({ error: { message: 'unauthorized' } }));
  } else if (nextResponse !== undefined) {
    assert.ok(request.url.startsWith(repositoryPrefix) || request.url === '/-/api/v1/user');
    response.end(nextResponse);
    nextResponse = undefined;
  } else if (request.url === '/-/api/v1/fixture?value=a%20b&value=c%26d') {
    assert.equal(request.method, 'GET');
    assert.equal(request.headers.accept, 'application/json');
    response.end('{"id":9007199254740993}');
  } else if (request.url === '/-/api/v1/fixture/patch' && request.method === 'PATCH') {
    assert.equal(request.headers['content-type'], 'application/json');
    response.end(requests.at(-1).body);
  } else if (request.url === '/-/api/v1/fixture/delete' && request.method === 'DELETE') {
    response.writeHead(204).end();
  } else if (request.url === '/-/api/v1/fixture/redirect') {
    response.writeHead(307, { Location: '/-/api/v1/fixture/redirected' }).end();
  } else if (request.url === '/-/api/v1/fixture/denied') {
    response.writeHead(403).end(JSON.stringify({ error: { code: 'forbidden', message: 'denied' } }));
  } else if (request.url === '/-/api/v1/user') {
    response.end(JSON.stringify({ id: '1', username: 'fixture', display_name: 'Fixture' }));
  } else if (request.url === '/-/api/v1/inbox?filter=unread&page=1') {
    assert.equal(request.method, 'GET');
    response.end(JSON.stringify({ items: [], has_more: false, unread: '0' }));
  } else if (request.url === repositoryPrefix + '/mrs/12/discussions?filter=all&page=1') {
    assert.equal(request.method, 'GET');
    response.end(JSON.stringify({ items: [], has_more: false, unresolved_count: '0' }));
  } else if (request.url === repositoryPrefix + '/mrs/12/merge' && request.method === 'POST') {
    response.end(JSON.stringify({ number: '12', title: 'MR', description: '', author, status: 'open', draft: false, source: 'work', target: 'main', version: '1', edit_version: '1', linked_issue_number: null, closing_issue_numbers: [], merged_sha: null, merge_status: 'pending', merge_error: null }));
  } else if (request.url === '/-/api/v1/repos' && request.method === 'POST') {
    const { name } = JSON.parse(requests.at(-1).body);
    response.end(JSON.stringify(repository(name, 'pending')));
  } else if (request.url === '/-/api/v1/repos/fixture/incomplete') {
    const incomplete = repository('incomplete', 'ready');
    delete incomplete.default_branch;
    response.end(JSON.stringify(incomplete));
  } else if (request.url === '/-/api/v1/repos/fixture/demo') {
    response.end(JSON.stringify(repository('demo', repositoryReads++ === 0 ? 'running' : 'ready')));
  } else if (request.url === repositoryPrefix + '/branches?page=2') {
    response.end(JSON.stringify({ default_branch: null, items: [{ name: 'release/stable', sha: 'a'.repeat(40) }], has_more: false }));
  } else if (request.url === repositoryPrefix + '/tree?ref=release%2Fstable&page=1&path=src') {
    response.end(JSON.stringify({ sha: 'a'.repeat(40), path: 'src', items: [{ name: 'a & b.mbt', type: 'blob', sha: 'b'.repeat(40) }], has_more: false }));
  } else if (request.url === repositoryPrefix + '/file?ref=release%2Fstable&path=src%2Fa%20%26%20b.mbt') {
    response.end(JSON.stringify({ size: '8', sha: 'a'.repeat(40), path: 'src/a & b.mbt', content: 'fixture\n', encoding: 'utf-8' }));
  } else if (request.url === repositoryPrefix + '/commits?page=1') {
    response.end(JSON.stringify({ sha: 'a'.repeat(40), items: [{ sha: 'a'.repeat(40), author: 'Fixture', date: '2026-11-27T00:00:00Z', subject: 'Initial commit' }], has_more: false }));
  } else if (request.url === repositoryPrefix + '/hooks' && request.method === 'POST') {
    response.writeHead(400).end(JSON.stringify({ error: { code: 'invalid_request', message: unapproved } }));
  } else if (request.url === repositoryPrefix + '/secrets') {
    response.end(JSON.stringify({ items: [{ ...secretMetadata, value: unapproved }], extra: unapproved }));
  } else if (request.url === repositoryPrefix + '/secrets/TOKEN') {
    response.end(JSON.stringify({ ...secretMetadata, secret: unapproved }));
  } else if (request.url === repositoryPrefix + '/secrets/TOKEN/delete') {
    response.end(JSON.stringify({ ok: true, token: unapproved }));
  } else if (request.url === repositoryPrefix + '/variables') {
    response.end(JSON.stringify({ future: 42, items: [{ name: 'REGION', value: 'east', version: '1', created_at: 'a', updated_at: 'b', future: 43 }] }));
  } else if (request.url === repositoryPrefix + '/runs' && request.method === 'POST') {
    response.end(JSON.stringify(run('1', 'queued')));
  } else if (request.url === repositoryPrefix + '/access-tokens' && request.method === 'POST') {
    const { permission } = JSON.parse(requests.at(-1).body);
    response.end(JSON.stringify({ id: '9', repository: 'fixture/demo', permission, expires_at: '2026-12-08 05:00:00', token: delegatedValue, extra: unapproved }));
  } else if (request.url === mirrors) {
    response.end(JSON.stringify(request.method === 'GET' ? { items: [mirror], can_write: true } : mirror));
  } else if (request.url === mirrorPath || request.url === mirrorPath + '/sync') {
    response.end(JSON.stringify(mirror));
  } else if (request.url === mirrorPath + '/initialize-host') {
    assert.equal(request.method, 'POST');
    response.end(JSON.stringify({ ...mirror, host_check: { challenge: 'fixture', fingerprints: scannedKeys } }));
  } else if (request.url === mirrorPath + '/confirm-host') {
    assert.equal(request.method, 'POST');
    response.end(JSON.stringify({ ...mirror, version: '5', fingerprints: scannedKeys }));
  } else if (request.url === mirrorPath + '/history') {
    assert.equal(request.method, 'GET');
    response.end(JSON.stringify({ items: [{ status: 'failed', started_at: '2026-12-08T00:00:00Z', completed_at: null, error: 'failure' }] }));
  } else if (request.url === mirrorPath + '/delete') {
    assert.equal(request.method, 'POST');
    response.end(JSON.stringify({ ok: true }));
  } else if (request.url === repositoryPrefix + '/branch-protection') {
    assert.equal(request.method, 'GET');
    response.end(JSON.stringify({ items: [] }));
  } else if (request.url === repositoryPrefix + '/branch-protection?branch=release%2Fstable') {
    assert.ok(['POST', 'DELETE'].includes(request.method));
    response.end(JSON.stringify({ branch: 'release/stable', protected: request.method === 'POST' }));
  } else if (request.url === '/-/api/v1/repos/fixture/failed') {
    response.end(JSON.stringify(repository('failed', 'failed')));
  } else if (request.url.startsWith(repositoryPrefix + '/attachments?') ||
             request.url === '/-/api/v1/user/ssh-keys/13/revoke' ||
             (request.url === '/-/api/v1/user/ssh-keys' && request.method === 'POST' &&
              JSON.parse(requests.at(-1).body).title === 'Malformed')) {
    response.end(JSON.stringify({ id: '13', markdown: 'incomplete', revoked: false, extra: unapproved }));
  } else if (request.url === '/-/api/v1/user/ssh-keys' && request.method === 'POST') {
    response.end(JSON.stringify(sshKey));
  } else if (request.url === '/-/api/v1/user/ssh-keys') {
    response.end(JSON.stringify({ items: [{ ...sshKey, created_at: '2026-11-26T00:00:00Z', last_used_at: null, revoked_at: revokedAt }] }));
  } else if (request.url === '/-/api/v1/user/ssh-keys/12/revoke' && request.method === 'POST') {
    revokedAt = '2026-11-27 00:00:00';
    response.end(JSON.stringify({ id: '12', revoked: true }));
  } else if (request.method === 'POST' && [
    '/-/api/v1/repos/fixture/demo/issues',
    '/-/api/v1/repos/fixture/docs.git/issues',
  ].includes(request.url)) {
    response.end(JSON.stringify(issue));
  } else if (request.url.startsWith('/-/api/v1/repos/fixture/demo/issues?')) {
    response.end(JSON.stringify({ items: [issue], has_more: false }));
  } else if (request.url.startsWith(repositoryPrefix) &&
             watchPayloads.has(request.url.slice(repositoryPrefix.length))) {
    assert.equal(request.method, 'GET');
    const route = request.url.slice(repositoryPrefix.length);
    const payloads = watchPayloads.get(route);
    const count = checksReads.get(route) || 0;
    checksReads.set(route, count + 1);
    response.end(JSON.stringify(payloads[Math.min(count, payloads.length - 1)]));
  } else if (request.url === '/-/api/v1/repos/fixture/demo/issues/99?page=1') {
    response.writeHead(403).end(JSON.stringify({ error: { code: 'forbidden', message: 'denied\u001b[31m' } }));
  } else if (request.url === '/-/api/v1/repos/fixture/demo/issues/98?page=1') {
    response.end('invalid JSON');
  } else if (request.url === '/-/api/v1/repos/fixture/demo/issues/97?page=1') {
    response.writeHead(401).end(JSON.stringify({ error: { message: 'token expired' } }));
  } else if (request.url === '/-/api/v1/repos/fixture/demo/issues/96?page=1') {
    response.writeHead(409).end(JSON.stringify({ error: { message: 'stale version' } }));
  } else if (request.url === '/-/api/v1/repos/fixture/demo/issues/95?page=1') {
    response.writeHead(400).end(JSON.stringify({ error: { code: 'stale_version', message: 'reload' } }));
  } else if (request.url === '/-/api/v1/repos/fixture/demo/issues/94?page=1') {
    response.writeHead(502).end('<html>gateway error</html>');
  } else if (request.url === '/-/api/v1/repos/fixture/demo/issues/93?page=1') {
    // Exercise the real request deadline without sending response headers.
    return;
  } else if (request.url === '/-/api/v1/repos/fixture/demo/issues/91?page=1') {
    response.writeHead(502).end('x'.repeat(4 * 1024 * 1024 + 1));
  } else {
    response.writeHead(404).end(JSON.stringify({ error: { message: 'missing fixture' } }));
  }
});

function assertPermissions(file, mode) {
  if (!windows) {
    assert.equal(fs.statSync(file).mode & 0o777, mode);
    return;
  }
  // The runner's temp directory may grant access without marking entries (I).
  // Compare the entire DACL with a default sibling of the same kind.
  const reference = file + '.acl-reference';
  if (fs.statSync(file).isDirectory()) {
    fs.mkdirSync(reference);
  } else {
    fs.writeFileSync(reference, '', { flag: 'wx' });
  }
  try {
    const output = execFileSync('powershell.exe', ['-NoProfile', '-NonInteractive', '-Command', `
      $ErrorActionPreference = 'Stop'
      $access = [System.Security.AccessControl.AccessControlSections]::Access
      foreach ($item in $env:ACL_TARGET, $env:ACL_REFERENCE) {
        $acl = if ([System.IO.Directory]::Exists($item)) {
          [System.IO.Directory]::GetAccessControl($item, $access)
        } else {
          [System.IO.File]::GetAccessControl($item, $access)
        }
        $acl.GetSecurityDescriptorSddlForm($access)
      }
    `], { encoding: 'utf8', env: { ...process.env, ACL_TARGET: file, ACL_REFERENCE: reference } });
    const [actual, expected] = output.trim().split(/\r?\n/);
    assert.match(expected, /^D:/);
    assert.equal(actual, expected, 'expected default Windows permissions for ' + file);
  } finally {
    fs.rmSync(reference, { recursive: true });
  }
}

async function cli(args, expected = 0, extraEnv = {}, { gitBash, failWrites } = {}) {
  const command = native ? executable : published ? 'moonx' : 'moonrun';
  const argv = native ? [...args] : [executable, '--', ...args];
  let program = command;
  if (gitBash) {
    const git = execFileSync('where.exe', ['git.exe'], { encoding: 'utf8' }).split(/\r?\n/)[0];
    program = path.resolve(path.dirname(git), '..', 'bin', 'bash.exe');
    argv.unshift('--noprofile', '--norc', '-c', 'MSYS_NO_PATHCONV=1 "$@"', 'bash', command);
  } else if (failWrites) {
    // Let CreateNew succeed, but return EFBIG on the first regular file write.
    program = 'bash';
    argv.unshift('--noprofile', '--norc', '-c', 'trap "" XFSZ && ulimit -f 0 && exec "$@"', 'bash', command);
  }
  const child = spawn(program, argv, {
    cwd: temp, env: { ...env, ...extraEnv }, stdio: ['ignore', 'pipe', 'pipe'],
  });
  let stdout = '', stderr = '';
  child.stdout.setEncoding('utf8').on('data', data => { stdout += data; });
  child.stderr.setEncoding('utf8').on('data', data => { stderr += data; });
  const timeout = setTimeout(() => child.kill('SIGKILL'), 40000);
  let code;
  try {
    code = await new Promise((resolve, reject) => {
      child.once('error', reject);
      child.once('close', resolve);
    });
  } finally {
    clearTimeout(timeout);
  }
  assert.ok(!stdout.includes(token) && !stderr.includes(token), 'CLI exposed a token');
  for (const hidden of [unapproved, delegatedValue]) {
    assert.ok(!stdout.includes(hidden) && !stderr.includes(hidden), 'CLI exposed credential data');
  }
  assert.equal(code, expected, args.slice(0, 3).join(' ') + '\n' + stdout + stderr);
  return { stdout, stderr };
}

async function main() {
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  const base = 'http://127.0.0.1:' + server.address().port;
  const connection = ['--server', base, '--token-file', tokenFile, '--allow-http', '--json'];
  const help = await cli(['--help']);
  assert.ok(help.stdout.includes(`MoonHub CLI ${version}:`), help.stdout);
  assert.match(help.stdout, /Setup:/);
  assert.match(help.stdout, /auth login --server/);
  assert.match((await cli([])).stdout, /Setup:/);
  for (const args of [['--version'], ['-V'], ['--version', '3', 'mr', 'merge', '12', ...connection]]) {
    assert.equal((await cli(args)).stdout.trim(), 'moonhub ' + version);
  }
  for (const args of [
    ['--status', 'open', 'mr', 'list'], ['mr', '--title', 'Fix bug', 'create'],
    ['mr', 'list', '--draft'], ['auth', 'status', '--page', '2'],
    ['mr', 'checks', '12', '--timeout', '30'], ['issue', 'edit', '1', '--edit-version', '2'],
  ]) {
    const invalid = await cli([...args, '--token-file', 'missing.token', '--json'], 2);
    const { error } = JSON.parse(invalid.stderr);
    assert.equal(error.code, 'invalid_input');
    assert.match(error.message, /Usage: moonhub/);
    assert.doesNotMatch(error.message, /No MoonHub server|Cannot read --token-file/);
  }
  assert.match((await cli(['unknown', '--', '--json'], 2)).stderr, /^moonhub: /);
  assert.match((await cli(['unknown', '--json=value'], 2)).stderr, /^moonhub: /);
  assert.match((await cli(['repo', 'view', '--', '--json'], 2)).stderr, /^moonhub: /);
  for (const args of [
    ['mr', 'create', '--title=', '--push'], ['mr', 'edit', '12', '--title=', '--edit-version', '2'],
    ['issue', 'edit', '1', '--edit-version', '2', '--body-file='], ['issue', 'view', ''],
    ['repo', 'view', 'invalid'], ['mr', 'list', '--repo='],
  ]) {
    const invalid = await cli([...args, ...connection], 2);
    assert.equal(JSON.parse(invalid.stderr).error.code, 'invalid_input');
  }
  assert.equal(requests.length, 0);
  const setup = await cli(['auth', 'setup', '--server', 'https://moonhub.example']);
  assert.ok(setup.stdout.includes('https://moonhub.example/-/settings/tokens'));
  assert.match(setup.stdout, /read.*write.*execute.*merge/);
  assert.ok(!setup.stdout.includes('--allow-http'), 'HTTPS setup suggested weakening transport');
  const loginHelp = await cli(['auth', 'login', '--help']);
  assert.match(loginHelp.stdout, /Example: moonhub auth login/);
  assert.ok(!loginHelp.stdout.includes('--hunk-id'));
  const mergeHelp = await cli(['help', 'mr', 'merge']);
  assert.match(mergeHelp.stdout, /--version/);
  assert.match(mergeHelp.stdout, /closing_issue_numbers/);
  assert.match((await cli(['mr', 'merge', '1'], 2)).stderr, /--version/);
  await cli(['issue', 'view'], 2);
  assert.match((await cli(['issue', 'comment', '1'], 2)).stderr, /--body-file/);
  for (const command of ['auth', 'repo', 'ssh-key', 'mr', 'issue', 'ci', 'inbox', 'attachment', 'webhook', 'secret', 'variable']) {
    assert.ok(help.stdout.includes(command), command + ' missing from help');
  }
  assert.match((await cli(['unknown-command'], 2)).stderr, /unknown|unrecognized/i);
  const missing = await cli(['auth', 'status', '--json'], 2);
  assert.equal(missing.stdout, '');
  const { error: setupError } = JSON.parse(missing.stderr);
  assert.equal(setupError.code, 'invalid_input');
  assert.match(setupError.message, /No MoonHub server configured/);
  assert.match(missing.stderr, /\/-\/settings\/tokens/);
  assert.match(missing.stderr, /auth login --server/);
  const missingToken = await cli(['auth', 'status', '--server', 'https://moonhub.example'], 2);
  assert.match(missingToken.stderr, /No access token/);
  assert.ok(missingToken.stderr.includes('https://moonhub.example/-/settings/tokens'));
  await cli(['auth', 'status', '--server', base, '--token-file', tokenFile], 2);
  assert.equal(requests.length, 0, 'HTTP was contacted without --allow-http');
  const localSetup = await cli(['auth', 'setup', '--server', base, '--allow-http']);
  const setupCommands = localSetup.stdout.split('\n')
    .map(line => line.trim()).filter(line => line.startsWith('moonx '))
    .map(line => line.split(/\s+/).slice(2).map(value => ['/path/to/moonhub.token', '.\\moonhub.token'].includes(value) ? tokenFile : value));
  assert.equal(setupCommands.length, 2);
  assert.ok(setupCommands.every(args => args.includes('--allow-http')));
  assert.equal(JSON.parse((await cli([...setupCommands[0], '--json'])).stdout).username, 'fixture');
  assert.equal(JSON.parse((await cli(setupCommands[1])).stdout).username, 'fixture');
  const credentials = path.join(windows ? env.LOCALAPPDATA : env.XDG_CONFIG_HOME, 'moonhub/auth.json');
  const login = ['auth', 'login', ...connection];
  const status = ['auth', 'status', '--allow-http', '--json'];
  const checkLogin = async (file, overrides = {}) => {
    assert.equal(JSON.parse(fs.readFileSync(file, 'utf8')).server, base);
    assertPermissions(path.dirname(file), 0o700);
    assertPermissions(file, 0o600);
    assert.deepEqual(fs.readdirSync(path.dirname(file)), ['auth.json']);
    assert.equal(JSON.parse((await cli(status, 0, overrides)).stdout).username, 'fixture');
  };
  await checkLogin(credentials);
  const again = await cli(login.slice(0, -1));
  assert.match(again.stdout, windows ? /inherited Windows permissions/ : /private permissions/);
  fs.writeFileSync(credentials, '{broken');
  assert.match((await cli(status, 2)).stderr, /invalid credential file/);
  await cli(['api', 'GET', '/user', ...connection]);
  await cli(login);
  await checkLogin(credentials);

  const custom = path.join(temp, 'custom config');
  const home = path.join(temp, 'home');
  const noLocal = { LOCALAPPDATA: '' };
  // libuv restores the real USERPROFILE on Windows if it is omitted.
  const noProfile = { ...noLocal, USERPROFILE: '' };
  const fallback = { ...noProfile, APPDATA: '', HOME: home, XDG_CONFIG_HOME: '' };
  if (windows) {
    // Fail closed before testing a write with the profile fallback disabled.
    execFileSync(process.execPath, ['-e', 'if (process.env.USERPROFILE || process.env.LOCALAPPDATA) process.exit(1)'],
      { env: { ...env, ...noProfile } });
  }
  const locations = [
    [{ XDG_CONFIG_HOME: custom }, custom],
    [fallback, path.join(home, '.config')],
  ];
  if (windows) {
    locations.push([noLocal, path.join(temp, 'AppData/Local')], [noProfile, env.APPDATA]);
    await cli(['api', 'GET', '/user', '--allow-http', '--json'], 0, {}, { gitBash: true });
  }
  for (const [overrides, directory] of locations) {
    const file = path.join(directory, 'moonhub/auth.json');
    await cli(login, 0, overrides);
    await checkLogin(file, overrides);
    await cli(['auth', 'logout'], 0, overrides);
    assert.equal(fs.existsSync(file), false);
  }
  if (!windows) {
    // A regular file in the parent path produces ENOTDIR, not a missing login.
    const before = requests.length;
    for (const args of [login, status, ['auth', 'logout', '--json']]) {
      const result = await cli(args, 2, { XDG_CONFIG_HOME: tokenFile });
      assert.match(JSON.parse(result.stderr).error.message, /Cannot inspect the local credential directory/);
    }
    assert.equal(requests.length, before);
    for (const key of ['XDG_CONFIG_HOME', 'HOME']) {
      const root = path.join(temp, key);
      const actual = path.join(root, 'actual');
      fs.mkdirSync(path.join(actual, 'child'), { recursive: true });
      fs.symlinkSync(path.join(actual, 'child'), path.join(root, 'link'));
      // Keep /link/.. intact so the OS resolves the symlink before the parent.
      const overrides = { XDG_CONFIG_HOME: '', [key]: root + '/link/..' };
      const relative = key === 'HOME' ? '.config/moonhub' : 'moonhub';
      const file = path.join(actual, relative, 'auth.json');
      const otherDir = path.join(root, relative);
      const otherFile = path.join(otherDir, 'auth.json');
      const otherLogin = JSON.stringify({ server: base, token: 'other' });
      fs.mkdirSync(otherDir, { recursive: true });
      fs.writeFileSync(otherFile, otherLogin);
      fs.chmodSync(otherFile, 0o640);
      fs.chmodSync(otherDir, 0o750);
      // Even creating and moving a pending file here would change the mtime.
      fs.utimesSync(otherDir, 1, 1);

      await cli(login, 0, overrides);
      await checkLogin(file, overrides);
      const original = fs.statSync(file);
      await cli(login, 0, overrides);
      await checkLogin(file, overrides);
      assert.notEqual(fs.statSync(file).ino, original.ino);
      await cli(['auth', 'logout'], 0, overrides);
      assert.deepEqual(fs.readdirSync(path.dirname(file)), []);
      assert.equal(fs.readFileSync(otherFile, 'utf8'), otherLogin);
      assertPermissions(otherFile, 0o640);
      assertPermissions(otherDir, 0o750);
      assert.equal(fs.statSync(otherDir).mtimeMs, 1000);
    }
  }
  for (const invalid of windows ? ['relative', 'C:local', '\\local', '/local', '\\\\host'] : ['relative']) {
    const result = await cli(login, 2, { XDG_CONFIG_HOME: invalid });
    assert.match(JSON.parse(result.stderr).error.message, /absolute/);
  }
  const blocked = path.join(temp, 'blocked');
  fs.mkdirSync(path.join(blocked, 'moonhub/auth.json'), { recursive: true });
  const failedSave = await cli(login, 2, { XDG_CONFIG_HOME: blocked });
  assert.match(JSON.parse(failedSave.stderr).error.message, /save local credentials/);
  assert.deepEqual(fs.readdirSync(path.join(blocked, 'moonhub')), ['auth.json']);
  const missingConfig = { XDG_CONFIG_HOME: path.join(temp, 'missing') };
  assert.match((await cli(status, 2, missingConfig)).stderr, /No MoonHub server/);
  await cli(['auth', 'logout'], 0, missingConfig);
  nextResponse = '{}';
  assert.equal(JSON.parse((await cli(login, 1, missingConfig)).stderr).error.code, 'invalid_response');
  assert.equal(fs.existsSync(missingConfig.XDG_CONFIG_HOME), false);

  const linkType = windows ? 'junction' : 'dir';
  const originalLogin = fs.statSync(credentials);
  for (const kind of ['linked', 'dangling', 'file']) {
    const root = path.join(temp, kind);
    const directory = path.join(root, 'moonhub');
    const overrides = { XDG_CONFIG_HOME: root };
    fs.mkdirSync(root);
    if (kind === 'file') fs.writeFileSync(directory, 'keep');
    else fs.symlinkSync(kind === 'linked' ? path.dirname(credentials) : path.join(root, 'absent'), directory, linkType);
    const before = requests.length;
    for (const args of [login, status, ['auth', 'logout', '--json']]) {
      const { error } = JSON.parse((await cli(args, 2, overrides)).stderr);
      assert.equal(error.code, 'invalid_input');
      assert.match(error.message, /credential directory.*symlink/i);
    }
    assert.equal(requests.length, before);
    await cli(['auth', 'status', ...connection], 0, overrides);
    if (kind === 'file') assert.equal(fs.readFileSync(directory, 'utf8'), 'keep');
    else assert.ok(fs.lstatSync(directory).isSymbolicLink());
    assert.equal(fs.existsSync(path.join(root, 'absent')), false);
  }
  const swapped = path.join(temp, 'swapped');
  fs.mkdirSync(path.join(swapped, 'moonhub'), { recursive: true });
  server.once('request', () => {
    fs.rmdirSync(path.join(swapped, 'moonhub'));
    fs.symlinkSync(path.dirname(credentials), path.join(swapped, 'moonhub'), linkType);
  });
  assert.match((await cli(login, 2, { XDG_CONFIG_HOME: swapped })).stderr, /symlink/i);
  assert.equal(fs.statSync(credentials).ino, originalLogin.ino);
  await checkLogin(credentials);
  await cli(['--json', 'inbox', '--allow-http']);
  assert.equal(requests.at(-1).url, '/-/api/v1/inbox?filter=unread&page=1');
  await cli(['mr', '--json', 'discussions', '12', '-R', 'fixture/demo', '--allow-http']);
  assert.equal(requests.at(-1).url, repositoryPrefix + '/mrs/12/discussions?filter=all&page=1');
  await cli(['mr', 'merge', '12', '--version', '3', '--edit-version', '2', ...connection], 0,
    { MOONHUB_REPOSITORY: 'fixture/demo' });
  assert.equal(requests.at(-1).url, repositoryPrefix + '/mrs/12/merge');
  assert.deepEqual(JSON.parse(requests.at(-1).body), { version: '3', edit_version: '2' });
  const apiHelp = await cli(['api', '--help']);
  assert.match(apiHelp.stdout, /--input/);
  assert.match(apiHelp.stdout, /moonhub api GET \/user/);
  const api = ['api'];
  const savedLogin = ['--allow-http', '--json'];
  const queried = await cli([...api, 'get', '/fixture?value=a%20b&value=c%26d', '--allow-http']);
  assert.equal(queried.stdout.trim(), '{"id":9007199254740993}');
  const apiInput = path.join(temp, 'api-input.json');
  const rawJson = '  { "large": 9007199254740993, "active": true }\r\n';
  fs.writeFileSync(apiInput, '\uFEFF' + rawJson);
  const patched = await cli([...api, 'PATCH', '/fixture/patch', '--input', apiInput, ...savedLogin]);
  assert.match(patched.stdout, /9007199254740993/);
  assert.equal(requests.at(-1).body, rawJson);
  await cli([
    ...api, 'PATCH', '/fixture/patch', '--field', 'name=a=b', '--field', 'description=', ...savedLogin,
  ]);
  assert.deepEqual(JSON.parse(requests.at(-1).body), { name: 'a=b', description: '' });
  const deletedApi = await cli([...api, 'DELETE', '/fixture/delete', ...savedLogin]);
  assert.equal(deletedApi.stdout, '');
  assert.equal(deletedApi.stderr, '');
  const deniedApi = await cli([...api, 'GET', '/fixture/denied', ...savedLogin], 1);
  assert.deepEqual(JSON.parse(deniedApi.stderr), { error: { status: 403, code: 'forbidden', message: 'denied' } });
  const redirect = await cli([...api, 'GET', '/fixture/redirect', ...savedLogin], 1);
  assert.equal(JSON.parse(redirect.stderr).error.status, 307);
  assert.equal(requests.at(-1).url, '/-/api/v1/fixture/redirect');
  const beforeInvalidApi = requests.length;
  for (const [option, message] of [
    ['--input=', '--input must name a JSON file'],
    ['--server=', '--server must specify a value'],
    ['--token-file=', '--token-file must specify a value'],
  ]) {
    const emptyOption = await cli([...api, 'DELETE', '/fixture/delete', option, ...savedLogin], 2);
    const { error } = JSON.parse(emptyOption.stderr);
    assert.deepEqual(error, { code: 'invalid_input', message });
  }
  for (const target of [
    'https://example.invalid/user', '//example.invalid/user', '/fixture/../user',
    '/fixture/%2e%2e/user', '/fixture/%2e%2e%2Fuser', '/fixture/%252e%252e/user',
    '/fixture\\user', '/fixture/..;param/user', '/fixture#fragment',
    '/fixture?value=%ZZ', '/fixture?value=raw space',
  ]) {
    const badTarget = await cli([...api, 'GET', target, ...savedLogin], 2);
    assert.equal(JSON.parse(badTarget.stderr).error.code, 'invalid_input');
  }
  await cli([...api, 'TRACE', '/user', ...savedLogin], 2);
  await cli([...api, 'GET', '/user', '--input', apiInput, ...savedLogin], 2);
  await cli([...api, 'PATCH', '/fixture/patch', '--field', 'malformed', ...savedLogin], 2);
  await cli([...api, 'PATCH', '/fixture/patch', '--field', 'name=a', '--input', apiInput, ...savedLogin], 2);
  for (const bom of [[0xff, 0xfe], [0xfe, 0xff]]) {
    fs.writeFileSync(apiInput, Buffer.from([...bom, 0, 123]));
    const utf16 = await cli([...api, 'POST', '/fixture', '--input', apiInput, ...savedLogin], 2);
    assert.match(JSON.parse(utf16.stderr).error.message, /UTF-16.*UTF-8/);
  }
  fs.writeFileSync(apiInput, '{invalid');
  await cli([...api, 'POST', '/fixture', '--input', apiInput, ...savedLogin], 2);
  assert.equal(requests.length, beforeInvalidApi);
  const identity = await cli(['auth', 'status', '--allow-http']);
  assert.match(identity.stdout, /as fixture \(account ID 1\)/);
  assert.match((await cli(['issue', 'list', '--repo', 'invalid', ...connection], 2)).stderr, /--repo must be OWNER\/NAME/);
  const missingFile = await cli(['issue', 'create', '--repo', 'fixture/demo', '--title', 'A title', '--body-file', path.join(temp, 'missing.md'), ...connection], 2);
  assert.match(missingFile.stderr, /Cannot read --body-file/);
  const bodyFile = path.join(temp, 'body.md');
  fs.writeFileSync(bodyFile, '\uFEFFWasm reads UTF-8: 月亮\r\n');
  await cli(['issue', 'create', '--repo', 'fixture/demo', '--title', 'Wasm CLI', '--body-file', bodyFile, ...connection]);
  const created = requests.at(-1);
  assert.equal(created.method, 'POST');
  assert.equal(JSON.parse(created.body).description, fs.readFileSync(bodyFile, 'utf8'));
  await cli(['issue', 'create', '--repo', 'fixture/docs.git', '--title', 'Literal path', ...connection]);
  assert.equal(requests.at(-1).url, '/-/api/v1/repos/fixture/docs.git/issues');
  await cli(['issue', 'create', '--title', 'Literal environment path', ...connection], 0, { MOONHUB_REPOSITORY: 'fixture/docs.git' });
  assert.equal(requests.at(-1).url, '/-/api/v1/repos/fixture/docs.git/issues');
  execFileSync('git', ['init', '-q', temp]);
  execFileSync('git', ['-C', temp, 'remote', 'add', 'origin', base + '/fixture/demo.git']);
  const beforeCreate = requests.length;
  for (const args of [
    ['repo', 'view', ''], ['repo', 'create', ''], ['repo', 'view', '--repo', 'fixture/demo'],
    ['repo', 'branches', 'fixture/demo'], ['issue', 'list', '--repo='], ['issue', 'list', '-R', 'invalid'],
  ]) await cli([...args, ...connection], 2, { MOONHUB_REPOSITORY: 'fixture/demo' });
  await cli(['auth', 'token', 'create', '--name', 'review', '--permission', 'read', '--minutes', '60',
    '--output', path.join(temp, 'no-implicit.token'), ...connection], 2);
  const missingRepository = await cli(['repo', 'create', ...connection], 2);
  assert.match(missingRepository.stderr, /repository/);
  await cli(['repo', 'create', 'fixture/demo', '--repo', 'fixture/other', ...connection], 2);
  assert.equal(requests.length, beforeCreate);
  const createdRepo = await cli(['repo', 'create', 'fixture/demo', ...connection], 0, { MOONHUB_REPOSITORY: 'fixture/other' });
  assert.deepEqual(JSON.parse(createdRepo.stdout), repository('demo', 'ready'));
  assert.deepEqual(requests.slice(beforeCreate).map(request => [request.method, request.url]), [
    ['POST', '/-/api/v1/repos'],
    ['GET', '/-/api/v1/repos/fixture/demo'],
    ['GET', '/-/api/v1/repos/fixture/demo'],
  ]);
  assert.deepEqual(JSON.parse(requests[beforeCreate].body), { owner: 'fixture', name: 'demo', visibility: 'private' });
  const failedRepo = await cli(['repo', 'create', 'fixture/failed', ...connection], 1);
  assert.equal(JSON.parse(failedRepo.stdout).state, 'failed');
  const failedText = await cli(['repo', 'create', 'fixture/failed', ...connection.slice(0, -1)], 1);
  assert.match(failedText.stdout, /Creation failed/);
  assert.doesNotMatch(failedText.stdout, /Created|git push/);
  const viewed = await cli(['repo', 'view', ...connection]);
  assert.deepEqual(JSON.parse(viewed.stdout), repository('demo', 'ready'));
  const incomplete = await cli(['repo', 'view', 'fixture/incomplete', ...connection], 1);
  assert.equal(JSON.parse(incomplete.stderr).error.code, 'invalid_response');
  const branches = await cli(['repo', 'branches', '-R', 'fixture/demo', '--page', '2', ...connection], 0, { MOONHUB_REPOSITORY: 'fixture/other' });
  assert.equal(JSON.parse(branches.stdout).items[0].name, 'release/stable');
  const tree = await cli(['repo', 'tree', '--ref', 'release/stable', '--path', 'src', ...connection]);
  assert.equal(JSON.parse(tree.stdout).items[0].name, 'a & b.mbt');
  const fileArgs = ['repo', 'file', 'src/a & b.mbt', '--ref', 'release/stable'];
  assert.equal(JSON.parse((await cli([...fileArgs, ...connection])).stdout).content, 'fixture\n');
  assert.match((await cli([...fileArgs, ...connection.slice(0, -1)])).stdout, /^fixture\r?\n$/);
  const log = await cli(['repo', 'log', ...connection]);
  assert.equal(JSON.parse(log.stdout).items[0].subject, 'Initial commit');
  const pushMirror = (...args) => cli(['mirror', ...args, '--repo', 'fixture/demo', ...connection])
    .then(result => JSON.parse(result.stdout));
  assert.deepEqual(await pushMirror('list'), { items: [mirror], can_write: true });
  assert.deepEqual(await pushMirror('create', '--url', mirror.url, '--branch', 'main'), mirror);
  assert.deepEqual(JSON.parse(requests.at(-1).body), { url: mirror.url, branch: 'main' });
  assert.deepEqual(await pushMirror('view', '6'), mirror);
  assert.deepEqual(await pushMirror('status', '6'), mirror);
  assert.deepEqual(await pushMirror('public-key', '6'), { public_key: publicKey });
  assert.equal((await cli(['mirror', 'public-key', '6', '--allow-http'])).stdout.trim(), publicKey);
  assert.match((await cli(['mirror', 'list', '--allow-http'])).stdout, /branch main/);
  assert.match((await cli(['mirror', 'view', '6', '--allow-http'])).stdout, /Host unverified/);
  assert.equal((await pushMirror('history', '6')).items[0].status, 'failed');
  const beforeMirrorErrors = requests.length;
  for (const args of [
    ['create', '--url', mirror.url, '--branch='],
    ['edit', '6', '--branch', 'main', '--all-branches'],
    ['edit', '6'], ['enable', '6', '--version='], ['verify-host', '6'],
    ['sync', '6', '--branch', 'main'], ['create', '--url', mirror.url, '--version', '1'],
  ]) await cli(['mirror', ...args, ...connection], 2);
  assert.equal(requests.length, beforeMirrorErrors);
  await pushMirror('edit', '6', '--all-branches', '--force-push', 'false', '--version', '3');
  assert.deepEqual(JSON.parse(requests.at(-1).body), { branch: null, force_push: false, version: '3' });
  const verifyHost = ['verify-host', '6', '--fingerprint', 'SHA256:fixture', '--version', '4'];
  for (const fingerprints of [[], ['SHA256:other'], ['SHA256:fixture', 'SHA256:other']]) {
    scannedKeys = fingerprints;
    const before = requests.length;
    const mismatch = await cli(['mirror', ...verifyHost, ...connection], 2);
    assert.match(JSON.parse(mismatch.stderr).error.message, /fingerprint mismatch/);
    assert.deepEqual(requests.slice(before).map(r => r.url), [mirrorPath + '/initialize-host']);
  }
  scannedKeys = ['SHA256:fixture'];
  assert.deepEqual((await pushMirror(...verifyHost)).fingerprints, scannedKeys);
  assert.deepEqual(JSON.parse(requests.at(-2).body), { version: '4' });
  assert.deepEqual(JSON.parse(requests.at(-1).body), { version: '4', challenge: 'fixture' });
  for (const action of ['enable', 'disable', 'sync', 'delete']) {
    const before = requests.length;
    await pushMirror(action, '6');
    const toggle = action === 'enable' || action === 'disable';
    assert.deepEqual(requests.slice(before).map(r => [r.method, r.url]), [
      ['GET', mirrorPath], ['POST', toggle ? mirrorPath : mirrorPath + '/' + action],
    ]);
    assert.deepEqual(JSON.parse(requests.at(-1).body), toggle
      ? { version: '4', active: action === 'enable' } : { version: '4' });
  }
  const repoArgs = ['--repo', 'fixture/demo', ...connection];
  async function respond(args, payload, json = true, expected = 0) {
    nextResponse = typeof payload === 'string' ? payload : JSON.stringify(payload);
    const result = await cli([...args, ...(json ? repoArgs : repoArgs.slice(0, -1))], expected);
    assert.equal(nextResponse, undefined);
    return result;
  }
  async function rejectResponse(args, payload) {
    for (const json of [true, false]) {
      const result = await respond(args, payload, json, 1);
      assert.equal(result.stdout, '');
      if (json) assert.equal(JSON.parse(result.stderr).error.code, 'invalid_response');
    }
  }
  const mr = {
    number: '1', title: 'Review', description: '', author, source: 'topic', target: 'main',
    draft: false, status: 'open', version: '1', edit_version: '1', merged_sha: null,
    merge_status: null, merge_error: null, linked_issue_number: null, closing_issue_numbers: [],
  };
  for (const [changes, fields] of [
    [['--title', 'new'], { title: 'new' }],
    [['--assignee', '0'], { assignee: null }],
    [['--assignee', '42'], { assignee: '42' }],
  ]) {
    await respond(['issue', 'edit', '1', '--edit-version', '3', ...changes], issue);
    assert.deepEqual(JSON.parse(requests.at(-1).body), { edit_version: '3', ...fields });
  }
  await respond(['mr', 'comment', '1', '--version', '2', '--body-file', bodyFile], mr);
  assert.deepEqual(JSON.parse(requests.at(-1).body), { version: '2', body: fs.readFileSync(bodyFile, 'utf8') });
  await respond(['mr', 'review', '1', '--version', '2', '--decision', 'approved'], mr);
  assert.deepEqual(JSON.parse(requests.at(-1).body), { version: '2', body: '', decision: 'approved' });
  const detail = {
    mr, activity: [], checks: [], has_more: false, source_sha: sha, reviewers: [],
    review_candidates: [], unresolved_discussions: '0',
  };
  for (const [command, payload] of [['mr', detail], ['issue', { issue, activity: [], has_more: false }]]) {
    await respond([command, 'view', '1', '--page', '2'], payload);
    assert.equal(requests.at(-1).url, repositoryPrefix + '/' + command + 's/1?page=2');
  }
  const merged = { ...mr, status: 'merged', merged_sha: sha };
  const merger = { id: '2', display_name: 'Bob' };
  for (const fields of [{}, { merged_by: null }, { merged_by: merger }]) {
    const item = { ...merged, ...fields };
    const page = { items: [item], has_more: false };
    for (const [args, payload] of [
      [['mr', 'view', '1'], { ...detail, mr: item }],
      [['mr', 'list', '--status', 'merged'], page],
    ]) {
      assert.deepEqual(JSON.parse((await respond(args, payload)).stdout), payload);
      const text = (await respond(args, payload, false)).stdout;
      assert.equal(text.includes('Merged by Bob (ID 2)'), !!fields.merged_by);
    }
  }
  await rejectResponse(['mr', 'view', '1'], { ...detail, mr: { ...merged, merged_by: 'Bob' } });
  const compact = run('1', 'queued');
  delete compact.context;
  for (const json of [true, false]) {
    await respond(['ci', 'list'], { items: [compact], has_more: true }, json);
    assert.equal(requests.at(-1).url, repositoryPrefix + '/runs?view=compact&page=1');
  }
  for (const failed of [false, true]) {
    await respond(['ci', 'rerun', '1', ...(failed ? ['--failed'] : [])], run('2', 'queued'));
    assert.deepEqual(JSON.parse(requests.at(-1).body), { failed_only: failed });
  }
  await respond(['ci', 'list', '--page', '100000'], { items: [], has_more: false });
  assert.equal(requests.at(-1).url, repositoryPrefix + '/runs?view=compact&page=100000');
  const beforePage = requests.length;
  for (const page of ['01', '0', '100001', '9223372036854775808']) {
    await cli(['issue', 'view', '1', '--page', page, ...repoArgs], 2);
    await cli(['ci', 'list', '--page', page, ...repoArgs], 2);
  }
  const notes = path.join(temp, 'notes');
  const createRelease = ['release', 'create', 'v1', '--body-file', notes];
  for (const content of ['a'.repeat(65537), 'a\0b', Buffer.from([255])]) {
    fs.writeFileSync(notes, content);
    await cli([...createRelease, ...repoArgs], 2);
  }
  const hook = { url: 'https://example.com/hook', events: ['push'], active: false };
  const hookArgs = ['webhook', 'create', '--body-file', notes];
  for (const extra of [{ version: '1' }, { unknown: true }, { active: null }]) {
    fs.writeFileSync(notes, JSON.stringify({ ...hook, secret: unapproved, ...extra }));
    await cli([...hookArgs, ...repoArgs], 2);
  }
  assert.equal(requests.length, beforePage);
  fs.writeFileSync(notes, '\uFEFF' + JSON.stringify({ ...hook, secret: unapproved }));
  await cli([...hookArgs, ...repoArgs], 1);
  const createdHook = await respond(hookArgs, { ...hook, id: '1', version: '1', secret: unapproved, future: 1 });
  assert.equal(JSON.parse(createdHook.stdout).future, 1);
  assert.ok(JSON.parse(requests.at(-1).body).secret === unapproved);
  fs.writeFileSync(notes, 'é'.repeat(32768));
  const release = { id: '1', tag: 'v1', commit_sha: sha, title: 'v1', body: '', draft: true,
    prerelease: false, revision: '1', author: 'alice', created_at: 'a', published_at: null, web_url: '', assets: [] };
  await respond(createRelease, release);
  assert.deepEqual(JSON.parse(requests.at(-1).body), { tag: 'v1', title: 'v1', target: 'HEAD',
    body: fs.readFileSync(notes, 'utf8'), draft: true, prerelease: false });
  const exactText = '\uFEFF  月亮\r\n';
  fs.writeFileSync(notes, exactText);
  await respond(createRelease, release);
  assert.equal(JSON.parse(requests.at(-1).body).body, exactText);
  await respond(['variable', 'set', 'REGION', '--version', '0', '--body-file', notes],
    { name: 'REGION', value: exactText, version: '1', created_at: 'a', updated_at: 'b' });
  assert.equal(JSON.parse(requests.at(-1).body).value, exactText);
  await cli(['secret', 'set', 'TOKEN', '--branch', 'main', '--workflow', 'ci.yml', '--version', '1', '--body-file', notes, ...repoArgs]);
  assert.equal(JSON.parse(requests.at(-1).body).value, exactText);

  for (const upload of [['attachment', 'upload'], ['release', 'upload', '1']]) {
    const missing = await cli([...upload, '--file', path.join(temp, 'missing.bin'), ...repoArgs], 2);
    assert.match(JSON.parse(missing.stderr).error.message, /Cannot open --file/);
  }
  const folder = path.join(temp, '本地 目录');
  const name = '月亮 demo.bin';
  const filePath = path.join(folder, name);
  const data = Buffer.from([0xff, 0xfe, 0, 13, 10, 0x80]);
  fs.mkdirSync(folder);
  fs.writeFileSync(filePath, data);
  const media_type = 'application/octet-stream';
  for (const local of [filePath, ...(windows ? [folder + '/' + name] : [])]) {
    await respond(['attachment', 'upload', '--file', local],
      { id: '1', filename: name, byte_size: '6', media_type, markdown: 'link', url: '/file' });
    assert.equal(requests.at(-1).url, repositoryPrefix + '/attachments?filename=' + encodeURIComponent(name));
    assert.deepEqual(requests.at(-1).bytes, data);
    await respond(['release', 'upload', '1', '--file', local],
      { id: '2', release_id: '1', name, label: '', size: '6', media_type, digest: 'abc', created_at: 'a' });
    assert.equal(requests.at(-1).url, repositoryPrefix + '/releases/1/assets?name=' + encodeURIComponent(name) + '&label=');
    assert.deepEqual(requests.at(-1).bytes, data);
  }
  await respond(['release', 'publish', '1'], release);
  assert.deepEqual(JSON.parse(requests.at(-1).body), { latest: true });
  fs.writeFileSync(notes, '');
  await respond(['variable', 'set', 'REGION', '--version', '0', '--body-file', notes],
    { name: 'REGION', value: '', version: '1', created_at: 'a', updated_at: 'b' });
  assert.deepEqual(JSON.parse(requests.at(-1).body), { version: '0', value: '' });
  const view = ['mr', 'view', '1'];
  for (const actor_id of ['1', null, []]) {
    const comment = {
      id: '1', actor_id, actor: 'alice', kind: 'comment', body: 'ok', body_truncated: false,
      version: '1', created_at: 'a', discussion_id: null, extension: { value: 'large-number' },
    };
    const payload = { ...detail, activity: [comment] };
    if (Array.isArray(actor_id)) await rejectResponse(view, payload);
    else {
      const wire = JSON.stringify(payload).replace('"large-number"', '9007199254740993');
      const result = await respond(view, wire);
      assert.match(result.stdout, /"value":9007199254740993/);
      assert.equal(JSON.parse(result.stdout).activity[0].actor_id, actor_id);
    }
  }
  for (const key of ['activity', 'has_more']) {
    await rejectResponse(view, { ...detail, [key]: undefined });
    await rejectResponse(['issue', 'view', '1'], { issue, activity: [], has_more: false, [key]: undefined });
  }
  await rejectResponse(['issue', 'list'], { items: [issue, {}], has_more: false });
  const atLimit = JSON.stringify({ items: [issue], has_more: false }).padEnd(4 * 1024 * 1024);
  const accepted = await respond(['issue', 'list'], atLimit, false);
  assert.match(accepted.stdout, /Wasm CLI/);
  const message = 'API response exceeds the CLI limit of 4 MiB';
  for (const json of [true, false]) {
    const result = await respond(['issue', 'list'], atLimit + ' ', json, 1);
    assert.equal(result.stdout, '');
    if (json) {
      assert.deepEqual(JSON.parse(result.stderr).error, { status: 200, code: 'response_too_large', message });
    } else {
      assert.equal(result.stderr.trim(), 'moonhub: ' + message);
    }
  }
  await rejectResponse(['mr', 'discussions', '1'], { items: [], has_more: false });
  const branchArgs = ['repo', 'branches'];
  const page = { items: [], has_more: false };
  await respond(branchArgs, { ...page, default_branch: null });
  await rejectResponse(branchArgs, page);
  const job = {
    key: 'build', status: 'running', conclusion: null, actual_conclusion: null, attempt_id: null,
    reused_from: null, environment: null, scheduling_error: null,
  };
  const ci = { ...runDetail('5'), jobs: [job] };
  await respond(['ci', 'view', '5'], ci);
  for (const invalid of [
    { ...ci, deployments: undefined },
    { ...ci, run: { ...ci.run, context: undefined } },
    { ...ci, jobs: [{ ...job, scheduling_error: undefined }] },
  ]) {
    await rejectResponse(['ci', 'view', '5'], invalid);
    await rejectResponse(['ci', 'watch', '5'], invalid);
  }
  const diff = ['mr', 'diff', '1', '--version', '1'];
  const metadata = {
    version: '1', source_sha: sha, target_sha: sha, target: 'main', comparison: 'all',
    base_sha: sha, head_sha: sha, commit_sha: null, parent_count: 1,
  };
  await rejectResponse(diff, metadata);
  const structured = [...diff, '--format', 'structured'];
  const manifest = {
    ...metadata, protocol: 'moonhub-diff/1', engine: 'fixture', comparison_id: 'abc', page: 1,
    has_more: false, files: [],
  };
  await respond(structured, manifest);
  await rejectResponse(structured, { ...manifest, files: undefined });
  const file = {
    ...manifest, files: undefined, document_id: 'doc', document: null, error: 'unavailable',
    options: { mode: 'line', ignore_comments: false, ignore_tests: false },
    file: { id: 'f', status: 'M', old_path: 'a', new_path: 'a', old_mode: '1', new_mode: '1', old_blob: sha, new_blob: sha },
  };
  const diffFileArgs = [...structured, '--file-id', 'f'];
  assert.equal((await respond(diffFileArgs, file, false)).stdout.trim(), 'unavailable');
  await rejectResponse(diffFileArgs, { ...file, document_id: undefined });
  await rejectResponse(diffFileArgs, { ...file, document: {}, error: null });
  await respond(['mirror', 'view', '6'], { ...mirror, private_key: unapproved });
  const beforeScan = requests.length;
  await rejectResponse(['mirror', ...verifyHost], {
    version: '4', host_check: { challenge: 'fixture', fingerprints: scannedKeys },
  });
  assert.deepEqual(requests.slice(beforeScan).map(r => r.url), Array(2).fill(mirrorPath + '/initialize-host'));

  for (const [args, expected] of [
    [['list'], { items: [secretMetadata] }],
    [['set', 'TOKEN', '--branch', 'main', '--workflow', 'ci.yml', '--version', '1'], secretMetadata],
    [['delete', 'TOKEN', '--version', '1'], { ok: true }],
  ]) {
    const command = ['secret', ...args, ...repoArgs];
    assert.deepEqual(JSON.parse((await cli(command)).stdout), expected);
    await cli(command.slice(0, -1));
    if (args[0] === 'set') assert.deepEqual(JSON.parse(requests.at(-1).body),
      { version: '1', branch: 'main', workflow: 'ci.yml' });
  }
  const variables = JSON.parse((await cli(['variable', 'list', ...repoArgs])).stdout);
  assert.equal(variables.future, 42);
  assert.equal(variables.items[0].future, 43);
  const variableText = await cli(['variable', 'list', ...repoArgs.slice(0, -1)]);
  assert.deepEqual(JSON.parse(variableText.stdout), variables.items[0]);
  const inputPath = path.join(temp, 'inputs.json');
  const dispatch = ['ci', 'run', '--branch', 'main', '--workflow', 'ci.yml', '--inputs-file', inputPath, ...repoArgs];
  fs.writeFileSync(inputPath, '{"version":"1.2.3","release":true,"count":2.5}');
  await cli(dispatch);
  assert.deepEqual(JSON.parse(requests.at(-1).body), { branch: 'main', workflow: 'ci.yml', inputs: { version: '1.2.3', release: true, count: 2.5 } });
  fs.writeFileSync(inputPath, '\uFEFF{"count":0.1234567890123456789}\r\n');
  await cli(dispatch);
  assert.match(requests.at(-1).body, /"count":0\.1234567890123456789/);
  const beforeInvalid = requests.length;
  await cli([...dispatch, '--jobs', Array(17).fill('build').join(',')], 2);
  fs.writeFileSync(inputPath, '{"count":[]}');
  await cli(dispatch, 2);
  assert.equal(requests.length, beforeInvalid);
  const delegatedFile = path.join(temp, 'delegated.token');
  const issueToken = ['auth', 'token', 'create', '--repo', 'fixture/demo', '--name', 'review', '--permission', 'read', '--minutes', '60', '--output', delegatedFile, ...connection];
  // A personal access token must never be saved as a delegated credential.
  nextResponse = JSON.stringify({
    id: '9', repository: 'fixture/demo', permission: 'read', expires_at: '2026-12-08 05:00:00',
    token: 'mh_' + randomBytes(32).toString('hex'),
  });
  const wrongToken = await cli(issueToken, 1);
  assert.equal(wrongToken.stdout, '');
  assert.equal(JSON.parse(wrongToken.stderr).error.code, 'invalid_response');
  assert.equal(fs.existsSync(delegatedFile), false);
  if (process.platform === 'linux' && !published) {
    for (const json of [true, false]) {
      const before = requests.length;
      const { stdout, stderr } = await cli(json ? issueToken : issueToken.slice(0, -1), 1, {}, { failWrites: true });
      assert.equal(stdout, '');
      assert.equal(requests.length, before + 1);
      assert.equal(requests.at(-1).url, repositoryPrefix + '/access-tokens');
      assert.equal(fs.existsSync(delegatedFile), false);
      const message = json ? JSON.parse(stderr).error.message : stderr;
      if (json) assert.deepEqual(JSON.parse(stderr), { error: { code: 'token_write_failed', message } });
      assert.match(message, /token ID 9/i);
      assert.match(message, /revoke.*Account > Access tokens/i);
    }
  }
  const issued = await cli(issueToken);
  assert.ok(!issued.stdout.includes(delegatedValue));
  assert.ok(!issued.stderr.includes(delegatedValue));
  assert.deepEqual(JSON.parse(issued.stdout), { id: '9', repository: 'fixture/demo', permission: 'read', expires_at: '2026-12-08 05:00:00' });
  assert.deepEqual(JSON.parse(requests.at(-1).body), { name: 'review', permission: 'read', minutes: '60' });
  assert.equal(fs.readFileSync(delegatedFile, 'utf8'), delegatedValue + '\n');
  assertPermissions(delegatedFile, 0o600);
  await cli(issueToken.slice(0, -1).map(arg => arg === delegatedFile ? delegatedFile + '.text' : arg));
  const beforeDuplicateToken = requests.length;
  assert.equal(JSON.parse((await cli(issueToken, 2)).stderr).error.code, 'invalid_input');
  assert.equal(requests.length, beforeDuplicateToken);
  assert.equal(fs.readFileSync(delegatedFile, 'utf8'), delegatedValue + '\n');
  const ruleFile = path.join(temp, 'branch-policy.json');
  const rule = { required_approvals: '1', allow_self_approval: false, required_checks: [] };
  const setRule = ['branch-protection', 'set', 'release/stable', '--rules-file', ruleFile, ...connection];
  const beforeRule = requests.length;
  fs.writeFileSync(ruleFile, '[');
  assert.equal(JSON.parse((await cli(setRule, 2)).stderr).error.code, 'invalid_input');
  assert.equal(requests.length, beforeRule);
  for (const extra of [{ unknown: 1 }, { merge_queue: { unknown: 1 } },
    { required_checks: [{ kind: 'workflow', workflow: 'a', unknown: true }] }]) {
    fs.writeFileSync(ruleFile, JSON.stringify({ ...rule, ...extra }));
    await cli(setRule, 2);
    assert.equal(requests.length, beforeRule);
  }
  fs.writeFileSync(ruleFile, '\uFEFF' + JSON.stringify(rule));
  assert.deepEqual(JSON.parse((await cli(setRule)).stdout), { branch: 'release/stable', protected: true });
  assert.deepEqual(JSON.parse(requests.at(-1).body), rule);
  assert.equal(requests.at(-1).method, 'POST');
  const removedRule = await cli(['branch-protection', 'remove', 'release/stable', ...connection]);
  assert.deepEqual(JSON.parse(removedRule.stdout), { branch: 'release/stable', protected: false });
  assert.equal(requests.at(-1).method, 'DELETE');
  assert.equal(requests.at(-1).body, '');
  assert.deepEqual(JSON.parse((await cli(['branch-protection', 'list', ...connection])).stdout), { items: [] });
  const keyFile = path.join(temp, 'key.pub');
  fs.writeFileSync(keyFile, '-----BEGIN OPENSSH PRIVATE KEY-----\nfixture\n');
  const beforeKey = requests.length;
  const addKey = ['ssh-key', 'add', '--title', 'Fixture', '--key-file', keyFile, ...connection];
  assert.match((await cli(addKey, 2)).stderr, /Ed25519 public key/);
  assert.equal(requests.length, beforeKey);
  fs.writeFileSync(keyFile, '\uFEFF  ' + publicKey + ' local-comment\r\n');
  assert.deepEqual(JSON.parse((await cli(addKey)).stdout), sshKey);
  assert.deepEqual(JSON.parse(requests.at(-1).body), { title: 'Fixture', public_key: publicKey });
  for (const command of [
    addKey.map(arg => arg === 'Fixture' ? 'Malformed' : arg),
    ['ssh-key', 'delete', '13', ...connection],
    ['attachment', 'upload', '--file', keyFile, ...repoArgs],
  ]) {
    const invalid = await cli(command, 1);
    assert.equal(invalid.stdout, '');
    assert.equal(JSON.parse(invalid.stderr).error.code, 'invalid_response');
  }
  const listedKeys = await cli(['ssh-key', 'list', ...connection.slice(0, -1)]);
  assert.match(listedKeys.stdout, /^12\tFixture\tSHA256:fixture\tactive$/m);
  const deleted = await cli(['ssh-key', 'delete', '12', ...connection]);
  assert.deepEqual(JSON.parse(deleted.stdout), { id: '12', revoked: true });
  assert.equal(requests.at(-1).body, '{}');
  const list = JSON.parse((await cli(['issue', 'list', ...connection])).stdout);
  assert.equal(list.items[0].number, '1');
  const viewIssue = ['issue', 'view'];
  const repo = ['--repo', 'fixture/demo'];
  const textConnection = connection.slice(0, -1);
  const denied = await cli([...viewIssue, '99', ...repo, ...textConnection], 1);
  assert.match(denied.stderr, /HTTP 403: denied/);
  assert.ok(!denied.stderr.includes('\u001b'), 'untrusted terminal escape was printed');
  assert.match(denied.stderr, /repository role/);
  assert.match((await cli([...viewIssue, '97', ...repo, ...textConnection], 1)).stderr, /auth setup/);
  assert.match((await cli([...viewIssue, '96', ...repo, ...textConnection], 1)).stderr, /latest view\/list --json/);
  const cases = [
    ['99', { status: 403, code: 'forbidden', message: 'denied [31m' }],
    ['97', { status: 401, code: 'unauthorized', message: 'token expired' }],
    ['96', { status: 409, code: 'conflict', message: 'stale version' }],
    ['95', { status: 400, code: 'stale_version', message: 'reload' }],
    ['94', { status: 502, code: 'http_error', message: 'request rejected' }],
    ['91', { status: 502, code: 'http_error', message: 'request rejected' }],
    ['92', { status: 404, code: 'not_found', message: 'missing fixture' }],
    ['98', { status: 200, code: 'invalid_response', message: 'invalid API JSON response' }],
  ];
  await Promise.all([
    (async () => {
      const result = await cli(['ci', 'watch', '1', '--timeout', '10', ...repo, ...connection]);
      assert.equal(JSON.parse(result.stdout).run.conclusion, 'success');
      assert.equal(checksReads.get('/runs/1'), 2);
    })(),
    ...[['2', 'failure'], ['3', 'cancelled']].map(async ([number, conclusion]) => {
      const result = await cli(['ci', 'watch', number, ...repo, ...connection], 1);
      assert.equal(JSON.parse(result.stdout).run.conclusion, conclusion);
    }),
    (async () => {
      const result = await cli(['ci', 'watch', '4', '--timeout', '1', ...repo, ...connection], 1);
      const { deployments } = JSON.parse(result.stdout);
      assert.equal(deployments[0].state, 'pending');
      assert.equal(result.stderr, '');
      assert.equal(checksReads.get('/runs/4'), 1);
    })(),
    ...[
      ['1', '10', 0, 'ready'],
      ['2', '10', 1, 'stale_version'],
      ['3', '10', 1, 'review_required'],
      ['4', '1', 1, 'watch_timeout'],
    ].map(async ([number, timeout, exitCode, outcome]) => {
      const result = await cli(['mr', 'checks', number, '--wait', '--timeout', timeout, ...repo, ...connection], exitCode);
      if (result.stdout) {
        const readiness = JSON.parse(result.stdout).merge_readiness;
        assert.equal(readiness.code || readiness.status, outcome);
      } else {
        assert.equal(JSON.parse(result.stderr).error.code, outcome);
      }
      assert.equal(checksReads.get('/mrs/' + number + '/checks'), ['1', '2'].includes(number) ? 2 : 1);
    }),
    ...cases.map(async ([number, error]) => {
      const result = await cli([...viewIssue, number, ...repo, ...connection], 1);
      assert.equal(result.stdout, '');
      assert.deepEqual(JSON.parse(result.stderr), { error });
    }),
    (async () => {
      const result = await cli([...viewIssue, ...repo, ...connection], 2);
      assert.equal(result.stdout, '');
      assert.equal(JSON.parse(result.stderr).error.code, 'invalid_input');
    })(),
    (async () => {
      const result = await cli([...viewIssue, '93', ...repo, ...connection], 1);
      assert.equal(result.stdout, '');
      const { error } = JSON.parse(result.stderr);
      assert.equal(error.code, 'timeout');
      assert.ok(!Object.hasOwn(error, 'status'));
      assert.equal(requests.filter(item => item.url.endsWith('/issues/93?page=1')).length, 1);
    })(),
  ]);
  assert.ok(requests.every(request => request.authorized));
  await cli(['auth', 'logout']);
  assert.ok(!fs.existsSync(credentials));
  console.log(runtime + ' CLI smoke passed: auth, repository provisioning, push mirrors, account SSH keys, Git discovery and errors.');
}

main().catch(error => { console.error(error); process.exitCode = 1; }).finally(async () => {
  await new Promise(resolve => server.close(resolve));
  fs.rmSync(temp, { recursive: true, force: true });
});
