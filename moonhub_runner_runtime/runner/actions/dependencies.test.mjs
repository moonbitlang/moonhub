import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import { createHash } from 'node:crypto';
import { execFileSync } from 'node:child_process';
import { gzipSync } from 'node:zlib';
import { DependencyClient, sourceEnvironment } from './dependencies.mjs';
import { ActionRuntime } from './runtime.mjs';

async function fixture(t) {
  const root = await fs.realpath(await fs.mkdtemp(path.join(os.tmpdir(), 'moonhub-dependency-')));
  t.after(() => fs.rm(root, { recursive: true, force: true }));
  const config = { workspace: path.join(root, 'workspace'), temp: path.join(root, 'temp'), repository: 'alice/demo', server: 'https://moonhub.test', sha: 'a'.repeat(40), node20: process.execPath };
  await fs.mkdir(config.workspace); await fs.mkdir(config.temp);
  return { root, config };
}
function git(cwd, ...args) { return execFileSync('git', ['-c', 'user.name=Fixture', '-c', 'user.email=fixture@example.test', '-c', 'core.hooksPath=' + (process.platform === 'win32' ? 'NUL' : '/dev/null'), ...args], { cwd, encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] }).trim(); }

test('private action download credentials stay outside action processes and cached grants are rechecked', async t => {
  const { root, config } = await fixture(t);
  const source = path.join(root, 'action'); await fs.mkdir(source);
  await fs.writeFile(path.join(source, 'action.yml'), 'runs: {using: node24, main: main.cjs}\n');
  await fs.writeFile(path.join(source, 'main.cjs'), 'if (Object.keys(process.env).some(k=>k.startsWith("MOONHUB_ACTION_"))) throw Error("credential escaped");require("fs").appendFileSync(process.env.GITHUB_OUTPUT,"answer=42\\n");');
  git(source, 'init', '-q'); git(source, 'add', '.'); git(source, 'commit', '-qm', 'action');
  const sha = git(source, 'rev-parse', 'HEAD');
  const archive = gzipSync(execFileSync('git', ['archive', '--format=tar', '--prefix=action/', 'HEAD'], { cwd: source }));
  let allowed = true; const requests = [], token = 'b'.repeat(64);
  const dependencyFetch = async (url, options) => {
    assert.ok(url.startsWith('https://moonhub.test/-/runner-api/v1/dependencies/'));
    assert.equal(options.headers.Authorization, 'Bearer ' + token);
    assert.equal(options.redirect, 'error');
    const body = JSON.parse(options.body); assert.equal(body.repository, 'private/action'); assert.equal(body.ref, 'v1');
    requests.push(url.split('/').at(-1));
    if (!allowed) return new Response('{"private":false}');
    return new Response(url.endsWith('/resolve') ? JSON.stringify({ private: true, sha }) : archive);
  };
  const runtime = new ActionRuntime(config);
  runtime.dependency = new DependencyClient(config, token, config.server + '/-/runner-api/v1/dependencies', dependencyFetch);
  assert.equal((await runtime.action('private/action@v1')).outputs.answer, '42');
  assert.deepEqual(requests, ['resolve', 'archive']);
  allowed = false;
  await assert.rejects(runtime.action('private/action@v1'), /no longer current/);
  assert.deepEqual(requests, ['resolve', 'archive', 'resolve']);
});

test('full source bundles preserve ancestors and tags with exact URL rewrites', async t => {
  const { root, config } = await fixture(t);
  const source = path.join(root, 'source'); await fs.mkdir(source);
  git(source, 'init', '-q'); await fs.writeFile(path.join(source, 'file'), 'one'); git(source, 'add', '.'); git(source, 'commit', '-qm', 'one'); git(source, 'tag', 'v1.0.0');
  await fs.writeFile(path.join(source, 'file'), 'two'); git(source, 'commit', '-qam', 'two');
  const sha = git(source, 'rev-parse', 'HEAD'); git(source, 'update-ref', 'refs/heads/moonhub-source', sha);
  const file = path.join(root, 'source.bundle'); git(source, 'bundle', 'create', file, 'refs/heads/moonhub-source', '--tags');
  const bundle = await fs.readFile(file);
  const client = new DependencyClient(config, 'b'.repeat(64), config.server + '/-/runner-api/v1/dependencies', async (_, options) => {
    assert.deepEqual(JSON.parse(options.body), { repository: 'alice/demo', ref: sha, full_history: true });
    return new Response(bundle, { headers: { 'x-moonhub-commit': sha } });
  });
  const result = await client.source('alice/demo', sha, true, process.env);
  assert.equal(git(root, '--git-dir', result.git, 'rev-list', '--count', sha), '2');
  assert.match(git(root, '--git-dir', result.git, 'describe', '--tags', sha), /^v1.0.0-1-g/);
  await assert.rejects(fs.stat(path.join(result.git, 'shallow')), { code: 'ENOENT' });
  const env = {};
  sourceEnvironment(env, result, config);
  assert.match(env.GIT_CONFIG_KEY_0, /source\.git\.insteadOf$/);
  assert.equal(env.GIT_CONFIG_VALUE_0, config.server + '/alice/demo');
  assert.equal(env.GIT_CONFIG_KEY_1, 'protocol.file.allow');
  assert.equal(env.GIT_CONFIG_VALUE_1, 'always');
  assert.equal(env.GIT_CONFIG_COUNT, '2');
});

test('dependency access errors and foreign origins fail closed', async t => {
  const { config } = await fixture(t);
  assert.throws(() => new DependencyClient(config, 'a'.repeat(64), 'https://other.test/dependencies'), /credential/);
  const client = new DependencyClient(config, 'a'.repeat(64), config.server + '/-/runner-api/v1/dependencies', async () => new Response('', { status: 403 }));
  await assert.rejects(client.resolve('other/action', 'v1'), /Dependency access failed \(403\)/);
  await assert.rejects(client.source('other/action', 'refs/heads/main', false, process.env), /403/);
});

test('dependency access errors retain bounded coordinator diagnostics', async t => {
  const { config } = await fixture(t);
  const client = new DependencyClient(config, 'a'.repeat(64), config.server + '/-/runner-api/v1/dependencies', async () =>
    new Response(JSON.stringify({ error: { message: 'source bundle preparation failed during fetch pinned source' } }), { status: 500 }));
  await assert.rejects(
    client.resolve('alice/other', 'main'),
    /Dependency access failed \(500\): source bundle preparation failed during fetch pinned source/,
  );
});

test('LFS streams handle split manifest and object boundaries and reject corrupt objects', async t => {
  const { root, config } = await fixture(t);
  const original = Buffer.from([0, 255, 52, 10]);
  const oid = createHash('sha256').update(original).digest('hex');
  const manifest = Buffer.from(JSON.stringify([{ oid, size: original.length }]) + '\n');
  for (const corrupt of [false, true]) {
    const destination = path.join(root, String(corrupt));
    const body = corrupt ? Buffer.from([0, 255, 52, 11]) : original;
    const client = new DependencyClient(config, 'b'.repeat(64), config.server + '/-/runner-api/v1/dependencies',
      async (url, options) => {
        assert.ok(url.endsWith('/source-lfs'));
        assert.deepEqual(JSON.parse(options.body), { repository: config.repository, ref: config.sha });
        return new Response(new ReadableStream({
          start(controller) {
            controller.enqueue(manifest.subarray(0, 15));
            controller.enqueue(Buffer.concat([manifest.subarray(15), body.subarray(0, 2)]));
            controller.enqueue(body.subarray(2));
            controller.close();
          },
        }), { headers: { 'x-moonhub-commit': config.sha } });
      });
    const transfer = client.sourceLfs(config.repository, config.sha, config.sha, destination);
    if (corrupt) {
      await assert.rejects(transfer, /failed SHA-256 verification/);
    } else {
      await transfer;
      const installed = path.join(destination, 'lfs', 'objects', oid.slice(0, 2), oid.slice(2, 4), oid);
      assert.deepEqual(await fs.readFile(installed), original);
    }
  }
});

test('checkout validates primary identity and a separate secondary path before executing code', async t => {
  const { config } = await fixture(t), runtime = new ActionRuntime(config);
  runtime.dependency = {};
  const secondary = { repository: 'private/other', ref: 'refs/heads/main' };
  for (const inputs of [{ ref: 'moved' }, secondary, { ...secondary, path: '../escape' }, { ...secondary, path: './.' }, { ...secondary, path: ' ./.' }]) {
    await assert.rejects(runtime.javascript({ repository: 'actions/checkout' }, {}, inputs, {}, runtime.context(), {}, 'main'), /retain the run commit|separate path/);
  }
  for (const target of ['.git', 'vendor/.GIT/data']) {
    await assert.rejects(runtime.javascript({ repository: 'actions/checkout' }, {}, { ...secondary, path: target }, {}, runtime.context(), {}, 'main'), /outside Git metadata/);
  }
  await fs.symlink(config.workspace, path.join(config.workspace, 'alias'), process.platform === 'win32' ? 'junction' : 'dir');
  await assert.rejects(runtime.javascript({ repository: 'actions/checkout' }, {}, { ...secondary, path: 'alias/dependency' }, {}, runtime.context(), {}, 'main'), /without symbolic links/);
});

test('primary checkout retains captured branches and keeps non-branch events pinned', async t => {
  const { config } = await fixture(t);
  const action = { repository: 'actions/checkout', directory: config.temp };
  const metadata = { runs: { using: 'node24', main: 'checkout.cjs' } };
  await fs.writeFile(path.join(config.temp, 'checkout.cjs'), '');
  for (const [event, input, expectedRef, fetchDepth] of [
    ['refs/heads/main', '', '', '1'],
    ['refs/heads/main', 'main', '', '0'],
    ['refs/heads/main', config.sha, config.sha, '1'],
    ['refs/pull/42/merge', '', '', '0'],
    ['refs/pull/42/merge', '', '', '2'],
    ['refs/tags/v1.0.0', '', '', '1'],
    ['refs/tags/v1.0.0', '', config.sha, '2'],
    ['', '', config.sha, '1'],
  ]) {
    const runtime = new ActionRuntime({ ...config, attempt_id: '1', context: { ref: event } });
    runtime.sourceToken = 'c'.repeat(64);
    const requests = [];
    runtime.dependency = { source: async (...args) => {
      requests.push(args.slice(0, 3));
      return { repository: config.repository, sha: config.sha, git: path.join(config.temp, 'source.git') };
    } };
    runtime.process = async (_, __, env) => {
      assert.equal(env.INPUT_REF, expectedRef);
      assert.equal(env['INPUT_FETCH-DEPTH'], fetchDepth);
      assert.equal(env.GITHUB_REF, event || config.sha);
      assert.equal(env.GITHUB_SHA, config.sha);
      assert.equal(env.INPUT_TOKEN, 'moonhub-local-source');
      assert.equal(env['INPUT_GITHUB-SERVER-URL'], config.server);
      assert.equal(env['INPUT_PERSIST-CREDENTIALS'], 'false');
      if (fetchDepth === '1') {
        assert.equal(env.GIT_CONFIG_KEY_0, `url.${config.server}/-/ci-source/1/${config.repository}.git.insteadOf`);
        assert.equal(env.GIT_CONFIG_VALUE_0, `${config.server}/${config.repository}`);
      }
      return 0;
    };
    assert.equal((await runtime.javascript(action, metadata, { ref: input, 'fetch-depth': fetchDepth }, {}, runtime.context(), {}, 'main')).code, 0);
    assert.deepEqual(requests, fetchDepth === '1' ? [] : [[config.repository, config.sha, true]]);
  }
});

test('fetch-depth > 1 preserves parent commits for PR merge diff and secondary checkouts', async t => {
  const { root, config } = await fixture(t);
  const origin = path.join(root, 'origin'); await fs.mkdir(origin);
  git(origin, 'init', '-q', '-b', 'main');
  await fs.writeFile(path.join(origin, 'base.txt'), 'base\n');
  git(origin, 'add', '.'); git(origin, 'commit', '-qm', 'base');
  git(origin, 'checkout', '-qb', 'feature');
  await fs.writeFile(path.join(origin, 'changed.txt'), 'from pr\n');
  git(origin, 'add', '.'); git(origin, 'commit', '-qm', 'pr change');
  git(origin, 'checkout', '-q', 'main');
  git(origin, 'merge', '--no-ff', '-qm', 'merge pr', 'feature');
  const mergeSha = git(origin, 'rev-parse', 'HEAD');
  git(origin, 'update-ref', 'refs/heads/moonhub-source', mergeSha);
  const bundlePath = path.join(root, 'merge.bundle');
  git(origin, 'bundle', 'create', bundlePath, 'refs/heads/moonhub-source');
  const bundle = await fs.readFile(bundlePath);

  const client = new DependencyClient(config, 'd'.repeat(64), config.server + '/-/runner-api/v1/dependencies', async (_, options) => {
    assert.deepEqual(JSON.parse(options.body), { repository: config.repository, ref: mergeSha, full_history: true });
    return new Response(bundle, { headers: { 'x-moonhub-commit': mergeSha } });
  });
  const runtime = new ActionRuntime({ ...config, sha: mergeSha, attempt_id: '1', context: { event_name: 'pull_request', ref: 'refs/pull/1/merge' } });
  runtime.dependency = client;
  const action = { repository: 'actions/checkout', directory: config.temp };
  const metadata = { runs: { using: 'node24', main: 'checkout.cjs' } };
  await fs.writeFile(path.join(config.temp, 'checkout.cjs'), '');
  runtime.process = async (_, __, env) => {
    assert.equal(env['INPUT_FETCH-DEPTH'], '2');
    const checkoutDir = path.join(root, 'checkout'); await fs.mkdir(checkoutDir);
    git(checkoutDir, 'init', '-q');
    execFileSync('git', ['-C', checkoutDir, '-c', 'protocol.version=2', 'fetch', '--no-tags', '--prune', '--no-recurse-submodules', '--depth=2', `${config.server}/${config.repository}`, `+${mergeSha}:refs/remotes/pull/1/merge`], { env, encoding: 'utf8' });
    git(checkoutDir, 'checkout', '-q', '--detach', 'refs/remotes/pull/1/merge');
    const changed = git(checkoutDir, 'diff', '--no-renames', '--name-only', 'HEAD^1', 'HEAD');
    assert.equal(changed, 'changed.txt');
    return 0;
  };
  assert.equal((await runtime.javascript(action, metadata, { 'fetch-depth': '2' }, {}, runtime.context(), {}, 'main')).code, 0);

  // Secondary checkout with fetch-depth > 1 must also request full_history: true.
  const secondaryRequests = [];
  const secRuntime = new ActionRuntime({ ...config, attempt_id: '1' });
  secRuntime.dependency = { source: async (...args) => {
    secondaryRequests.push(args.slice(0, 3));
    return { repository: 'other/repo', sha: mergeSha, git: path.join(config.temp, 'sec.git') };
  } };
  secRuntime.process = async (_, __, env) => {
    assert.equal(env['INPUT_FETCH-DEPTH'], '3');
    return 0;
  };
  assert.equal((await secRuntime.javascript(action, metadata, { repository: 'other/repo', ref: 'refs/heads/main', path: 'vendor/other', 'fetch-depth': '3' }, {}, secRuntime.context(), {}, 'main')).code, 0);
  assert.deepEqual(secondaryRequests, [['other/repo', 'refs/heads/main', true]]);
});

test('shallow checkout reports the source grant error only when it needs the grant', async t => {
  const { config } = await fixture(t);
  const runtime = new ActionRuntime(config);
  runtime.sourceError = 'HTTP 403';
  const action = { repository: 'actions/checkout', directory: config.temp };
  const metadata = { runs: { using: 'node24', main: 'checkout.cjs' } };
  await fs.writeFile(path.join(config.temp, 'checkout.cjs'), '');
  runtime.process = async () => 0;
  const checkout = inputs => runtime.javascript(action, metadata, inputs, {}, runtime.context(), {}, 'main');
  await assert.rejects(checkout({}), /Git source grant failed \(HTTP 403\)/);
  runtime.dependency = { source: async () => ({ repository: config.repository, git: path.join(config.temp, 'source.git') }) };
  assert.equal((await checkout({ 'fetch-depth': '0' })).code, 0);
});

test('a pull request can explicitly check out its captured head SHA', async t => {
  const { config } = await fixture(t);
  const head = 'c'.repeat(40);
  const runtime = new ActionRuntime({ ...config, attempt_id: '1', dispatch_context: true,
    context: { event_name: 'pull_request', ref: 'refs/pull/42/merge' },
    event: { pull_request: { head: { sha: head, repo: { full_name: config.repository } } } } });
  runtime.sourceToken = 'e'.repeat(64);
  const action = { repository: 'actions/checkout', directory: config.temp };
  const metadata = { runs: { using: 'node24', main: 'checkout.cjs' } };
  await fs.writeFile(path.join(config.temp, 'checkout.cjs'), '');
  runtime.process = async (_, __, env) => {
    assert.equal(env.INPUT_REF, head);
    assert.equal(env.GITHUB_SHA, config.sha);
    assert.equal(env.GIT_CONFIG_VALUE_3, `X-MoonHub-Source-Commit: ${head}`);
    return 0;
  };
  assert.equal((await runtime.javascript(action, metadata, { ref: head }, {}, runtime.context(), {}, 'main')).code, 0);
});

test('Git push credentials are URL scoped and invocation files disappear after success and failure', async t => {
  const { config } = await fixture(t);
  const runtime = new ActionRuntime({ ...config, api_permissions: 3 });
  runtime.dependency = {}; runtime.apiToken = 'e'.repeat(64);
  for (const outcome of [0, 17, 'throw']) {
    let directory;
    runtime.process = async (_, args, env) => {
      directory = path.dirname(env.GH_CONFIG_DIR);
      assert.ok(!args.some(value => value.includes(runtime.apiToken)));
      assert.equal(env.GIT_CONFIG_KEY_0, `http.${config.server}/-/api/v1/repos/alice/demo/git/.extraheader`);
      assert.equal(env.GIT_CONFIG_VALUE_0, 'Authorization: Bearer ' + runtime.apiToken);
      assert.equal(env.GIT_CONFIG_KEY_1, 'http.followRedirects');
      assert.equal(env.GIT_CONFIG_VALUE_1, 'false');
      if (outcome === 'throw') throw new Error('injected command failure');
      return outcome;
    };
    if (outcome === 'throw') await assert.rejects(runtime.script('exit 1', 'bash', '.'), /injected command failure/);
    else assert.equal((await runtime.script('exit 0', 'bash', '.')).code, outcome);
    await assert.rejects(fs.stat(directory), { code: 'ENOENT' });
    assert.ok(!JSON.stringify(runtime.state).includes(runtime.apiToken));
  }
});
