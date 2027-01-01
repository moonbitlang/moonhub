// Isolated loopback mock API server for scripts/cli-wasm-smoke.cjs.
const assert = require('node:assert/strict');
const http = require('node:http');
const { randomBytes } = require('node:crypto');

function createCliWasmMockServer({ token }) {
  const requests = [];
  let repositoryReads = 0;
  let revokedAt = null;
  const publicKey = 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEB';
  const author = { id: '1', display_name: 'Fixture' };
  const issue = {
    number: '1', title: 'Wasm CLI', status: 'open', description: '', author,
    assignee: null, edit_version: '1', updated_at: '2026-11-27T00:00:00Z',
  };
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
  const baseSha = 'b'.repeat(40);
  const coordinates = { head: { ref: 'topic', sha }, base: { ref: 'main', sha: baseSha } };
  const checksAtHead = { ...coordinates, candidate_sha: null };
  const comparison = { ...coordinates, merge_base_sha: baseSha, comparison_state: 'ready', check_generation: '1' };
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
      { ...checksAtHead, checks: [], merge_readiness: { status: 'waiting', code: 'checks_pending', message: 'Checks pending' } },
      { ...checksAtHead, base: { ref: 'main', sha: 'e'.repeat(40) }, checks: [], merge_readiness: { status: 'ready' } },
    ]],
    ['/mrs/2/checks', [
      { ...checksAtHead, checks: [], merge_readiness: { status: 'waiting', code: 'checks_pending', message: 'Checks pending' } },
      { ...checksAtHead, head: { ref: 'topic', sha: 'c'.repeat(40) }, checks: [], merge_readiness: { status: 'ready' } },
    ]],
    ['/mrs/3/checks', [{ ...checksAtHead, checks: [], merge_readiness: {
      status: 'blocked', code: 'review_required', message: 'Waiting for a review.',
    } }]],
    ['/mrs/4/checks', [{ ...checksAtHead, checks: [], merge_readiness: {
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
  const deviceCode = 'dev-' + randomBytes(16).toString('hex');
  const deviceUserCode = 'ABCD-EFGH';
  let devicePolls = 0;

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
    if (request.url === '/-/oauth/device/code' && request.method === 'POST') {
      const payload = JSON.parse(requests.at(-1).body);
      assert.equal(payload.client_id, 'moonhub-cli');
      assert.equal(payload.scope, 'read write');
      assert.equal(payload.expires_days, 14);
      assert.equal(payload.device_name, 'smoke-box');
      devicePolls = 0;
      const origin = 'http://' + request.headers.host;
      response.setHeader('Cache-Control', 'no-store');
      response.end(JSON.stringify({
        device_code: deviceCode,
        user_code: deviceUserCode,
        verification_uri: origin + '/-/device',
        verification_uri_complete: origin + '/-/device?user_code=' + deviceUserCode,
        expires_in: 600,
        interval: 1,
      }));
      return;
    }
    if (request.url === '/-/oauth/token' && request.method === 'POST') {
      const payload = JSON.parse(requests.at(-1).body);
      assert.equal(payload.grant_type, 'urn:ietf:params:oauth:grant-type:device_code');
      assert.equal(payload.client_id, 'moonhub-cli');
      assert.equal(payload.device_code, deviceCode);
      devicePolls += 1;
      response.setHeader('Cache-Control', 'no-store');
      if (devicePolls === 1) {
        response.writeHead(400).end(JSON.stringify({
          error: 'authorization_pending',
          error_description: 'The authorization request is still pending.',
        }));
      } else {
        response.end(JSON.stringify({
          access_token: token,
          token_type: 'Bearer',
          expires_in: 1209600,
          scope: 'read write',
        }));
      }
      return;
    }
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
      response.end(JSON.stringify({
        id: '1',
        username: 'fixture',
        display_name: 'Fixture',
        token: {
          permissions: ['read', 'write'],
          expires_at: '2027-02-01T00:00:00Z',
          repository: null,
        },
      }));
    } else if (request.url === '/-/api/v1/inbox?filter=unread&page=1') {
      assert.equal(request.method, 'GET');
      response.end(JSON.stringify({ items: [], has_more: false, unread: '0' }));
    } else if (request.url === repositoryPrefix + '/mrs/12/discussions?filter=all&page=1') {
      assert.equal(request.method, 'GET');
      response.end(JSON.stringify({ items: [], has_more: false, unresolved_count: '0' }));
    } else if (request.url === '/-/api/v1/repos' && request.method === 'POST') {
      const { name } = JSON.parse(requests.at(-1).body);
      response.end(JSON.stringify(repository(name, 'pending')));
    } else if (request.url === '/-/api/v1/repos/fixture/incomplete') {
      const incomplete = repository('incomplete', 'ready');
      delete incomplete.default_branch;
      response.end(JSON.stringify(incomplete));
    } else if (request.url === '/-/api/v1/repos/fixture/demo') {
      response.end(JSON.stringify(repository('demo', repositoryReads++ === 0 ? 'running' : 'ready')));
    } else if (request.url === repositoryPrefix + '/visibility' && request.method === 'POST') {
      const { visibility } = JSON.parse(requests.at(-1).body);
      response.end(JSON.stringify({ ...repository('demo', 'ready'), visibility }));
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

  return {
    server,
    requests,
    checksReads,
    publicKey,
    author,
    issue,
    sshKey,
    repository,
    sha,
    baseSha,
    comparison,
    run,
    runDetail,
    unapproved,
    secretMetadata,
    delegatedValue,
    repositoryPrefix,
    mirror,
    mirrorPath,
    deviceCode,
    deviceUserCode,
    getNextResponse: () => nextResponse,
    setNextResponse: value => { nextResponse = value; },
    getScannedKeys: () => scannedKeys,
    setScannedKeys: value => { scannedKeys = value; },
  };
}

module.exports = { createCliWasmMockServer };
