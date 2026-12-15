const assert = require('node:assert/strict');
const { test } = require('node:test');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { spawnSync } = require('node:child_process');
const { deploy } = require('./github-deploy.cjs');

const revision = 'a'.repeat(40);
const env = { GITHUB_SHA: revision, MOONHUB_DEPLOY_INSTANCE_ID: 'i-1234567890abcdef0', MOONHUB_DEPLOY_DOCUMENT: 'MoonHub-Deploy' };
const success = { Status: 'Success', StandardOutputContent: `MOONHUB_DEPLOY_OK:${revision}` };

test('SSM waits through eventual consistency and pending builds, using the pinned document and SHA', async () => {
  const calls = [];
  const replies = [new Error('not visible'), { Status: 'Pending' }, { Status: 'InProgress' }, success];
  replies[0].stderr = 'InvocationDoesNotExist';
  const result = await deploy({ env, sleep: async () => {}, log: () => {}, aws: args => {
    calls.push(args);
    if (args[1] === 'send-command') return { Command: { CommandId: 'command-1' } };
    const reply = replies.shift();
    if (reply instanceof Error) throw reply;
    return reply;
  } });
  assert.equal(result, success);
  assert.equal(calls.length, 5);
  assert.equal(calls[0][calls[0].indexOf('--document-version') + 1], '1');
  assert.deepEqual(JSON.parse(calls[0][calls[0].indexOf('--parameters') + 1]), { Revision: [revision] });
});

test('SSM uses version 2 with the verified release image set', async () => {
  await deploy({ env: { ...env, PRODUCTION_IMAGE_SOURCE: 'ci', RELEASE_IMAGE_SET: '123-2' }, sleep: async () => {}, log: () => {}, aws: args => {
    if (args[1] !== 'send-command') return success;
    assert.equal(args[args.indexOf('--document-version') + 1], '2');
    assert.deepEqual(JSON.parse(args[args.indexOf('--parameters') + 1]), { Revision: [revision], ImageSet: ['123-2'] });
    return { Command: { CommandId: 'command-2' } };
  } });
});

test('approved releases use SSM version 3 in either image mode and reject skipped deployments', async () => {
  for (const imageSet of ['', '123-2']) {
    const releaseEnv = { ...env, MOONHUB_RELEASE: '1', RELEASE_IMAGE_SET: imageSet,
      PRODUCTION_IMAGE_SOURCE: imageSet ? 'ci' : 'ec2' };
    let reply = success;
    const deployRelease = () => deploy({ env: releaseEnv, sleep: async () => {}, log: () => {}, aws: args => {
      if (args[1] !== 'send-command') return reply;
      assert.equal(args[args.indexOf('--document-version') + 1], '3');
      assert.deepEqual(JSON.parse(args[args.indexOf('--parameters') + 1]), {
        Revision: [revision], ...(imageSet && { ImageSet: [imageSet] }),
      });
      return { Command: { CommandId: 'command-3' } };
    } });
    await deployRelease();
    reply = { Status: 'Success', StandardOutputContent: `MOONHUB_DEPLOY_SKIPPED:${revision}` };
    await assert.rejects(deployRelease(), /without a deployment verification marker/);
  }
});

test('runner releases require the exact manifest verification from SSM version 4', async () => {
  const manifest = '3'.repeat(64);
  const releaseEnv = { ...env, MOONHUB_RELEASE: '1', RUNNER_MANIFEST_SHA: manifest };
  let reply = success;
  const start = () => deploy({ env: releaseEnv, sleep: async () => {}, log: () => {}, aws: args => {
    if (args[1] !== 'send-command') return reply;
    assert.equal(args[args.indexOf('--document-version') + 1], '4');
    assert.deepEqual(JSON.parse(args[args.indexOf('--parameters') + 1]), {
      Revision: [revision], RunnerManifest: [manifest],
    });
    return { Command: { CommandId: 'command-4' } };
  } });
  await assert.rejects(start(), /without a runner release verification marker/);
  reply = { ...success, StandardOutputContent: `${success.StandardOutputContent}\nMOONHUB_RUNNERS_OK:${revision}:${manifest}` };
  assert.equal(await start(), reply);
});

test('only an SSM health verification marker enables downstream publication', async () => {
  const fixture = fs.mkdtempSync(path.join(os.tmpdir(), 'moonhub-deploy-output-'));
  const output = path.join(fixture, 'output');
  try {
    for (const [reply, deployed] of [
      [success, true],
      [{ Status: 'Success', StandardOutputContent: `MOONHUB_DEPLOY_SKIPPED:${revision}` }, false],
    ]) {
      fs.writeFileSync(output, '');
      await deploy({ env: { ...env, GITHUB_OUTPUT: output }, sleep: async () => {}, log: () => {}, aws: args =>
        args[1] === 'send-command' ? { Command: { CommandId: 'command-1' } } : reply });
      assert.equal(fs.readFileSync(output, 'utf8'), `deployed=${deployed}\n`);
    }
  } finally {
    fs.rmSync(fixture, { recursive: true, force: true });
  }
});

for (const reply of [{ Status: 'Failed', ResponseCode: 9 }, { Status: 'TimedOut' },
  { Status: 'Success', StandardOutputContent: 'build started' },
  { Status: 'Success', StandardOutputContent: `expected MOONHUB_DEPLOY_OK:${revision}` }]) {
  test(`SSM propagates failure or missing verification: ${JSON.stringify(reply)}`, async () => {
    await assert.rejects(deploy({ env, sleep: async () => {}, log: () => {}, aws: args =>
      args[1] === 'send-command' ? { Command: { CommandId: 'command-1' } } : reply }));
  });
}

test('invalid inputs never send a production command', async () => {
  for (const extra of [{ GITHUB_SHA: 'master; id' }, { MOONHUB_DEPLOY_INSTANCE_ID: '' }, { MOONHUB_DEPLOY_DOCUMENT: 'AWS-RunShellScript' },
    { PRODUCTION_IMAGE_SOURCE: 'ci' }, { PRODUCTION_IMAGE_SOURCE: 'ci', RELEASE_IMAGE_SET: '123; id' },
    { RELEASE_IMAGE_SET: '123-2' }, { PRODUCTION_IMAGE_SOURCE: 'wrong' },
    { MOONHUB_RELEASE: '1', RUNNER_MANIFEST_SHA: 'invalid' }, { RUNNER_MANIFEST_SHA: 'a'.repeat(64) }]) {
    await assert.rejects(deploy({ env: { ...env, ...extra }, aws: () => assert.fail('called AWS') }));
  }
});

test('production wrapper deploys only clean, current fast-forward commits and verifies health', () => {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'moonhub-github-deploy-'));
  try {
    const source = path.join(root, 'source');
    const remote = path.join(root, 'remote');
    const bin = path.join(root, 'bin');
    fs.mkdirSync(source); fs.mkdirSync(bin); fs.mkdirSync(path.join(source, 'deploy'));
    const run = (command, args, cwd = source) => {
      const result = spawnSync(command, args, { cwd, encoding: 'utf8' });
      assert.equal(result.status, 0, result.stderr); return result.stdout.trim();
    };
    const git = (...args) => run('git', args);
    git('init', '-q', '-b', 'master');
    git('config', 'user.name', 'Test'); git('config', 'user.email', 'test@example.invalid');
    git('config', 'core.hooksPath', '/dev/null');
    fs.writeFileSync(path.join(source, '.gitignore'), 'deploy/production.env\n');
    fs.writeFileSync(path.join(source, 'deploy/production.sh'), '#!/bin/sh\necho "$*" >> "$TEST_CALLS"\nexit "${TEST_UPGRADE_FAIL:-0}"\n', { mode: 0o755 });
    fs.writeFileSync(path.join(source, 'deploy/active-attempts.cjs'), '// fixture\n');
    fs.writeFileSync(path.join(source, 'deploy/production_runner_release.py'), `import os, sys
with open(os.environ['TEST_CALLS'], 'a') as calls:
    print(sys.argv[1], file=calls)
if sys.argv[1] == 'apply' and os.environ.get('TEST_CANARY_FAIL') == '1':
    sys.exit('checkout failed')
`);
    git('add', '.'); git('commit', '-qm', 'initial');
    run('git', ['clone', '-q', '--bare', source, remote]);
    git('remote', 'add', 'origin', 'git@github.com:moonbitlang/moonhub.git');
    git('config', `url.${remote}.insteadOf`, 'git@github.com:moonbitlang/moonhub.git');
    const first = git('rev-parse', 'HEAD');
    fs.writeFileSync(path.join(source, 'deploy/production.env'), 'MOONHUB_COMPOSE_PROJECT_NAME=fixture\nMOONHUB_SERVER=https://example.invalid\n');
    const wrapper = path.join(root, 'deploy.sh');
    fs.writeFileSync(wrapper, fs.readFileSync(path.join(__dirname, '../deploy/github-deploy.sh'), 'utf8')
      .replaceAll('/run/lock/moonhub-github-deploy.lock', path.join(root, 'lock'))
      .replaceAll('/var/log/moonhub', path.join(root, 'logs'))
      .replaceAll('git@github.com:moonbitlang/moonhub.git', remote)
      .replaceAll('/srv/moonhub/source', source));
    for (const name of ['flock', 'curl']) fs.writeFileSync(path.join(bin, name), '#!/bin/sh\nexit 0\n', { mode: 0o755 });
    fs.writeFileSync(path.join(bin, 'docker'), `#!/bin/sh
case "$*" in
  *node*) if [ "\${TEST_ACTIVE:-0}" = 1 ] && [ ! -f "$TEST_CALLS.busy" ]; then touch "$TEST_CALLS.busy"; echo 1; else echo 0; fi ;;
  *Health*) echo "\${TEST_HEALTH:-healthy}" ;;
  *'{{.Id}}'*) [ "$5" = "moonhub:$(printf '%.12s' "$TEST_REVISION")-ci-123-2" ] || exit 1; echo image-id ;;
  *'{{.Image}}'*) echo "\${TEST_IMAGE_ID:-image-id}" ;;
  *) echo "$TEST_REVISION" ;;
esac
`, { mode: 0o755 });
    fs.writeFileSync(path.join(bin, 'sleep'), '#!/bin/sh\necho wait >> "$TEST_CALLS"\n', { mode: 0o755 });
    fs.writeFileSync(path.join(bin, 'systemctl'), '#!/bin/sh\necho active\n', { mode: 0o755 });
    const calls = path.join(root, 'calls');
    const runnerState = path.join(root, 'runner-state');
    const check = (sha, extra = {}, args = [], release = false, manifest = '') => spawnSync('bash', [wrapper, ...(release ? ['--release'] : []),
      ...(manifest ? ['--runner-manifest', manifest] : []), sha, ...args], { encoding: 'utf8', env: {
      ...process.env, PATH: bin + ':' + process.env.PATH, TEST_CALLS: calls, TEST_REVISION: sha,
      MOONHUB_RUNNER_RELEASE_STATE: runnerState, ...extra,
    } });
    let result = check(first);
    assert.equal(result.status, 0, result.stdout + result.stderr);
    assert.match(result.stdout, /MOONHUB_DEPLOY_OK:/);
    assert.equal(fs.readFileSync(calls, 'utf8'), 'build\nupgrade\nstatus\n');
    fs.writeFileSync(calls, '');
    assert.equal(check(first, {}, ['invalid']).status, 2);
    result = check(first, { TEST_ACTIVE: '1' }, ['123-2']);
    assert.equal(result.status, 0, result.stdout + result.stderr);
    assert.equal(fs.readFileSync(calls, 'utf8'), 'pull-release 123-2\nwait\nupgrade 123-2\nstatus 123-2\n');
    fs.unlinkSync(calls + '.busy');
    result = check(first, { TEST_IMAGE_ID: 'unexpected-id' }, ['123-2']);
    assert.notEqual(result.status, 0); assert.doesNotMatch(result.stdout, /MOONHUB_DEPLOY_OK/);
    fs.writeFileSync(calls, '');
    result = check(first, { TEST_ACTIVE: '1' });
    assert.equal(result.status, 0, result.stdout + result.stderr);
    assert.equal(fs.readFileSync(calls, 'utf8'), 'build\nwait\nupgrade\nstatus\n');
    result = check(first, { TEST_HEALTH: 'unhealthy' });
    assert.notEqual(result.status, 0); assert.doesNotMatch(result.stdout, /MOONHUB_DEPLOY_OK:/);
    result = check(first, { TEST_UPGRADE_FAIL: '9' });
    assert.equal(result.status, 9); assert.doesNotMatch(result.stdout, /MOONHUB_DEPLOY_OK:/);
    fs.writeFileSync(calls, '');
    fs.writeFileSync(path.join(source, 'dirty'), 'dirty');
    assert.notEqual(check(first).status, 0);
    fs.unlinkSync(path.join(source, 'dirty'));
    assert.equal(check('invalid').status, 2);
    run('git', ['--git-dir', remote, 'branch', 'production', first]);
    fs.writeFileSync(path.join(source, 'next'), 'production change');
    git('add', '.'); git('commit', '-qm', 'production change');
    const next = git('rev-parse', 'HEAD');
    git('push', remote, 'HEAD:refs/heads/production');
    run('git', ['--git-dir', remote, 'symbolic-ref', 'HEAD', 'refs/heads/production']);
    run('git', ['--git-dir', remote, 'branch', '-D', 'master']);
    git('reset', '--hard', first);
    result = check(next);
    assert.equal(result.status, 0, result.stdout + result.stderr);
    assert.match(result.stdout, new RegExp(`MOONHUB_DEPLOY_OK:${next}`));
    assert.equal(git('branch', '--show-current'), 'production');
    assert.equal(git('rev-parse', 'HEAD'), next);
    fs.writeFileSync(calls, '');
    result = check('b'.repeat(40));
    assert.equal(result.status, 0); assert.match(result.stdout, /MOONHUB_DEPLOY_SKIPPED:/);
    fs.writeFileSync(path.join(source, 'ahead'), 'local commit');
    git('add', '.'); git('commit', '-qm', 'unpublished');
    result = check(next);
    assert.notEqual(result.status, 0); assert.match(result.stdout, /non-fast-forward/);
    assert.equal(fs.readFileSync(calls, 'utf8'), '');

    git('switch', '-c', 'development', next);
    fs.writeFileSync(path.join(source, 'candidate'), 'release candidate');
    git('add', '.'); git('commit', '-qm', 'release candidate');
    const candidate = git('rev-parse', 'HEAD');
    git('commit', '--allow-empty', '-qm', 'development advances');
    const advanced = git('rev-parse', 'HEAD');
    git('push', remote, 'HEAD:refs/heads/development');
    git('switch', '--detach', next);
    run('git', ['--git-dir', remote, 'symbolic-ref', 'HEAD', 'refs/heads/development']);
    run('git', ['--git-dir', remote, 'branch', '-D', 'production']);
    result = check(candidate, {}, ['123-2'], true);
    assert.equal(result.status, 0, result.stdout + result.stderr);
    assert.match(result.stdout, new RegExp(`MOONHUB_DEPLOY_OK:${candidate}`));
    assert.equal(git('branch', '--show-current'), '');
    assert.equal(git('rev-parse', 'HEAD'), candidate);
    assert.equal(fs.readFileSync(calls, 'utf8'), 'pull-release 123-2\nupgrade 123-2\nstatus 123-2\n');
    fs.writeFileSync(calls, '');
    result = check(candidate, {}, ['123-3'], true);
    assert.equal(result.status, 0, result.stdout + result.stderr);
    assert.equal(fs.readFileSync(calls, 'utf8'), 'status 123-2\n');
    fs.writeFileSync(calls, '');
    result = check(next, {}, [], true);
    assert.notEqual(result.status, 0); assert.match(result.stdout, /non-fast-forward release update/);
    assert.equal(fs.readFileSync(calls, 'utf8'), '');

    const digest = 'd'.repeat(64);
    const runnerEnv = { MOONHUB_AWS_REGION: 'us-west-2', MOONHUB_RUNNER_RELEASE_FILE: '/test/policy',
      MOONHUB_DIND_ENVIRONMENTS_FILE: path.join(root, 'dind-policy') };
    fs.writeFileSync(runnerEnv.MOONHUB_DIND_ENVIRONMENTS_FILE, '{}');
    fs.mkdirSync(runnerState);
    fs.writeFileSync(path.join(runnerState, 'pending.json'), JSON.stringify({ revision: candidate }));
    result = check(advanced, runnerEnv, ['123-3'], true, digest);
    assert.notEqual(result.status, 0);
    assert.match(result.stdout, /Resume the pending runner release/);
    assert.equal(git('rev-parse', 'HEAD'), candidate, 'changed checkout before recovering a pending rollout');
    result = check(candidate, { ...runnerEnv, TEST_CANARY_FAIL: '1' }, ['123-3'], true, digest);
    assert.notEqual(result.status, 0);
    assert.match(result.stdout, /checkout failed/);
    assert.doesNotMatch(result.stdout, /MOONHUB_(RUNNERS|DEPLOY)_OK/);
    assert.equal(fs.readFileSync(calls, 'utf8'), 'prepare\nstatus 123-2\napply\n');
    fs.writeFileSync(calls, '');
    result = check(candidate, runnerEnv, ['123-3'], true, digest);
    assert.equal(result.status, 0, result.stdout + result.stderr);
    assert.match(result.stdout, new RegExp(`MOONHUB_RUNNERS_OK:${candidate}:${digest}`));
    assert.match(result.stdout, new RegExp(`MOONHUB_DEPLOY_OK:${candidate}`));
    assert.equal(fs.readFileSync(calls, 'utf8'), 'prepare\nstatus 123-2\napply\nstatus 123-2\n');
    fs.unlinkSync(path.join(source, '.git', 'moonhub-verified-deployment'));
    fs.writeFileSync(calls, '');
    result = check(candidate, { ...runnerEnv, TEST_HEALTH: 'unhealthy' }, ['123-2'], true, digest);
    assert.notEqual(result.status, 0);
    assert.match(result.stdout, /Production health check failed/);
    assert.doesNotMatch(result.stdout, /MOONHUB_(RUNNERS|DEPLOY)_OK/);
    assert.equal(fs.readFileSync(calls, 'utf8'), 'prepare\npull-release 123-2\nupgrade 123-2\nstatus 123-2\nrecover\n');
  } finally { fs.rmSync(root, { recursive: true, force: true }); }
});
