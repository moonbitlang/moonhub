const assert = require('node:assert/strict');
const { commandIndex } = require('./fixtures/command-index.cjs');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { execFileSync, spawnSync } = require('node:child_process');
const { createHash, generateKeyPairSync } = require('node:crypto');
const { test } = require('node:test');
const { runInNewContext } = require('node:vm');
const { directories: workspaceModules } = require('./workspace-modules.cjs');

const oidcProbe = path.join(__dirname, '../deploy/verify-workflow-oidc.cjs');

test('compose, recovery, example env files and server config share consistent env vars and defaults', () => {
  const repoRoot = path.resolve(__dirname, '..');
  const read = rel => fs.readFileSync(path.join(repoRoot, rel), 'utf8');
  const compose = read('compose.yaml');
  const recovery = read('deploy/recovery.sh');
  const dotEnv = read('.env.example');
  const prodEnv = read('deploy/production.env.example');
  const prodSh = read('deploy/production.sh');
  const diffConfig = read('moonhub_server/web/diff_config.mbt');
  const diffDocs = read('docs/moondiff.md');

  // Every interpolated MOONHUB_* env var passed to web or ssh in compose.yaml must be preserved by recovery.sh.
  const serviceSections = [
    ['web', compose.split('\n  web:\n')[1].split('\n  ssh:\n')[0]],
    ['ssh', compose.split('\n  ssh:\n')[1].split('\nvolumes:\n')[0]],
  ];
  for (const [service, block] of serviceSections) {
    const envSection = block.split('\n    environment:\n')[1].split(/\n    [a-z_]+:/)[0];
    const vars = [...envSection.matchAll(/^\s+(MOONHUB_[A-Z0-9_]+):\s*\$\{/gm)].map(m => m[1]);
    assert.ok(vars.length > 0, `expected interpolated MOONHUB_* env vars in compose.yaml ${service} service`);
    for (const key of vars) {
      assert.ok(
        recovery.includes(`env("${service}"; "${key}")`),
        `deploy/recovery.sh upgrade.env must preserve ${service} env var ${key}`,
      );
    }
  }

  // Structured diff defaults must agree across server code, compose.yaml, example env files, and docs.
  const serverConcurrency = diffConfig.match(/env_value\("MOONHUB_DIFF_CONCURRENCY"\)\.unwrap_or\("(\d+)"\)/)?.[1];
  const serverDeadline = diffConfig.match(/env_value\("MOONHUB_DIFF_DEADLINE_MS"\)\.unwrap_or\("(\d+)"\)/)?.[1];
  assert.ok(serverConcurrency && serverDeadline, 'failed to parse diff_config.mbt defaults');
  assert.ok(compose.includes(`MOONHUB_DIFF_CONCURRENCY: \${MOONHUB_DIFF_CONCURRENCY:-${serverConcurrency}}`));
  assert.ok(compose.includes(`MOONHUB_DIFF_DEADLINE_MS: \${MOONHUB_DIFF_DEADLINE_MS:-${serverDeadline}}`));
  assert.ok(dotEnv.includes(`MOONHUB_DIFF_CONCURRENCY=${serverConcurrency}`));
  assert.ok(dotEnv.includes(`MOONHUB_DIFF_DEADLINE_MS=${serverDeadline}`));
  assert.ok(prodEnv.includes(`MOONHUB_DIFF_CONCURRENCY=${serverConcurrency}`));
  assert.ok(prodEnv.includes(`MOONHUB_DIFF_DEADLINE_MS=${serverDeadline}`));
  assert.ok(diffDocs.includes(`| \`MOONHUB_DIFF_CONCURRENCY\` | ${serverConcurrency} `), 'docs/moondiff.md MOONHUB_DIFF_CONCURRENCY default drifted');
  assert.ok(diffDocs.includes(`| \`MOONHUB_DIFF_DEADLINE_MS\` | ${serverDeadline} `), 'docs/moondiff.md MOONHUB_DIFF_DEADLINE_MS default drifted');

  const composeCache = compose.match(/MOONHUB_DIFF_CACHE_BYTES:\s*\$\{MOONHUB_DIFF_CACHE_BYTES-(\d+)\}/)?.[1];
  assert.ok(composeCache, 'failed to parse compose.yaml MOONHUB_DIFF_CACHE_BYTES');
  assert.ok(dotEnv.includes(`MOONHUB_DIFF_CACHE_BYTES=${composeCache}`));
  assert.ok(prodEnv.includes(`MOONHUB_DIFF_CACHE_BYTES=${composeCache}`));
  assert.ok(diffDocs.includes(`| \`MOONHUB_DIFF_CACHE_BYTES\` | ${composeCache} `), 'docs/moondiff.md MOONHUB_DIFF_CACHE_BYTES default drifted');

  // Provider labels default in production.sh must match production.env.example.
  const prodLabels = prodEnv.match(/^MOONHUB_PROVIDER_LABELS=(.+)$/m)?.[1];
  assert.ok(prodLabels, 'missing MOONHUB_PROVIDER_LABELS in deploy/production.env.example');
  assert.ok(prodSh.includes(`MOONHUB_PROVIDER_LABELS:-${prodLabels}`), 'deploy/production.sh MOONHUB_PROVIDER_LABELS default drifted');

  // External tool pins must be sourced from runtime manifests rather than hardcoded in installers/scripts.
  const macInstaller = read('deploy/macos/install-asg-host.sh');
  const macRuntime = JSON.parse(read('deploy/macos/runtime.json'));
  assert.ok(macInstaller.includes('runtime.json') && !macInstaller.includes(macRuntime.tart.version));
  assert.ok(macRuntime.softnet.version_output.startsWith(`softnet ${macRuntime.softnet.version}-`));
  const runnerRelease = read('deploy/runner_release.py');
  const winRuntime = JSON.parse(read('deploy/windows/runtime.json'));
  assert.ok(winRuntime.aws_cli?.version && winRuntime.aws_cli?.url && winRuntime.aws_cli?.sha256);
  assert.ok(runnerRelease.includes('windows/runtime.json') && !runnerRelease.includes(winRuntime.aws_cli.sha256));
});

test('OIDC deployment checks the current and previous public keys', async () => {
  const current = generateKeyPairSync('rsa', { modulusLength: 2048 });
  const previous = generateKeyPairSync('rsa', { modulusLength: 2048 });
  const issuer = 'https://moonhub.example';
  const config = {
    issuer,
    private_key: current.privateKey.export({ format: 'pem', type: 'pkcs8' }),
    previous_keys: [previous.publicKey.export({ format: 'jwk' })],
  };
  const [active, retired] = [current, previous].map(({ publicKey }) => ({
    ...publicKey.export({ format: 'jwk' }),
    kid: createHash('sha256').update(publicKey.export({ format: 'der', type: 'spki' })).digest('base64url'),
    alg: 'RS256',
    use: 'sig',
  }));
  for (const [keys, code] of [
    [[retired, active], 0],
    [[active], 1],
    [[active, active], 1],
    [[active, { ...retired, n: active.n }], 1],
    [[active, { ...retired, d: 'private' }], 1],
  ]) {
    const status = { exitCode: 0 };
    await runInNewContext(fs.readFileSync(oidcProbe, 'utf8'), {
      require: name => name === 'node:fs' ? { readFileSync: () => JSON.stringify(config) } : require(name),
      fetch: async url => {
        const responses = {
          'http://127.0.0.1:8080/.well-known/openid-configuration': { issuer, jwks_uri: issuer + '/-/oidc/jwks' },
          'http://127.0.0.1:8080/-/oidc/jwks': { keys },
        };
        return { ok: url in responses, json: async () => responses[url] };
      },
      AbortSignal,
      console: { log() {}, error() {} },
      process: status,
    });
    assert.equal(status.exitCode, code);
  }
});

const root = fs.mkdtempSync(path.join(os.tmpdir(), 'moonhub-deploy-test-'));
try {
  fs.mkdirSync(path.join(root, 'deploy'));
  fs.mkdirSync(path.join(root, 'js'));
  fs.mkdirSync(path.join(root, 'scripts'));
  fs.copyFileSync(path.join(__dirname, 'resolve-dependencies.cjs'), path.join(root, 'scripts/resolve-dependencies.cjs'));
  fs.copyFileSync(path.join(__dirname, 'workspace-modules.cjs'), path.join(root, 'scripts/workspace-modules.cjs'));
  fs.mkdirSync(path.join(root, 'bin'));
  fs.copyFileSync(path.join(__dirname, '../deploy/deploy.sh'), path.join(root, 'deploy/deploy.sh'));
  fs.copyFileSync(path.join(__dirname, '../deploy/web-blue-green.sh'), path.join(root, 'deploy/web-blue-green.sh'));
  fs.copyFileSync(oidcProbe, path.join(root, 'deploy/verify-workflow-oidc.cjs'));
  fs.copyFileSync(path.join(__dirname, '../compose.yaml'), path.join(root, 'compose.yaml'));
  fs.copyFileSync(path.join(__dirname, '../deploy/upgrade-identity.cjs'), path.join(root, 'deploy/upgrade-identity.cjs'));
  for (const file of ['package.json', 'package-lock.json', 'recovery.sh', 'recovery.jq', 'base-image.sh', 'base.Dockerfile', 'configure-apt.sh', 'install-moonbit.sh', 'active-attempts.cjs', 'buildkitd.toml', 'compose.oidc.yaml', 'compose.storage.yaml', 'compose.storage-aws.yaml']) fs.copyFileSync(path.join(__dirname, '../deploy', file), path.join(root, 'deploy', file));
  for (const file of ['moon.work', '.dockerignore']) fs.copyFileSync(path.join(__dirname, '..', file), path.join(root, file));
  for (const moduleDirectory of workspaceModules) {
    fs.mkdirSync(path.join(root, moduleDirectory), { recursive: true });
    fs.copyFileSync(path.join(__dirname, '..', moduleDirectory, 'moon.mod'), path.join(root, moduleDirectory, 'moon.mod'));
  }
  for (const file of ['package.json', 'package-lock.json']) fs.copyFileSync(path.join(__dirname, '../js', file), path.join(root, 'js', file));
  fs.mkdirSync(path.join(root, 'moonhub_runner_runtime/runner/actions'), { recursive: true });
  for (const file of ['package.json', 'package-lock.json']) fs.copyFileSync(path.join(__dirname, '../moonhub_runner_runtime/runner/actions', file), path.join(root, 'moonhub_runner_runtime/runner/actions', file));
  fs.mkdirSync(path.join(root, 'moonhub_server/storage/s3'), { recursive: true });
  for (const file of ['package.json', 'package-lock.json']) fs.copyFileSync(path.join(__dirname, '../moonhub_server/storage/s3', file), path.join(root, 'moonhub_server/storage/s3', file));
  fs.writeFileSync(path.join(root, '.gitignore'), 'bin/\nbackups/\n*.log\ndeploy/deploy.env\ndeploy/secrets/root_password\nsecret\n');
  const git = args => execFileSync('git', args, { cwd: root, stdio: 'pipe' });
  git(['init', '-q']);
  git(['add', '.']);
  git(['-c', 'user.name=Test', '-c', 'user.email=test@example.invalid', '-c', 'core.hooksPath=/dev/null', 'commit', '-qm', 'fixture']);
  const pgDir = path.join(root, 'bin/postgres');
  fs.mkdirSync(pgDir);
  fs.writeFileSync(path.join(pgDir, 'postgres.json'), JSON.stringify({host:'fixture', user:'moonhub', database:'moonhub'}));
  const log = path.join(root, 'commands.log');
  fs.copyFileSync(path.join(__dirname, 'fixtures/deploy-docker.cjs'), path.join(root, 'bin/docker'));
  fs.chmodSync(path.join(root, 'bin/docker'), 0o755);
  fs.copyFileSync(path.join(__dirname, 'fixtures/deploy-docker.cjs'), path.join(root, 'bin/moonhub'));
  fs.chmodSync(path.join(root, 'bin/moonhub'), 0o755);
  fs.mkdirSync(path.join(root, 'deploy/secrets'), { recursive: true });
  fs.writeFileSync(path.join(root, 'deploy/secrets/root_password'), 'root password');
  const env = {
    ...process.env, PATH: path.join(root, 'bin') + ':' + process.env.PATH,
    TEST_LOG: log, MOONHUB_ROOT_PASSWORD_FILE: path.join(root, 'deploy/secrets/root_password'),
    MOONHUB_POSTGRES_CONFIG_DIR: pgDir,
    MOONHUB_DEPLOY_LOCK_DIR: path.join(root, 'lock'),
    MOONHUB_PULL: '0', MOONHUB_USE_CN_MIRRORS: '',
    MOONHUB_BASE_IMAGE: '', MOONHUB_BASE_REBUILD: '0', DOCKER_DEFAULT_PLATFORM: '',
    MOONBIT_VERSION: '', DEBIAN_MIRROR: '', DEBIAN_SECURITY_MIRROR: '',
    MOONHUB_BACKUP_KEEP: '0', MOONHUB_DEPLOY_WAIT_TIMEOUT: '', MOONHUB_MIGRATION_TIMEOUT: '',
    MOONHUB_OIDC_CONFIG_FILE: '', MOONHUB_STORAGE_CONFIG_FILE: '', MOONHUB_STORAGE_AWS_DIR: '',
  };
  function run(extra = {}, command = 'upgrade', answer) {
    fs.writeFileSync(log, '');
    fs.rmSync(log + '.base', { force: true });
    fs.rmSync(log + '.job-stopped', { force: true });
    const terminal = answer !== undefined;
    const executable = terminal ? 'python3' : 'bash';
    const args = terminal ? [path.join(__dirname, 'fixtures/pty-run.py'), answer, 'bash', 'deploy/deploy.sh', command] : ['deploy/deploy.sh', ...[command].flat()];
    const result = spawnSync(executable, args, { cwd: root, env: { ...env, ...extra }, encoding: 'utf8', input: answer, timeout: 30000 });
    return { ...result, commands: fs.readFileSync(log, 'utf8').split('\n') };
  }
  let result = run({ MOONHUB_POSTGRES_CONFIG_DIR: '' });
  assert.notEqual(result.status, 0);
  assert.match(result.stderr, /MOONHUB_POSTGRES_CONFIG_DIR/);
  assert.ok(!result.commands.some(line => / stop$/.test(line)));
  result = run({ TEST_MISSING_POSTGRES: '1' });
  assert.notEqual(result.status, 0);
  assert.match(result.stderr, /both use PostgreSQL/);
  assert.ok(!result.commands.some(line => / stop$/.test(line)));
  for (const extra of [{ TEST_FAIL: 'empty-schema' }, { TEST_FAIL: 'wrong-schema' },
    { TEST_LIVE_POSTGRES_DIR: '/recovered/postgres' }, { MOONHUB_DATA_VOLUME: 'stale-data' },
    { MOONHUB_SSH_KEYS_VOLUME: 'stale-keys' }]) {
    result = run(extra);
    assert.notEqual(result.status, 0, JSON.stringify(extra));
    assert.ok(!result.commands.some(line => /^(pause|stop|save) | stop$| up /.test(line)), result.commands.join('\n'));
    if (extra.TEST_FAIL) {
      assert.ok(result.commands.some(line => line.startsWith('exec -i --user git web-id node')));
      const probe = result.commands.find(line => line.startsWith('run ') && line.endsWith('node --no-warnings -'));
      assert.ok(probe.includes('--pull never --network fixture_default'));
      assert.ok(probe.includes('src=' + pgDir + ',dst=/run/secrets/moonhub-postgres,readonly'));
      assert.ok(!probe.includes('/data'));
    } else assert.match(result.stderr, /upgrade.env/);
  }
  for (const command of ['check-upgrade', 'upgrade']) {
    result = run({ TEST_FAIL: 'preflight' }, command);
    assert.notEqual(result.status, 0);
    const probe = result.commands.find(line => line.endsWith('python3 scripts/pr-sha-refs.py preflight --timeout-seconds 600'));
    assert.ok(probe.includes('type=volume,src=old_data,dst=/data,readonly,volume-nocopy'));
    assert.ok(probe.includes('src=' + pgDir + ',dst=/run/secrets/moonhub-postgres,readonly'));
    assert.ok(!result.commands.some(line => / stop$| up | pause /.test(line)));
  }
  result = run({ TEST_FRESH: '1' }, 'check-upgrade');
  assert.notEqual(result.status, 0);
  assert.match(result.stderr, /No existing deployment/);
  result = run({ MOONHUB_MIGRATION_TIMEOUT: '0' });
  assert.notEqual(result.status, 0);
  assert.match(result.stderr, /MOONHUB_MIGRATION_TIMEOUT/);
  assert.ok(!result.commands.some(line => / stop$/.test(line)));
  result = run({ TEST_FRESH: '1', TEST_BASIC: '1', MOONHUB_MIGRATION_TIMEOUT: '900' });
  assert.equal(result.status, 0, result.stderr);
  assert.ok(commandIndex(result.commands, line => line.endsWith('web python3 scripts/pr-sha-refs.py upgrade --timeout-seconds 900')) <
    commandIndex(result.commands, line => line.includes(' up ')));
  result = run({ TEST_FAIL: 'build' });
  assert.notEqual(result.status, 0);
  assert.ok(!result.commands.some(line => / stop$/.test(line)), 'build failure stopped services');
  result = run({ MOONHUB_BUILD_IMAGES: '0', TEST_FAIL: 'image' });
  assert.notEqual(result.status, 0);
  assert.ok(!result.commands.some(line => / stop$/.test(line)), 'missing image stopped services');
  result = run({ TEST_FAIL: 'backup' });
  assert.notEqual(result.status, 0);
  assert.ok(!result.commands.some(line => line.includes(' up ')), 'backup failure started replacement services');
  assert.ok(!result.commands.some(line => line.includes(' python3 scripts/pr-sha-refs.py upgrade ')));
  const switchMarker = path.join(root, 'bin/web-switch-pending');
  result = run({ TEST_FAIL: 'migrate', MOONHUB_SWITCH_MARKER: switchMarker, MOONHUB_BACKUP_DIR: path.join(root, 'bin/migration-backup') });
  assert.notEqual(result.status, 0);
  assert.ok(result.commands.some(line => line.includes(' python3 scripts/pr-sha-refs.py upgrade ')), `${result.stderr}\n${result.commands.join('\n')}`);
  assert.ok(fs.existsSync(switchMarker));
  assert.ok(!result.commands.some(line => line.includes(' up ') || line.startsWith('start ')));
  result = run({ MOONHUB_SWITCH_MARKER: switchMarker });
  assert.equal(result.status, 0, result.stderr);
  assert.ok(!fs.existsSync(switchMarker));
  const lines = result.commands;
  assert.ok(lines.some(line => line.endsWith('--wait-timeout 300')));
  const migration = commandIndex(lines, line => line.endsWith('run --rm --no-deps --pull never -T web python3 scripts/pr-sha-refs.py upgrade --timeout-seconds 600'));
  assert.ok(commandIndex(lines, line => line.startsWith('cp ssh-id:/var/lib/moonhub/ssh')) < migration);
  assert.ok(migration < commandIndex(lines, line => line.includes(' up ')));
  const stop = commandIndex(lines, line => / stop$/.test(line));
  const builds = lines.map((line, i) => line.includes(' build ') || line.startsWith('build ') ? i : -1).filter(i => i >= 0);
  assert.equal(builds.length, 1);
  assert.ok(builds.every(i => i < stop), 'build happened during downtime');
  assert.ok(commandIndex(lines, line => line.startsWith('cp web-id:/data')) > stop);
  const save = lines.findIndex(line => line.startsWith('save moonhub-recovery:'));
  if (save === -1) assert.ok(result.stdout.includes('Reusing compressed image archive: images-'), 'missing image export or reuse');
  else assert.ok(save < stop, 'image export happened during downtime');
  assert.ok(lines.some(line => line.startsWith('info --format')));
  assert.ok(!lines.join('\n').includes('pipeline-provider'));
  const backup = fs.readdirSync(path.join(root, 'backups')).find(dir => !dir.startsWith('.'));
  const bundle = path.join(root, 'backups', backup);
  assert.ok(fs.existsSync(path.join(bundle, 'data.tar')));
  const recovered = JSON.parse(fs.readFileSync(path.join(bundle, 'compose.json')));
  assert.equal(recovered.services.web.image, 'sha256:' + '1'.repeat(64));
  assert.ok(!recovered.services.web.image.includes('new-tag'));
  assert.ok(recovered.services.web.environment.includes('LITERAL=$$not_an_env'));
  assert.deepEqual(Object.keys(recovered.services).sort(), ['ssh', 'web']);
  const oidcRoot = path.join(root, 'backups/oidc');
  result = run({ MOONHUB_OIDC_CONFIG_FILE: path.join(root, 'deploy/secrets/root_password'), TEST_OIDC: '1', MOONHUB_BACKUP_DIR: oidcRoot });
  assert.equal(result.status, 0, result.stderr);
  assert.ok(result.commands.some(line => line.includes('compose.oidc.yaml')));
  const validation = commandIndex(result.commands, line => line.includes('oidc-check'));
  assert.ok(validation < commandIndex(result.commands, line => / stop$/.test(line)));
  assert.ok(result.commands[validation].includes('--network none --read-only'));
  assert.ok(result.commands.some(line => line.includes('exec -T --user git web node')));
  const oidcBundle = path.join(oidcRoot, fs.readdirSync(oidcRoot).find(name => !name.startsWith('.')));
  const oidcSaved = JSON.parse(fs.readFileSync(path.join(oidcBundle, 'compose.json')));
  assert.ok(oidcSaved.services.web.volumes.some(v => v.target === '/run/secrets/workflow_oidc' && v.read_only));
  result = run({ TEST_FRESH: '1' }, ['restore', oidcBundle, '--postgres-config-dir', pgDir, '--project', 'oidc-restored', '--http-port', '19015', '--ssh-port', '19016']);
  assert.equal(result.status, 0, result.stderr);
  const oidcStateRoot = path.join(oidcRoot, 'recovered');
  const oidcState = path.join(oidcStateRoot, fs.readdirSync(oidcStateRoot).find(name => fs.existsSync(path.join(oidcStateRoot, name, 'upgrade.env'))));
  assert.match(fs.readFileSync(path.join(oidcState, 'upgrade.env'), 'utf8'), /MOONHUB_OIDC_CONFIG_FILE=.*bindings\/web-/);
  const storageAwsDir = path.join(root, 'bin/storage-aws');
  fs.mkdirSync(storageAwsDir);fs.writeFileSync(path.join(storageAwsDir, 'config'), '[default]');
  const storageRoot = path.join(root, 'backups/storage');
  result = run({ MOONHUB_STORAGE_CONFIG_FILE: path.join(root, 'deploy/secrets/root_password'), MOONHUB_STORAGE_AWS_DIR: storageAwsDir, TEST_STORAGE_CONFIG: '1', TEST_STORAGE_AWS: '1', MOONHUB_BACKUP_DIR: storageRoot });
  assert.equal(result.status, 0, result.stderr);
  assert.ok(result.commands.some(line => line.includes('compose.storage.yaml')));
  const storageValidation = commandIndex(result.commands, line => line.includes('storage-check'));
  assert.ok(storageValidation < commandIndex(result.commands, line => / stop$/.test(line)));
  assert.ok(result.commands[storageValidation].includes('--network none --read-only'));
  assert.ok(result.commands[storageValidation].includes('--user git'));
  const storageBundle = path.join(storageRoot, fs.readdirSync(storageRoot).find(name => !name.startsWith('.')));
  const storageSaved = JSON.parse(fs.readFileSync(path.join(storageBundle, 'compose.json')));
  assert.ok(storageSaved.services.web.volumes.some(v => v.target === '/run/secrets/blob_storage' && v.read_only));
  assert.ok(storageSaved.services.web.volumes.some(v => v.target === '/run/secrets/storage_aws' && v.read_only));
  result = run({ TEST_FRESH: '1' }, ['restore', storageBundle, '--postgres-config-dir', pgDir, '--project', 'storage-restored', '--http-port', '19017', '--ssh-port', '19018']);
  assert.equal(result.status, 0, result.stderr);
  const storageStateRoot = path.join(storageRoot, 'recovered');
  const storageState = path.join(storageStateRoot, fs.readdirSync(storageStateRoot).find(name => fs.existsSync(path.join(storageStateRoot, name, 'upgrade.env'))));
  assert.match(fs.readFileSync(path.join(storageState, 'upgrade.env'), 'utf8'), /MOONHUB_STORAGE_CONFIG_FILE=.*bindings\/web-/);
  assert.match(fs.readFileSync(path.join(storageState, 'upgrade.env'), 'utf8'), /MOONHUB_STORAGE_AWS_DIR=.*bindings\/web-/);
  for (const directory of ['relative', path.join(root, 'missing')]) {
    result = run({ MOONHUB_STORAGE_CONFIG_FILE: path.join(root, 'deploy/secrets/root_password'), MOONHUB_STORAGE_AWS_DIR: directory });
    assert.notEqual(result.status, 0);
    assert.ok(!result.commands.some(line => / stop$/.test(line)));
  }
  result = run({ MOONHUB_STORAGE_CONFIG_FILE: path.join(root, 'deploy/secrets/root_password'), TEST_FAIL: 'storage-config' });
  assert.notEqual(result.status, 0);
  assert.ok(!result.commands.some(line => / stop$/.test(line)), 'invalid storage configuration stopped services');
  for (const file of ['relative.json', path.join(root, 'missing')]) {
    result = run({ MOONHUB_STORAGE_CONFIG_FILE: file });
    assert.notEqual(result.status, 0);
    assert.ok(!result.commands.some(line => / stop$/.test(line)));
  }
  result = run({ MOONHUB_OIDC_CONFIG_FILE: path.join(root, 'deploy/secrets/root_password'), TEST_FAIL: 'oidc-config' });
  assert.notEqual(result.status, 0);
  assert.ok(!result.commands.some(line => / stop$/.test(line)), 'invalid OIDC configuration stopped services');
  for (const file of ['relative.json', path.join(root, 'missing')]) {
    result = run({ MOONHUB_OIDC_CONFIG_FILE: file });
    assert.notEqual(result.status, 0);
    assert.ok(!result.commands.some(line => / stop$/.test(line)));
  }
  result = run({ MOONHUB_OIDC_CONFIG_FILE: path.join(root, 'deploy/secrets/root_password'), TEST_FAIL: 'oidc-health' });
  assert.notEqual(result.status, 0, 'OIDC verification failure reported a successful deployment');
  execFileSync('shasum', ['-a', '256', '-c', 'SHA256SUMS'], { cwd: bundle, stdio: 'pipe' });
  // Exercise recovery of older backups that did not record a scope setting.
  result = run({ TEST_FAIL: 'backup' });
  assert.notEqual(result.status, 0);
  assert.ok(!result.commands.some(line => line.startsWith(' up ')), 'backup failure started replacement services');
  result = run({ TEST_BAD_MOUNT: '1' });
  assert.notEqual(result.status, 0);
  assert.ok(!result.commands.some(line => / stop$/.test(line)), 'unsupported mount stopped services');
  fs.writeFileSync(path.join(root, 'deploy/deploy.env'), 'MOONHUB_ROOT_USER=custom-admin\nMOONHUB_HTTP_PORT=18999\n');
  result = run({ MOONHUB_BUILD_IMAGES: '0' });
  assert.equal(result.status, 0, result.stderr);
  assert.ok(result.commands.join('\n').includes('custom-admin'));
  assert.ok(!result.commands.some(line => line.includes(' build ')));
  fs.appendFileSync(path.join(root, 'deploy/deploy.env'), 'DEBIAN_MIRROR=http://deb.debian.org/debian\nDEBIAN_SECURITY_MIRROR=http://deb.debian.org/debian-security\n');
  for (const pull of ['0', '1']) {
    for (const mirrors of ['0', '1']) {
      result = run({ TEST_BASE_MISSING: '1', MOONHUB_PULL: pull, MOONHUB_USE_CN_MIRRORS: mirrors }, 'build');
      assert.equal(result.status, 0, result.stderr);
      const base = result.commands.find(line => line.startsWith('build ') && line.includes('base.Dockerfile'));
      assert.ok(base.includes(`--build-arg MOONHUB_USE_CN_MIRRORS=${mirrors} `));
      assert.ok(base.includes('--build-arg DEBIAN_MIRROR=http://deb.debian.org/debian '));
      assert.ok(base.includes('--build-arg DEBIAN_SECURITY_MIRROR=http://deb.debian.org/debian-security '));
      assert.equal(base.includes('--pull'), pull === '1');
      assert.ok(!result.commands.some(line => /build.*--pull/.test(line) && !line.includes('base.Dockerfile')), 'application build tried pulling the local base');
    }
  }
  result = run({ MOONHUB_USE_CN_MIRRORS: 'true' });
  assert.notEqual(result.status, 0);
  assert.equal(result.commands.length, 1, 'invalid source switch reached Docker');
  fs.appendFileSync(path.join(root, 'deploy/deploy.env'), 'MOONHUB_USE_CN_MIRRORS=1\n');
  result = run({ TEST_BASE_MISSING: '1' }, 'build');
  assert.equal(result.status, 0, result.stderr);
  assert.ok(result.commands.some(line => line.startsWith('build ') && line.includes('--build-arg MOONHUB_USE_CN_MIRRORS=1 ')));
  result = run({ TEST_BASE_MISSING: '1' }, 'build');
  assert.equal(result.status, 0, result.stderr);
  const baseBuild = result.commands.find(line => line.includes('base.Dockerfile'));
  assert.ok(baseBuild);
  assert.ok(baseBuild.includes('--build-arg MOONHUB_USE_CN_MIRRORS=1'));
  assert.ok(baseBuild.includes('--build-arg DEBIAN_MIRROR=http://deb.debian.org/debian'));
  assert.equal(result.commands.filter(line => line.includes('base.Dockerfile')).length, 1);
  result = run({ TEST_BASE_MISSING: '1', TEST_FAIL: 'base-build' });
  assert.notEqual(result.status, 0);
  assert.ok(!result.commands.some(line => / stop$/.test(line) || line.startsWith('stop ')), 'base failure stopped services');
  assert.ok(!result.commands.some(line => line.startsWith('compose-base ')), 'base failure built application');
  result = run({ MOONHUB_BASE_REBUILD: '1' }, 'build');
  assert.equal(result.status, 0, result.stderr);
  assert.equal(result.commands.filter(line => line.includes('base.Dockerfile')).length, 1);
  assert.ok(result.commands.find(line => line.includes('base.Dockerfile')).includes('--no-cache'));
  result = run({}, ['restore', bundle, '--postgres-config-dir', pgDir]);
  assert.notEqual(result.status, 0, 'restore replaced an existing deployment without confirmation');
  assert.ok(!result.commands.some(line => line.startsWith('stop ') || line.includes(' up ')));
  result = run({ TEST_FRESH: '1', TEST_STORAGE_CHANGE: '1' }, ['restore', bundle, '--postgres-config-dir', pgDir, '--project', 'recovered', '--http-port', '19001', '--ssh-port', '19002']);
  assert.equal(result.status, 0, result.stderr);
  assert.ok(!result.commands.some(line => line.includes(' build ') || line.includes(' pull ')));
  const freshUp = commandIndex(result.commands, line => line.includes(' up '));
  assert.equal(result.commands.filter(line => line.startsWith('run ')).length, 2);
  assert.ok(commandIndex(result.commands, line => line.startsWith('run ')) < freshUp);
  const states = path.join(root, 'backups/recovered');
  const state = path.join(states, fs.readdirSync(states)[0]);
  assert.ok(!result.commands.some(line => line.includes(' python3 scripts/pr-sha-refs.py upgrade ')), 'restore must use the matching database backup');
  const restored = JSON.parse(fs.readFileSync(path.join(state, 'compose.json')));
  assert.equal(restored.services.web.image, 'sha256:' + '9'.repeat(64), 'cross-storage restore did not pin the loaded local image ID');
  assert.equal(restored.services.web.ports[0].published, '19001');
  assert.equal(restored.services.web.ports[0].host_ip, '127.0.0.1');
  assert.deepEqual(Object.keys(restored.services).sort(), ['ssh', 'web']);
  assert.ok(restored.volumes.data.name.startsWith('recovered-'));
  assert.ok(fs.readFileSync(path.join(state, 'upgrade.env'), 'utf8').includes('MOONHUB_DATA_VOLUME='));
  result = run({ TEST_FAIL: 'extract' }, ['restore', bundle, '--postgres-config-dir', pgDir, '--replace']);
  assert.notEqual(result.status, 0);
  assert.ok(!result.commands.some(line => line.startsWith('stop ') || line.includes(' up ')), 'failed extraction touched current services');
  result = run({}, ['restore', bundle, '--postgres-config-dir', pgDir, '--replace']);
  assert.equal(result.status, 0, result.stderr);
  assert.ok(commandIndex(result.commands, line => line.startsWith('cp web-id:/data')) < commandIndex(result.commands, line => line.includes(' up ')));
  assert.ok(!result.commands.some(line => line.startsWith('volume rm')), 'restore deleted original volumes');
  result = run({ TEST_FAIL: 'backup' }, ['restore', bundle, '--postgres-config-dir', pgDir, '--replace']);
  assert.notEqual(result.status, 0);
  assert.ok(!result.commands.some(line => line.includes(' up ')), 'failed protection backup started replacement');
  result = run({ TEST_FAIL: 'start' }, ['restore', bundle, '--postgres-config-dir', pgDir, '--replace']);
  assert.notEqual(result.status, 0);
  assert.ok(commandIndex(result.commands, line => line.startsWith('cp web-id:/data')) < commandIndex(result.commands, line => line.includes(' up ')));
  assert.ok(!result.commands.some(line => line.startsWith('volume rm')), 'startup failure deleted original volumes');
  const basicRoot = path.join(root, 'backups/basic');
  result = run({ TEST_BASIC: '1', MOONHUB_BACKUP_DIR: basicRoot });
  assert.equal(result.status, 0, result.stderr);
  const basic = path.join(basicRoot, fs.readdirSync(basicRoot).find(name => !name.startsWith('.')));
  result = run({ TEST_FRESH: '1' }, ['restore', basic, '--postgres-config-dir', pgDir, '--project', 'basic', '--http-port', '19003', '--ssh-port', '19004']);
  assert.equal(result.status, 0, result.stderr);
  assert.deepEqual(Object.keys(JSON.parse(fs.readFileSync(path.join(basic, 'compose.json'))).services).sort(), ['ssh', 'web']);
  const postgresBackupRoot = path.join(root, 'backups/postgres');
  result = run({
    TEST_BASIC: '1',
    MOONHUB_BACKUP_DIR: postgresBackupRoot,
  });
  assert.equal(result.status, 0, result.stderr);
  assert.ok(!result.commands.some(line => line.startsWith('cp ') && line.includes('moonhub-postgres')));
  const postgresBackup = path.join(postgresBackupRoot, fs.readdirSync(postgresBackupRoot).find(name => !name.startsWith('.')));
  const restorePostgres = ['restore', postgresBackup, '--project', 'postgres', '--http-port', '19011', '--ssh-port', '19012'];
  result = run({ TEST_FRESH: '1' }, restorePostgres);
  assert.notEqual(result.status, 0);
  assert.match(result.stderr, /--postgres-config-dir/);
  assert.ok(!result.commands.some(line => line.startsWith('load ') || line.includes(' up ')));
  const postgresConfig = path.join(postgresBackupRoot, 'postgres-restore');
  const postgresJson = JSON.stringify({ host: 'postgres-restored', database: 'moonhub', user: 'moonhub' });
  fs.mkdirSync(postgresConfig);
  fs.writeFileSync(path.join(postgresConfig, 'postgres.json'), postgresJson);
  fs.writeFileSync(path.join(postgresConfig, 'root.crt'), 'test CA');
  result = run({ TEST_FRESH: '1' }, [...restorePostgres, '--postgres-config-dir', postgresConfig]);
  assert.equal(result.status, 0, result.stderr);
  const restoredPostgresRoot = path.join(postgresBackupRoot, 'recovered');
  const postgresState = path.join(restoredPostgresRoot, fs.readdirSync(restoredPostgresRoot)[0]);
  const postgresCompose = JSON.parse(fs.readFileSync(path.join(postgresState, 'compose.json')));
  for (const service of ['web', 'ssh']) {
    const binding = postgresCompose.services[service].volumes.find(volume => volume.target === '/run/secrets/moonhub-postgres');
    assert.equal(binding.source, './postgres');
  }
  assert.equal(fs.readFileSync(path.join(postgresState, 'postgres/postgres.json'), 'utf8'), postgresJson);
  assert.equal(fs.readFileSync(path.join(postgresState, 'postgres/root.crt'), 'utf8'), 'test CA');
  assert.ok(fs.readFileSync(path.join(postgresState, 'upgrade.env'), 'utf8').includes('MOONHUB_POSTGRES_CONFIG_DIR='));
  const afterRestore = { TEST_RESTORED_COMPOSE: path.join(postgresState, 'compose.json'),
    TEST_LIVE_POSTGRES_DIR: path.join(postgresState, 'postgres'), MOONHUB_POSTGRES_CONFIG_DIR: path.join(postgresState, 'postgres') };
  result = run(afterRestore, 'check-upgrade');
  assert.notEqual(result.status, 0, 'updating only the database directory accepted pre-restore volumes');
  assert.match(result.stderr, /MOONHUB_DATA_VOLUME and MOONHUB_SSH_KEYS_VOLUME/);
  result = run({ ...afterRestore, MOONHUB_DEPLOY_ENV_FILE: path.join(postgresState, 'upgrade.env') }, 'check-upgrade');
  assert.equal(result.status, 0, result.stderr);
  const limitedRoot = path.join(root, 'backups/limited');
  result = run({ TEST_RESOURCE_LIMITS: '1', MOONHUB_BACKUP_DIR: limitedRoot });
  assert.equal(result.status, 0, result.stderr);
  const limitedBundle = path.join(limitedRoot, fs.readdirSync(limitedRoot).find(name => !name.startsWith('.')));
  const limited = JSON.parse(fs.readFileSync(path.join(limitedBundle, 'compose.json')));
  assert.equal(limited.services.web.cgroup_parent, 'moonhub.slice');
  assert.equal(limited.services.web.cpus, 0.5);
  assert.equal(limited.services.web.mem_limit, 536870912);
  assert.equal(limited.services.web.logging.options['max-size'], '10m');
  result = run({ TEST_FRESH: '1' }, ['restore', limitedBundle, '--postgres-config-dir', pgDir]);
  assert.equal(result.status, 0, result.stderr);
  const limitedStateRoot = path.join(root, 'backups/limited/recovered');
  const limitedState = path.join(limitedStateRoot, fs.readdirSync(limitedStateRoot)[0]);
  const restoredLimited = JSON.parse(fs.readFileSync(path.join(limitedState, 'compose.json')));
  assert.equal(restoredLimited.services.web.cgroup_parent, 'moonhub.slice');
  assert.equal(restoredLimited.services.web.mem_limit, 536870912);
  // Real gzip/tar/checksum/hard-link operations, with only Docker responses mocked.
  const efficientRoot = path.join(root, 'backups/efficient');
  const efficientEnv = { MOONHUB_BACKUP_DIR: efficientRoot };
  result = run(efficientEnv);
  assert.equal(result.status, 0, result.stderr);
  const completeBundles = () => fs.readdirSync(efficientRoot).filter(name => /^20\d{6}-\d{6}\./.test(name));
  const firstEfficient = path.join(efficientRoot, completeBundles()[0]);
  const firstArchive = fs.statSync(path.join(firstEfficient, 'images.tar'));
  for (const file of ['images.tar']) {
    assert.deepEqual([...fs.readFileSync(path.join(firstEfficient, file)).subarray(0, 2)], [0x1f, 0x8b]);
    execFileSync('gzip', ['-t', path.join(firstEfficient, file)]);
  }
  result = run(efficientEnv);
  assert.equal(result.status, 0, result.stderr);
  assert.ok(!result.commands.some(line => line.startsWith('save moonhub-recovery:') || line.includes('docker.sock save ')), 'unchanged backup images were exported twice');
  const secondEfficient = path.join(efficientRoot, completeBundles().find(name => path.join(efficientRoot, name) !== firstEfficient));
  assert.equal(fs.statSync(path.join(secondEfficient, 'images.tar')).ino, firstArchive.ino, 'archives duplicated disk blocks');
  // A copied bundle is sufficient; the source cache and source bundle are optional.
  const standalone = path.join(root, 'backups/standalone');
  fs.cpSync(secondEfficient, standalone, { recursive: true });
  result = run({ TEST_FRESH: '1' }, ['restore', standalone, '--postgres-config-dir', pgDir, '--project', 'standalone', '--http-port', '19007', '--ssh-port', '19008']);
  assert.equal(result.status, 0, result.stderr);
  // Existing uncompressed bundles remain valid with the updated recovery tool.
  for (const file of ['images.tar']) {
    const archive = path.join(standalone, file);
    fs.writeFileSync(archive, require('node:zlib').gunzipSync(fs.readFileSync(archive)));
    const hash = createHash('sha256').update(fs.readFileSync(archive)).digest('hex');
    const sums = path.join(standalone, 'SHA256SUMS');
    fs.writeFileSync(sums, fs.readFileSync(sums, 'utf8').split('\n').map(line => line.endsWith(`  ./${file}`) ? `${hash}  ./${file}` : line).join('\n'));
  }
  result = run({ TEST_FRESH: '1' }, ['restore', standalone, '--postgres-config-dir', pgDir, '--project', 'legacy', '--http-port', '19007', '--ssh-port', '19008']);
  assert.equal(result.status, 0, result.stderr);
  const orphanArchive = path.join(efficientRoot, '.image-cache/unreferenced.tar.gz');
  fs.writeFileSync(orphanArchive, require('node:zlib').gzipSync('unused'));
  fs.writeFileSync(orphanArchive + '.sha256', 'unused');
  // Retention runs only after success and leaves unrelated/incomplete directories alone.
  const oldBundle = path.join(efficientRoot, '20200101-000000.old');
  fs.renameSync(firstEfficient, oldBundle);
  const unrelated = path.join(efficientRoot, '20190101-000000.other');
  fs.cpSync(oldBundle, unrelated, { recursive: true });
  const otherManifest = JSON.parse(fs.readFileSync(path.join(unrelated, 'manifest.json')));
  otherManifest.project = 'other-project';
  fs.writeFileSync(path.join(unrelated, 'manifest.json'), JSON.stringify(otherManifest));
  result = run({ ...efficientEnv, MOONHUB_BACKUP_KEEP: '2', TEST_FAIL: 'start' });
  assert.notEqual(result.status, 0);
  assert.ok(fs.existsSync(oldBundle), 'failed switch pruned recovery history');
  result = run({ ...efficientEnv, MOONHUB_BACKUP_KEEP: '2' });
  assert.equal(result.status, 0, result.stderr);
  assert.ok(!fs.existsSync(oldBundle));
  assert.ok(fs.existsSync(unrelated));
  assert.ok(!fs.existsSync(orphanArchive), 'unreferenced cached image was retained');
  assert.equal(completeBundles().filter(name => name !== path.basename(unrelated)).length, 2);
  // Export/data-copy failures never leave partial bundles behind.
  result = run({ ...efficientEnv, TEST_FAIL: 'backup' });
  assert.notEqual(result.status, 0);
  assert.ok(!fs.readdirSync(efficientRoot).some(name => name.startsWith('.partial-')));
  const cachedImage = path.join(efficientRoot, '.image-cache', fs.readdirSync(path.join(efficientRoot, '.image-cache')).find(name => /^images-.*\.tar\.gz$/.test(name)));
  fs.unlinkSync(cachedImage); // do not mutate the retained bundles' linked bytes
  fs.writeFileSync(cachedImage, 'corrupt cached image');
  result = run(efficientEnv);
  assert.equal(result.status, 0, result.stderr);
  assert.ok(result.commands.some(line => line.startsWith('save moonhub-recovery:')), 'corrupt image cache was reused');
  const failedRoot = path.join(root, 'backups/failed-export');
  result = run({ MOONHUB_BACKUP_DIR: failedRoot, TEST_FAIL: 'export' });
  assert.notEqual(result.status, 0);
  assert.ok(!result.commands.some(line => / stop$/.test(line)), 'export failure stopped Web/SSH');
  assert.ok(!fs.readdirSync(failedRoot).some(name => name.startsWith('.partial-')));
  assert.ok(!fs.readdirSync(path.join(failedRoot, '.image-cache')).some(name => name.startsWith('.pending-')));
  // Operator paths may end in /; the new recovery point must never be pruned.
  const trailingRoot = path.join(root, 'backups/trailing-root');
  const trailingEnv = { MOONHUB_BACKUP_DIR: trailingRoot + '/', MOONHUB_BACKUP_KEEP: '1' };
  for (let attempt = 0; attempt < 2; attempt++) {
    result = run(trailingEnv);
    assert.equal(result.status, 0, result.stderr);
    const created = result.stdout.match(/Backup created: (.+)/)[1];
    assert.ok(fs.existsSync(created), 'retention deleted the newly created backup');
    assert.equal(fs.readdirSync(trailingRoot).filter(name => /^20\d{6}-\d{6}\./.test(name)).length, 1);
    execFileSync('shasum', ['-a', '256', '-c', 'SHA256SUMS'], { cwd: created, stdio: 'pipe' });
  }
  // A damaged newer copy must not evict the last older verified recovery point.
  const damagedRoot = path.join(root, 'backups/damaged-history');
  const damagedEnv = { MOONHUB_BACKUP_DIR: damagedRoot };
  const historical = [];
  for (const [index, label] of ['good', 'missing', 'corrupt'].entries()) {
    result = run(damagedEnv);
    assert.equal(result.status, 0, result.stderr);
    const created = result.stdout.match(/Backup created: (.+)/)[1];
    const renamed = path.join(damagedRoot, `2020010${index + 1}-000000.${label}`);
    fs.renameSync(created, renamed);
    historical.push(renamed);
  }
  fs.unlinkSync(path.join(historical[1], 'data.tar'));
  fs.appendFileSync(path.join(historical[2], 'data.tar'), 'corrupt');
  result = run({ ...damagedEnv, MOONHUB_BACKUP_KEEP: '2' });
  assert.equal(result.status, 0, result.stderr);
  assert.ok(fs.existsSync(historical[0]), 'damaged backups evicted the last verified historical recovery point');
  assert.ok(fs.existsSync(historical[1]) && fs.existsSync(historical[2]), 'retention deleted damaged bundles instead of leaving them for inspection');
  execFileSync('shasum', ['-a', '256', '-c', 'SHA256SUMS'], { cwd: historical[0], stdio: 'pipe' });
  for (const invalid of ['-1', '1001', 'all']) {
    result = run({ MOONHUB_BACKUP_KEEP: invalid });
    assert.notEqual(result.status, 0);
    assert.equal(result.commands.length, 1, 'invalid retention reached Docker');
  }
  const checksums = fs.readFileSync(path.join(bundle, 'SHA256SUMS'), 'utf8');
  fs.writeFileSync(path.join(bundle, 'SHA256SUMS'), checksums.split('\n').filter(line => !line.endsWith('./data.tar')).join('\n'));
  result = run({ TEST_FRESH: '1' }, ['restore', bundle, '--postgres-config-dir', pgDir]);
  assert.notEqual(result.status, 0);
  assert.equal(result.commands.length, 1, 'incomplete checksum inventory reached Docker');
  fs.writeFileSync(path.join(bundle, 'SHA256SUMS'), checksums);
  fs.appendFileSync(path.join(bundle, 'data.tar'), 'corrupt');
  result = run({ TEST_FRESH: '1' }, ['restore', bundle, '--postgres-config-dir', pgDir]);
  assert.notEqual(result.status, 0);
  assert.equal(result.commands.length, 1, 'corrupt backup reached Docker');
  console.log('Deployment script tests passed: Web/SSH backup, checksum-verified image reuse, safe retention/cache GC, failed export cleanup, build-before-stop, corruption rejection and protected replacement.');
} finally {
  fs.rmSync(root, { recursive: true, force: true });
}
