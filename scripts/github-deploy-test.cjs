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

test('approved application releases use SSM version 6 in either image mode and reject skipped deployments', async () => {
  for (const imageSet of ['', '123-2']) {
    const releaseEnv = { ...env, MOONHUB_RELEASE: '1', RELEASE_IMAGE_SET: imageSet,
      PRODUCTION_IMAGE_SOURCE: imageSet ? 'ci' : 'ec2' };
    let reply = success;
    const deployRelease = () => deploy({ env: releaseEnv, sleep: async () => {}, log: () => {}, aws: args => {
      if (args[1] !== 'send-command') return reply;
      assert.equal(args[args.indexOf('--document-version') + 1], '6');
      assert.deepEqual(JSON.parse(args[args.indexOf('--parameters') + 1]), {
        Revision: [revision], DrainOnly: ['false'], ...(imageSet && { ImageSet: [imageSet] }),
      });
      return { Command: { CommandId: 'command-3' } };
    } });
    await deployRelease();
    reply = { Status: 'Success', StandardOutputContent: `MOONHUB_DEPLOY_SKIPPED:${revision}` };
    await assert.rejects(deployRelease(), /without a deployment verification marker/);
  }
});

test('runner releases require the exact manifest verification from SSM version 6', async () => {
  const manifest = '3'.repeat(64);
  const releaseEnv = { ...env, MOONHUB_RELEASE: '1', RUNNER_MANIFEST_SHA: manifest };
  let reply = success;
  const start = () => deploy({ env: releaseEnv, sleep: async () => {}, log: () => {}, aws: args => {
    if (args[1] !== 'send-command') return reply;
    assert.equal(args[args.indexOf('--document-version') + 1], '6');
    assert.deepEqual(JSON.parse(args[args.indexOf('--parameters') + 1]), {
      Revision: [revision], RunnerManifest: [manifest], RunnerOnly: ['false'], DrainOnly: ['false'],
    });
    return { Command: { CommandId: 'command-4' } };
  } });
  await assert.rejects(start(), /without a runner release verification marker/);
  reply = { ...success, StandardOutputContent: `${success.StandardOutputContent}\nMOONHUB_RUNNERS_OK:${revision}:${manifest}` };
  assert.equal(await start(), reply);
});

test('rolling runner refresh uses SSM version 6 without image-set deployment or draft reservation', async () => {
  const manifest = '4'.repeat(64);
  let reserved = false;
  const releaseEnv = { ...env, MOONHUB_RELEASE: '1', RUNNER_MANIFEST_SHA: manifest, PRODUCTION_IMAGE_SOURCE: 'ec2' };
  let reply = { Status: 'Success', StandardOutputContent:
    `MOONHUB_RUNNERS_OK:${revision}:${manifest}\nMOONHUB_RUNNER_REFRESH_OK:${revision}:${manifest}\nMOONHUB_DEPLOY_OK:${revision}` };
  await deploy({ mode: 'runners', env: releaseEnv, reserve: () => { reserved = true; }, sleep: async () => {}, log: () => {}, aws: args => {
    if (args[1] !== 'send-command') return reply;
    assert.equal(args[args.indexOf('--document-version') + 1], '6');
    assert.deepEqual(JSON.parse(args[args.indexOf('--parameters') + 1]), {
      Revision: [revision], RunnerManifest: [manifest], RunnerOnly: ['true'], DrainOnly: ['false'],
    });
    return { Command: { CommandId: 'command-runner-refresh' } };
  } });
  assert.equal(reserved, false);
  reply = { ...reply, StandardOutputContent: `MOONHUB_RUNNERS_OK:${revision}:${manifest}\nMOONHUB_DEPLOY_OK:${revision}` };
  await assert.rejects(deploy({ mode: 'runners', env: releaseEnv, sleep: async () => {}, log: () => {}, aws: args =>
    args[1] === 'send-command' ? { Command: { CommandId: 'command-runner-refresh' } } : reply }), /without a rolling runner refresh verification marker/);
  await assert.rejects(deploy({ mode: 'runners', env: { ...releaseEnv, RELEASE_IMAGE_SET: '123-2' }, aws: () => assert.fail('called AWS') }), /runner refresh requires/);
});

test('release drain runs as a separately verified SSM operation', async () => {
  let reply = { Status: 'Success', StandardOutputContent: `MOONHUB_DRAIN_OK:${revision}` };
  await deploy({ mode: 'drain', env: { ...env, PRODUCTION_IMAGE_SOURCE: 'ci', MOONHUB_RELEASE: '1' }, sleep: async () => {}, log: () => {}, aws: args => {
    if (args[1] !== 'send-command') return reply;
    assert.equal(args[args.indexOf('--document-version') + 1], '6');
    assert.deepEqual(JSON.parse(args[args.indexOf('--parameters') + 1]), {
      Revision: [revision], DrainOnly: ['true'],
    });
    return { Command: { CommandId: 'command-drain' } };
  } });
  reply = { Status: 'Success', StandardOutputContent: 'MOONHUB_DEPLOY_OK:' + revision };
  await assert.rejects(deploy({ mode: 'drain', env: { ...env, MOONHUB_RELEASE: '1' }, sleep: async () => {}, log: () => {}, aws: args =>
    args[1] === 'send-command' ? { Command: { CommandId: 'command-no-drain' } } : reply }), /without a pipeline drain verification marker/);
  await assert.rejects(deploy({ mode: 'drain', env: { ...env, MOONHUB_RELEASE: '1', RUNNER_MANIFEST_SHA: 'b'.repeat(64) }, aws: () => assert.fail('called AWS') }), /without a runner manifest/);
});

test('application releases use SSM version 6 and omit runner refresh parameters', async () => {
  await deploy({ env: { ...env, MOONHUB_RELEASE: '1' }, sleep: async () => {}, log: () => {}, aws: args => {
    if (args[1] !== 'send-command') return success;
    assert.equal(args[args.indexOf('--document-version') + 1], '6');
    assert.deepEqual(JSON.parse(args[args.indexOf('--parameters') + 1]), {
      Revision: [revision], DrainOnly: ['false'],
    });
    return { Command: { CommandId: 'command-app-release' } };
  } });
});

test('blue-green Web release uses SSM version 7 and requires Web route verification', async () => {
  const releaseEnv = { ...env, MOONHUB_RELEASE: '1', WEB_BLUE_GREEN: 'true' };
  let reply = success;
  const deployWeb = () => deploy({ env: releaseEnv, sleep: async () => {}, log: () => {}, aws: args => {
    if (args[1] !== 'send-command') return reply;
    assert.equal(args[args.indexOf('--document-version') + 1], '7');
    assert.deepEqual(JSON.parse(args[args.indexOf('--parameters') + 1]), {
      Revision: [revision], DrainOnly: ['false'], WebBlueGreen: ['true'],
    });
    return { Command: { CommandId: 'command-web-rollout' } };
  } });
  await assert.rejects(deployWeb(), /without a blue-green Web verification marker/);
  reply = { ...success, StandardOutputContent: success.StandardOutputContent + '\nMOONHUB_WEB_BLUE_GREEN_OK:' + revision };
  await deployWeb();
  await assert.rejects(deploy({ mode: 'drain', env: releaseEnv, aws: () => assert.fail('called AWS') }), /requires an application release/);
});

test('blue-green Web preflight requires the exact SHA and does not reserve or mark a deployment', async () => {
  const releaseEnv = { ...env, MOONHUB_RELEASE: '1', WEB_BLUE_GREEN: 'true' };
  let reply = success;
  const preflight = () => deploy({ mode: 'web-preflight', env: releaseEnv,
    reserve: () => assert.fail('reserved during preflight'), sleep: async () => {}, log: () => {}, aws: args => {
      if (args[1] !== 'send-command') return reply;
      assert.equal(args[args.indexOf('--document-version') + 1], '7');
      assert.deepEqual(JSON.parse(args[args.indexOf('--parameters') + 1]), {
        Revision: [revision], DrainOnly: ['false'], WebBlueGreen: ['true'], WebBlueGreenPreflight: ['true'],
      });
      return { Command: { CommandId: 'command-web-preflight' } };
    } });
  await assert.rejects(preflight(), /without a blue-green Web preflight verification marker/);
  reply = { Status: 'Success', StandardOutputContent: 'MOONHUB_WEB_BLUE_GREEN_PREFLIGHT_OK:' + revision };
  assert.equal(await preflight(), reply);
});

test('release SSM uses v6 for its separately verified drain operation', async () => {
  for (const [mode, expectedDrain] of [['drain', 'true'], ['deploy', 'false']]) {
    const expectedMarker = mode === 'drain' ? `MOONHUB_DRAIN_OK:${revision}` : `MOONHUB_DEPLOY_OK:${revision}`;
    let reserved = false;
    await deploy({ mode, env: { ...env, MOONHUB_RELEASE: '1' }, sleep: async () => {}, log: () => {}, aws: args => {
      if (args[1] !== 'send-command') return { Status: 'Success', StandardOutputContent: expectedMarker };
      assert.equal(reserved, mode === 'deploy');
      assert.equal(args[args.indexOf('--document-version') + 1], '6');
      assert.deepEqual(JSON.parse(args[args.indexOf('--parameters') + 1]), {
      Revision: [revision], DrainOnly: [expectedDrain],
      });
      return { Command: { CommandId: `command-${mode}` } };
    }, reserve: () => { reserved = true; } });
  }
});

test('a failed release reservation prevents SSM submission', async () => {
  await assert.rejects(deploy({ env: { ...env, MOONHUB_RELEASE: '1' },
    reserve: () => { throw new Error('Existing release is pending'); }, aws: () => assert.fail('called AWS') }),
  /Existing release is pending/);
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
    { RUNNER_MANIFEST_SHA: 'invalid' }, { MOONHUB_RELEASE: '0', RUNNER_MANIFEST_SHA: 'a'.repeat(64) }]) {
    await assert.rejects(deploy({ env: { ...env, MOONHUB_RELEASE: '1', ...extra },
      reserve: () => assert.fail('reserved an invalid release'), aws: () => assert.fail('called AWS') }),
    /GITHUB_SHA must|Missing\/invalid|Unexpected deployment|Invalid release|Invalid production image source/);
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
    fs.writeFileSync(path.join(source, 'deploy/production.sh'), `#!/bin/sh
echo "$*" >> "$TEST_CALLS"
case "$1" in
  prepare-release) if [ "\${TEST_PREPARE_FAIL:-0}" = 1 ]; then exit 7; fi ;;
  upgrade-web) if [ "\${TEST_WRITE_WEB_JOURNAL:-0}" = 1 ]; then touch .git/moonhub-web-rollout; fi ;;
  recover-web|finalize-web) rm -f .git/moonhub-web-rollout ;;
  check-web-route) [ "\${TEST_ROUTE_FAIL:-0}" = 0 ] || exit 8 ;;
esac
if [ "\${1:-}" = upgrade ]; then
  printf '%s %s\n' "\${MOONHUB_SKIP_DIND_UPDATE:-0}" "\${MOONHUB_RUNNER_RELEASE_PREPARED:-0}" >> "$TEST_RUNNER_FLAGS"
fi
exit "\${TEST_UPGRADE_FAIL:-0}"
`, { mode: 0o755 });
    fs.writeFileSync(path.join(source, 'deploy/active-attempts.cjs'), '// fixture\n');
    fs.copyFileSync(path.join(__dirname, '../deploy/production-image-release.py'), path.join(source, 'deploy/production-image-release.py'));
    fs.writeFileSync(path.join(source, 'deploy/production_runner_release.py'), `import os, sys
from pathlib import Path
with open(os.environ['TEST_CALLS'], 'a') as calls:
    print(sys.argv[1], file=calls)
pending = Path(os.environ['MOONHUB_RUNNER_RELEASE_STATE']) / 'pending.json'
if sys.argv[1] == 'prepare':
    pending.parent.mkdir(parents=True, exist_ok=True)
    pending.write_text('{"revision":"' + sys.argv[2] + '"}')
elif sys.argv[1] == 'recover':
    pending.unlink(missing_ok=True)
elif sys.argv[1] == 'apply':
    if os.environ.get('TEST_CANARY_FAIL') == '1':
        sys.exit('checkout failed')
    if os.environ.get('TEST_PENDING_AFTER_APPLY') != '1':
        pending.unlink(missing_ok=True)
elif sys.argv[1] == 'recover' and os.environ.get('TEST_RECOVER_FAIL') == '1':
    sys.exit('recovery failed')
`);
    git('add', '.'); git('commit', '-qm', 'initial');
    run('git', ['clone', '-q', '--bare', source, remote]);
    git('remote', 'add', 'origin', 'git@github.com:moonbitlang/moonhub.git');
    git('config', `url.${remote}.insteadOf`, 'git@github.com:moonbitlang/moonhub.git');
    const first = git('rev-parse', 'HEAD');
    const oldReceipt = path.join(source, '.git', 'moonhub-verified-deployment');
    fs.writeFileSync(oldReceipt, first + ' 123-2\n');
    fs.writeFileSync(path.join(source, 'deploy/production.env'), 'MOONHUB_COMPOSE_PROJECT_NAME=fixture\nMOONHUB_SERVER=https://example.invalid\n');
    const wrapper = path.join(root, 'deploy.sh');
    fs.writeFileSync(wrapper, fs.readFileSync(path.join(__dirname, '../deploy/github-deploy.sh'), 'utf8')
      .replaceAll('/run/lock/moonhub-github-deploy.lock', path.join(root, 'lock'))
      .replaceAll('/var/log/moonhub', path.join(root, 'logs'))
      .replaceAll('git@github.com:moonbitlang/moonhub.git', remote)
      .replaceAll('/srv/moonhub/source', source));
    fs.writeFileSync(path.join(bin, 'flock'), '#!/bin/sh\nwhile [ "$#" -gt 0 ]; do shift; done\nexit 0\n', { mode: 0o755 });
    fs.writeFileSync(path.join(bin, 'curl'), '#!/bin/sh\nexit 0\n', { mode: 0o755 });
    fs.writeFileSync(path.join(bin, 'docker'), `#!/bin/sh
case "$*" in
  *node*) if [ "\${TEST_ACTIVE:-0}" = 1 ] && [ ! -f "$TEST_CALLS.busy" ]; then touch "$TEST_CALLS.busy"; echo 1; else echo 0; fi ;;
  *'org.opencontainers.image.revision'*Health*) echo "\${TEST_WEB_REVISION:-$TEST_REVISION} \${TEST_HEALTH:-healthy}" ;;
  *Health*) echo "\${TEST_HEALTH:-healthy}" ;;
  *'{{.Id}}'*) [ "$5" = "moonhub:$(printf '%.12s' "$TEST_REVISION")-ci-123-2" ] || exit 1; echo image-id ;;
  *'{{.Image}}'*fixture-ssh-1) echo "\${TEST_SSH_IMAGE_ID:-\${TEST_IMAGE_ID:-image-id}}" ;;
  *'{{.Image}}'*) echo "\${TEST_IMAGE_ID:-image-id}" ;;
  *) echo "$TEST_REVISION" ;;
esac
`, { mode: 0o755 });
    fs.writeFileSync(path.join(bin, 'sleep'), '#!/bin/sh\necho wait >> "$TEST_CALLS"\n', { mode: 0o755 });
    fs.writeFileSync(path.join(bin, 'systemctl'), '#!/bin/sh\n[ "${TEST_CONTROLLER_DOWN:-0}" = 0 ] || exit 3\nprintf "active\\n"\n', { mode: 0o755 });
    const calls = path.join(root, 'calls');
    const output = path.join(root, 'output');
    fs.writeFileSync(output, '');
    const runnerState = path.join(root, 'runner-state');
    const check = (sha, extra = {}, args = [], release = false, manifest = '', drainOnly = false, runnerOnly = false, blueGreen = false) => spawnSync('bash', [wrapper, ...(release ? ['--release'] : []),
      ...(drainOnly ? ['--drain-only'] : []), ...(runnerOnly ? ['--runner-only'] : []), ...(blueGreen ? ['--web-blue-green'] : []), ...(blueGreen === 'preflight' ? ['--preflight'] : []), ...(manifest ? ['--runner-manifest', manifest] : []), sha, ...args], { encoding: 'utf8', env: {
      ...process.env, PATH: bin + ':' + process.env.PATH, TEST_CALLS: calls, TEST_REVISION: sha, GITHUB_OUTPUT: output,
      MOONHUB_PRODUCTION_LOCK_DIR: path.join(root, 'production-lock'),
      TEST_RUNNER_FLAGS: path.join(root, 'runner-flags'),
      MOONHUB_RUNNER_RELEASE_STATE: runnerState, ...extra,
    } });
    let result = check(first);
    assert.equal(result.status, 0, result.stdout + result.stderr);
    assert.match(result.stdout, /MOONHUB_DEPLOY_OK:/);
    assert.equal(fs.readFileSync(calls, 'utf8'), 'prepare-release\nupgrade\nstatus\n');
    fs.writeFileSync(calls, '');
    assert.equal(check(first, {}, ['invalid']).status, 2);
    result = check(first, { TEST_ACTIVE: '1' }, ['123-2']);
    assert.equal(result.status, 0, result.stdout + result.stderr);
    assert.equal(fs.readFileSync(calls, 'utf8'), 'prepare-release 123-2\nwait\nupgrade 123-2\nstatus 123-2\n');
    fs.unlinkSync(calls + '.busy');
    result = check(first, { TEST_IMAGE_ID: 'unexpected-id' }, ['123-2']);
    assert.notEqual(result.status, 0); assert.doesNotMatch(result.stdout, /MOONHUB_DEPLOY_OK/);
    fs.writeFileSync(calls, '');
    result = check(first, { TEST_ACTIVE: '1' });
    assert.equal(result.status, 0, result.stdout + result.stderr);
    assert.equal(fs.readFileSync(calls, 'utf8'), 'prepare-release\nwait\nupgrade\nstatus\n');
    fs.writeFileSync(calls, '');
    result = check(first, { TEST_ACTIVE: '1' }, [], true, '', true);
    assert.equal(result.status, 0, result.stdout + result.stderr);
    assert.match(result.stdout, new RegExp(`MOONHUB_DRAIN_OK:${first}`));
    assert.equal(fs.readFileSync(calls, 'utf8'), '');
    fs.unlinkSync(calls + '.busy');
    fs.writeFileSync(calls, '');
    result = check(first, { TEST_ACTIVE: '1' }, ['123-2'], true);
    assert.equal(result.status, 0, result.stdout + result.stderr);
    assert.equal(fs.readFileSync(calls, 'utf8'), 'status 123-2\n');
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
    fs.writeFileSync(oldReceipt, `${next} 123-2\n`);
    git('commit', '--allow-empty', '-qm', 'development advances');
    const advanced = git('rev-parse', 'HEAD');
    git('push', remote, 'HEAD:refs/heads/development');
    git('switch', '--detach', next);
    run('git', ['--git-dir', remote, 'symbolic-ref', 'HEAD', 'refs/heads/development']);
    run('git', ['--git-dir', remote, 'branch', '-D', 'production']);
    fs.writeFileSync(path.join(root, 'runner-flags'), '');
    result = check(candidate, {}, ['123-2'], true);
    assert.equal(result.status, 0, result.stdout + result.stderr);
    assert.match(result.stdout, new RegExp(`MOONHUB_DEPLOY_OK:${candidate}`));
    assert.equal(git('branch', '--show-current'), '');
    assert.equal(git('rev-parse', 'HEAD'), candidate);
    assert.equal(fs.readFileSync(calls, 'utf8'), 'prepare-release 123-2\nupgrade 123-2\nstatus 123-2\n');
    assert.equal(fs.readFileSync(path.join(root, 'runner-flags'), 'utf8'), '0 0\n');
    fs.writeFileSync(calls, '');
    fs.writeFileSync(path.join(root, 'runner-flags'), '');
    result = check(candidate, {}, ['123-3'], true);
    assert.equal(result.status, 0, result.stdout + result.stderr);
    assert.equal(fs.readFileSync(calls, 'utf8'), 'status 123-2\n');
    assert.equal(fs.readFileSync(path.join(root, 'runner-flags'), 'utf8'), '');
    const unhealthyController = check(candidate, { TEST_CONTROLLER_DOWN: '1' }, ['123-2'], true);
    assert.notEqual(unhealthyController.status, 0);
    assert.doesNotMatch(unhealthyController.stdout, /MOONHUB_DEPLOY_OK:/);
    fs.writeFileSync(calls, '');
    fs.writeFileSync(output, '');
    fs.writeFileSync(oldReceipt, `${candidate} 123-2\n`);
    result = check(candidate, { MOONHUB_AWS_REGION: 'us-west-2', MOONHUB_RUNNER_RELEASE_FILE: '/test/policy' }, [], true, 'd'.repeat(64), false, true);
    assert.equal(result.status, 0, result.stdout + result.stderr);
    assert.equal(git('rev-parse', 'HEAD'), candidate, 'runner-only refresh changed the deployed checkout');
    assert.match(result.stdout, /MOONHUB_RUNNER_REFRESH_OK:/);
    assert.equal(fs.readFileSync(calls, 'utf8'), 'status 123-2\nprepare\napply\n');
    fs.writeFileSync(calls, '');
    result = check(next, {}, [], true);
    assert.notEqual(result.status, 0); assert.match(result.stdout, /non-fast-forward release update/);
    assert.equal(fs.readFileSync(calls, 'utf8'), '');

    const digest = 'd'.repeat(64);
    const runnerEnv = { MOONHUB_AWS_REGION: 'us-west-2', MOONHUB_RUNNER_RELEASE_FILE: '/test/policy' };
    fs.writeFileSync(calls, '');
    result = check(candidate, runnerEnv, [], true, digest, false, true);
    assert.equal(result.status, 0, result.stdout + result.stderr);
    assert.match(result.stdout, new RegExp(`MOONHUB_RUNNER_REFRESH_OK:${candidate}:${digest}`));
    assert.match(result.stdout, new RegExp(`MOONHUB_RUNNERS_OK:${candidate}:${digest}`));
    assert.equal(fs.readFileSync(calls, 'utf8'), 'status 123-2\nprepare\napply\n');
    fs.writeFileSync(calls, '');
    result = check(candidate, { ...runnerEnv, TEST_CANARY_FAIL: '1' }, [], true, digest, false, true);
    assert.notEqual(result.status, 0);
    assert.match(result.stdout, /checkout failed/);
    assert.equal(fs.readFileSync(calls, 'utf8'), 'status 123-2\nprepare\napply\nrecover\n');
    fs.writeFileSync(path.join(runnerState, 'pending.json'), JSON.stringify({ revision: candidate }));
    result = check(advanced, runnerEnv, ['123-3'], true, digest);
    assert.notEqual(result.status, 0);
    assert.match(result.stdout, /Resume the pending runner release/);
    assert.equal(git('rev-parse', 'HEAD'), candidate, 'changed checkout before recovering a pending rollout');
    result = check(candidate, { ...runnerEnv, TEST_CANARY_FAIL: '1' }, ['123-3'], true, digest);
    assert.notEqual(result.status, 0);
    assert.match(result.stdout, /checkout failed/);
    assert.doesNotMatch(result.stdout, /MOONHUB_(RUNNERS|DEPLOY)_OK/);
    assert.equal(fs.readFileSync(calls, 'utf8'), 'status 123-2\nprepare\napply\nrecover\nstatus 123-2\nprepare\napply\n');
    fs.writeFileSync(path.join(root, 'runner-flags'), '');
    fs.writeFileSync(calls, '');
    result = check(candidate, runnerEnv, ['123-3'], true, digest);
    assert.equal(result.status, 0, result.stdout + result.stderr);
    assert.match(result.stdout, new RegExp(`MOONHUB_RUNNERS_OK:${candidate}:${digest}`));
    assert.match(result.stdout, new RegExp(`MOONHUB_DEPLOY_OK:${candidate}`));
    assert.equal(fs.readFileSync(calls, 'utf8'), 'status 123-2\nprepare\napply\nstatus 123-2\n');
    assert.equal(fs.readFileSync(path.join(root, 'runner-flags'), 'utf8'), '');
    fs.unlinkSync(path.join(source, '.git', 'moonhub-verified-deployment'));
    fs.writeFileSync(calls, '');
    result = check(candidate, { ...runnerEnv, TEST_HEALTH: 'unhealthy' }, ['123-2'], true, digest);
    assert.notEqual(result.status, 0);
    assert.match(result.stdout, /Production health check failed/);
    assert.doesNotMatch(result.stdout, /MOONHUB_(RUNNERS|DEPLOY)_OK/);
    assert.equal(fs.readFileSync(calls, 'utf8'), 'prepare-release 123-2\nprepare\nupgrade 123-2\nstatus 123-2\nrecover\n');
    fs.writeFileSync(calls, '');
    result = check(candidate, { ...runnerEnv, TEST_CANARY_FAIL: '1' }, [], true, digest);
    assert.notEqual(result.status, 0, result.stdout + result.stderr);
    assert.match(result.stdout, /checkout failed/);
    assert.doesNotMatch(result.stdout, /MOONHUB_(RUNNERS|DEPLOY)_OK/);
    assert.equal(fs.readFileSync(calls, 'utf8'), 'prepare-release\nprepare\nupgrade\nstatus\napply\n');
    const receipt = path.join(source, '.git', 'moonhub-verified-deployment');
    for (const reuseWeb of [true, false]) {
      if (!reuseWeb) fs.unlinkSync(receipt);
      result = check(candidate, { ...runnerEnv, TEST_PENDING_AFTER_APPLY: '1' }, [], true, digest);
      assert.notEqual(result.status, 0, result.stdout + result.stderr);
      assert.match(result.stdout, /Runner release remains pending/);
      assert.doesNotMatch(result.stdout, /MOONHUB_(RUNNERS|DEPLOY)_OK/);
    }
    fs.unlinkSync(path.join(runnerState, 'pending.json'));
    const sshImage = 'sha256:' + '9'.repeat(64);
    const webEnv = { ...runnerEnv, TEST_SSH_IMAGE_ID: sshImage, TEST_ACTIVE: '1' };
    fs.writeFileSync(calls, '');
    result = check(advanced, webEnv, ['123-2'], true, '', false, false, 'preflight');
    assert.equal(result.status, 0, result.stdout + result.stderr);
    assert.match(result.stdout, new RegExp('MOONHUB_WEB_BLUE_GREEN_PREFLIGHT_OK:' + advanced));
    assert.doesNotMatch(result.stdout, /MOONHUB_DEPLOY_OK:/);
    assert.equal(git('rev-parse', 'HEAD'), candidate);
    assert.equal(fs.readFileSync(receipt, 'utf8'), candidate + ' \n');
    assert.equal(fs.readFileSync(calls, 'utf8'), 'prepare-release 123-2\ncheck-upgrade-web 123-2\n');
    const preflightJournal = path.join(source, '.git', 'moonhub-web-preflight-checkout');
    fs.writeFileSync(preflightJournal, candidate + '\n');
    git('switch', '--detach', advanced);
    result = check(advanced, webEnv, ['123-2'], true, '', false, false, 'preflight');
    assert.equal(result.status, 0, result.stdout + result.stderr);
    assert.equal(git('rev-parse', 'HEAD'), candidate, 'retry stranded the interrupted preflight checkout');
    assert.ok(!fs.existsSync(preflightJournal));
    result = check(advanced, { ...webEnv, TEST_UPGRADE_FAIL: '9', TEST_WEB_REVISION: candidate }, ['123-2'], true, '', false, false, true);
    assert.equal(result.status, 9, result.stdout + result.stderr);
    assert.equal(git('rev-parse', 'HEAD'), candidate, 'failure left the candidate source checkout active');
    assert.equal(fs.readFileSync(receipt, 'utf8'), candidate + ' \n');
    const rolloutJournal = path.join(source, '.git', 'moonhub-web-rollout');
    const journalEnv = { ...webEnv, TEST_WRITE_WEB_JOURNAL: '1' };
    git('switch', '--detach', advanced);
    fs.writeFileSync(rolloutJournal, 'interrupted handoff\n');
    fs.writeFileSync(calls, '');
    result = check(advanced, { ...journalEnv, TEST_PREPARE_FAIL: '1', TEST_WEB_REVISION: candidate }, ['123-2'], true, '', false, false, true);
    assert.equal(result.status, 7, result.stdout + result.stderr);
    assert.equal(fs.readFileSync(calls, 'utf8'), 'recover-web\nprepare-release 123-2\n');
    assert.equal(git('rev-parse', 'HEAD'), candidate);
    fs.writeFileSync(calls, '');
    result = check(advanced, { ...journalEnv, TEST_ROUTE_FAIL: '1', TEST_WEB_REVISION: candidate }, ['123-2'], true, '', false, false, true);
    assert.notEqual(result.status, 0);
    assert.match(result.stdout, /Production health check failed/);
    assert.equal(git('rev-parse', 'HEAD'), candidate);
    assert.equal(fs.readFileSync(receipt, 'utf8'), candidate + ' \n');
    assert.equal(fs.readFileSync(calls, 'utf8'), 'prepare-release 123-2\nupgrade-web 123-2\nstatus 123-2\ncheck-web-route\nrecover-web\n');
    fs.writeFileSync(calls, '');
    result = check(advanced, journalEnv, ['123-2'], true, '', false, false, true);
    assert.equal(result.status, 0, result.stdout + result.stderr);
    assert.ok(result.stdout.includes('MOONHUB_WEB_BLUE_GREEN_OK:' + advanced));
    assert.equal(fs.readFileSync(calls, 'utf8'), 'prepare-release 123-2\nupgrade-web 123-2\nstatus 123-2\ncheck-web-route\nfinalize-web\n');
    assert.equal(fs.readFileSync(receipt, 'utf8'), advanced + ' 123-2 ' + sshImage + '\n');
    fs.writeFileSync(calls, '');
    result = check(advanced, webEnv, ['123-3'], true, '', false, false, true);
    assert.equal(result.status, 0, result.stdout + result.stderr);
    assert.equal(fs.readFileSync(calls, 'utf8'), 'status 123-2\ncheck-web-route\n');
    fs.writeFileSync(calls, '');
    result = check(advanced, webEnv, [], true, digest, false, true);
    assert.equal(result.status, 0, result.stdout + result.stderr);
    assert.equal(fs.readFileSync(calls, 'utf8'), 'status 123-2\ncheck-web-route\nprepare\napply\n');
    fs.writeFileSync(calls, '');
    fs.writeFileSync(rolloutJournal, 'incomplete handoff\n');
    result = check(advanced, webEnv, [], true);
    assert.notEqual(result.status, 0);
    assert.match(result.stdout, /Resume the interrupted blue-green Web deployment/);
    assert.equal(fs.readFileSync(calls, 'utf8'), '');
    fs.unlinkSync(rolloutJournal);
    result = check(advanced, {}, ['123-2'], true);
    assert.equal(result.status, 0, result.stdout + result.stderr);
    assert.equal(fs.readFileSync(calls, 'utf8'), 'prepare-release 123-2\nupgrade 123-2\nstatus 123-2\n');
    assert.equal(fs.readFileSync(receipt, 'utf8'), advanced + ' 123-2\n');
  } finally { fs.rmSync(root, { recursive: true, force: true }); }
});

test('production-image-release prune-images retains active, recent, and non-moonhub images', () => {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'moonhub-prune-images-'));
  try {
    const bin = path.join(root, 'bin');
    const calls = path.join(root, 'docker-calls');
    fs.mkdirSync(bin);
    fs.writeFileSync(calls, '');
    fs.writeFileSync(path.join(bin, 'docker'), `#!/bin/sh
printf '%s\\n' "$*" >> "$TEST_DOCKER_CALLS"
case "$1 $2" in
  "ps -aq")
    printf 'cid-active\\n'
    ;;
  "inspect --format")
    printf 'sha256:activeold\\n'
    ;;
  "images --no-trunc")
    printf 'moonhub\\tnew1\\tsha256:new1\\t2026-12-30 05:00:00 +0000 UTC\\n'
    printf 'moonhub\\tnew2\\tsha256:new2\\t2026-12-29 05:00:00 +0000 UTC\\n'
    printf 'moonhub\\tactiveold\\tsha256:activeold\\t2026-12-01 05:00:00 +0000 UTC\\n'
    printf 'moonhub\\tstale1\\tsha256:stale1\\t2026-12-10 05:00:00 +0000 UTC\\n'
    printf '123456789012.dkr.ecr.us-west-2.amazonaws.com/moonhub-release/web\\t<none>\\tsha256:ecrnew1\\t2026-12-30 04:00:00 +0000 UTC\\n'
    printf '123456789012.dkr.ecr.us-west-2.amazonaws.com/moonhub-release/web\\t<none>\\tsha256:ecrnew2\\t2026-12-29 04:00:00 +0000 UTC\\n'
    printf '123456789012.dkr.ecr.us-west-2.amazonaws.com/moonhub-release/web\\t<none>\\tsha256:ecrstale\\t2026-12-05 04:00:00 +0000 UTC\\n'
    printf 'moby/buildkit\\tbuildx-stable-1\\tsha256:other\\t2025-01-01 00:00:00 +0000 UTC\\n'
    ;;
  "rmi "*)
    exit 0
    ;;
  *)
    exit 0
    ;;
esac
`, { mode: 0o755 });
    const script = path.join(__dirname, '../deploy/production-image-release.py');
    const result = spawnSync('python3', [script, 'prune-images', '--keep', '2'], {
      encoding: 'utf8',
      env: { ...process.env, PATH: bin + ':' + process.env.PATH, TEST_DOCKER_CALLS: calls },
    });
    assert.equal(result.status, 0, result.stderr);
    const report = JSON.parse(result.stdout);
    assert.deepEqual(report.removed, ['moonhub:stale1', 'sha256:ecrstale']);
    assert.deepEqual(report.skipped, []);
    const log = fs.readFileSync(calls, 'utf8');
    assert.match(log, /rmi moonhub:stale1/);
    assert.match(log, /rmi sha256:ecrstale/);
    assert.doesNotMatch(log, /activeold|new1|new2|ecrnew1|ecrnew2|other|buildkit/);
    assert.match(log, /image prune -f/);
    assert.match(log, /builder prune -f --filter until=168h/);
  } finally { fs.rmSync(root, { recursive: true, force: true }); }
});
