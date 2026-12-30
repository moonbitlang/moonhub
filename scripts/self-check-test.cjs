const assert = require('node:assert/strict');
const { test } = require('node:test');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { spawnSync } = require('node:child_process');
const { snapshotInputs, assertUnchanged, runStage, toolchainEnvironment, nativePackageSelectors } = require('./self-check.cjs');

test('cold jobs initialize the registry before check and stop at the first failure', () => {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'moonhub-self-check-'));
  try {
    fs.mkdirSync(path.join(root, 'scripts'));
    fs.mkdirSync(path.join(root, 'bin'));
    fs.mkdirSync(path.join(root, 'deploy'));
    fs.copyFileSync(path.join(__dirname, '../deploy/base.Dockerfile'), path.join(root, 'deploy/base.Dockerfile'));
    const pin = fs.readFileSync(path.join(root, 'deploy/base.Dockerfile'), 'utf8').match(/^ARG MOONBIT_VERSION=(.+)$/m)[1];
    fs.writeFileSync(path.join(root, 'bin/moonc'), '#!/bin/sh\necho "v' + pin + ' (test)"\n', { mode: 0o755 });
    fs.copyFileSync(path.join(__dirname, 'self-check.cjs'), path.join(root, 'scripts/self-check.cjs'));
    fs.copyFileSync(path.join(__dirname, 'resolve-dependencies.cjs'), path.join(root, 'scripts/resolve-dependencies.cjs'));
    fs.copyFileSync(path.join(__dirname, 'workspace-modules.cjs'), path.join(root, 'scripts/workspace-modules.cjs'));
    const log = path.join(root, 'commands');
    fs.writeFileSync(path.join(root, 'bin/moon'), `#!/bin/sh
printf '%s\\n' "$*" >> "$TEST_LOG"
case "$1" in
  version) exit 0 ;;
  update) touch "$TEST_LOG.registry" ;;
  -C)
    module="$2"
    shift 2
    case "$*" in
      'tree --package') test -f "$TEST_LOG.registry" || exit 99 ;;
      'check --deny-warn')
        test "$module" = moonhub_shared_types || exit 99
        test -f "$TEST_LOG.registry" || exit 99
        exit 7
        ;;
      *) exit 98 ;;
    esac
    ;;
  *) exit 98 ;;
esac
`, { mode: 0o755 });
    const result = spawnSync(process.execPath, ['scripts/self-check.cjs'], {
      cwd: root, encoding: 'utf8',
      env: { ...process.env, TEST_LOG: log, PATH: path.join(root, 'bin') + ':' + process.env.PATH },
    });
    assert.notEqual(result.status, 0);
    assert.deepEqual(fs.readFileSync(log, 'utf8').trim().split('\n'), [
      'version --all', 'update',
      ...require('./workspace-modules.cjs').directories.map(name => `-C ${name} tree --package`),
      '-C moonhub_shared_types check --deny-warn',
    ]);
    assert.match(result.stderr, /MoonBit check moonhub_shared_types: exit 7/);
    assert.match(result.stdout, /START Mooncakes index/);
    assert.match(result.stdout, /PASS Mooncakes index \(\d+\.\ds\)/);
    assert.match(result.stdout, /FAIL MoonBit check moonhub_shared_types/);
  } finally { fs.rmSync(root, { recursive: true, force: true }); }
});

test('stages report progress and terminate a stalled process group at the deadline', async () => {
  const messages = [];
  await assert.rejects(runStage('Stalled download', process.execPath,
    ['-e', "require('node:child_process').spawn(process.execPath, ['-e', 'setInterval(() => {}, 1000)'], { stdio: 'inherit' }); setInterval(() => {}, 1000)"],
    { cwd: os.tmpdir(), timeoutMs: 250, progressMs: 50, log: message => messages.push(message) }), /Stalled download: timed out/);
  assert.ok(messages.some(message => message.includes('RUNNING Stalled download')));
  assert.ok(messages.at(-1).includes('FAIL Stalled download: timed out'));
});

test('stage startup failures are reported and reject immediately', async () => {
  const messages = [];
  await assert.rejects(runStage('Missing tool', '/nonexistent-moonhub-test-command', [],
    { cwd: os.tmpdir(), timeoutMs: 10000, log: message => messages.push(message) }), /ENOENT/);
  assert.ok(messages.some(message => message.includes('FAIL Missing tool')));
});

test('archive inputs detect content changes and added/deleted interfaces without Git', () => {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'moonhub-self-check-'));
  try {
    fs.writeFileSync(path.join(root, 'moon.mod'), 'name = "test/self"\n');
    fs.writeFileSync(path.join(root, 'main.mbt'), 'fn main {}\n');
    fs.mkdirSync(path.join(root, 'package'));
    const api = path.join(root, 'package/pkg.generated.mbti');
    fs.writeFileSync(api, 'pub fn main() -> Unit\n');
    const before = snapshotInputs(root);
    assertUnchanged(before, snapshotInputs(root));
    fs.appendFileSync(path.join(root, 'main.mbt'), '\n');
    assert.throws(() => assertUnchanged(before, snapshotInputs(root)), /main\.mbt/);
    fs.writeFileSync(path.join(root, 'main.mbt'), 'fn main {}\n');
    fs.unlinkSync(api);
    assert.throws(() => assertUnchanged(before, snapshotInputs(root)), /deleted package\/pkg\.generated\.mbti/);
    fs.writeFileSync(api, 'pub fn main() -> Unit\n');
    fs.writeFileSync(path.join(root, 'package/extra.mbti'), '');
    assert.throws(() => assertUnchanged(before, snapshotInputs(root)), /extra\.mbti/);
  } finally { fs.rmSync(root, { recursive: true, force: true }); }
});

test('archive checks ignore generated builds, dependency trees and runner HOME', () => {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'moonhub-self-check-'));
  try {
    fs.writeFileSync(path.join(root, 'main.mbt'), 'fn main {}\n');
    const before = snapshotInputs(root);
    for (const name of ['_build', '.mooncakes', '.home', '.tmp', 'node_modules', 'assets']) {
      fs.mkdirSync(path.join(root, name));
      fs.writeFileSync(path.join(root, name, 'generated.mbt'), 'ignored');
    }
    assertUnchanged(before, snapshotInputs(root));
  } finally { fs.rmSync(root, { recursive: true, force: true }); }
});

test('native package selectors include module packages and omit JS-only packages', () => {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'moonhub-native-selectors-'));
  try {
    fs.mkdirSync(path.join(root, 'fixture/packages/server'), { recursive: true });
    fs.mkdirSync(path.join(root, 'fixture/packages/browser'), { recursive: true });
    fs.writeFileSync(path.join(root, 'fixture/moon.mod'), 'name = "test/fixture"\n');
    fs.writeFileSync(path.join(root, 'fixture/packages/server/moon.pkg'), 'supported_targets = "native"\n');
    fs.writeFileSync(path.join(root, 'fixture/packages/browser/moon.pkg'), 'supported_targets = "js"\n');
    const run = (command, args) => {
      assert.equal(command, 'moon');
      assert.deepEqual(args, ['-C', 'fixture', 'tree', '--package', '--json', '--target', 'native']);
      return {
        status: 0,
        stdout: JSON.stringify({
          root: [0, 1, 2],
          nodes: [
            { module: 'test/fixture', rel: '' },
            { module: 'test/fixture', rel: 'packages/server' },
            { module: 'test/fixture', rel: 'packages/browser' },
          ],
        }),
      };
    };
    assert.deepEqual(nativePackageSelectors(root, 'fixture', run), [
      'test/fixture', 'test/fixture/packages/server',
    ]);
  } finally { fs.rmSync(root, { recursive: true, force: true }); }
});

test('module test entry point rejects module names outside the workspace', () => {
  const { expandShardTargets, main, parseArgs, parseShardSpec, selectShardPackages } = require('./test-module.cjs');
  assert.throws(() => main('unknown'), /Usage: node scripts\/test-module\.cjs/);
  assert.throws(() => parseArgs(['moonhub_server', '--unknown']), /Usage: node scripts\/test-module\.cjs/);
  assert.throws(() => parseArgs(['moonhub_server', '--shard']), /Usage: node scripts\/test-module\.cjs/);
  assert.deepEqual(parseArgs(['moonhub_server', '--update', '--shard', '2/3']), {
    moduleName: 'moonhub_server', update: true, shard: '2/3',
  });
  assert.deepEqual(parseArgs(['--shard=1/3', 'moonhub_server']), {
    moduleName: 'moonhub_server', update: false, shard: '1/3',
  });
  for (const invalid of ['', '0/3', '4/3', '1/0', '-1/3', '1', 'a/b', '1/3/4']) {
    assert.throws(() => parseShardSpec(invalid), /Invalid --shard value/);
  }
  const sample = ['pkg/heavy', 'pkg/m1', 'pkg/m2', 'pkg/m3', 'pkg/s1', 'pkg/s2'];
  const weights = { 'pkg/heavy': 100, 'pkg/m1': 50, 'pkg/m2': 45, 'pkg/m3': 40, 'pkg/s1': 10, 'pkg/s2': 5 };
  const shards = [1, 2, 3].map(i => selectShardPackages(sample, `${i}/3`, weights));
  const reversed = [1, 2, 3].map(i => selectShardPackages([...sample].reverse(), `${i}/3`, weights));
  assert.deepEqual(shards, reversed, 'LPT sharding must be independent of input ordering');
  const combined = shards.flat().sort();
  assert.deepEqual(combined, [...sample].sort(), 'shards must form an exact disjoint partition');
  assert.equal(new Set(combined).size, sample.length);
  assert.ok(shards[0].includes('pkg/heavy'));
  assert.equal(shards[0].includes('pkg/m1'), false, 'heavy package should not share a shard with the second heaviest');

  const repoRoot = path.resolve(__dirname, '..');
  const { nativePackageSelectors } = require('./self-check.cjs');
  const serverSelectors = nativePackageSelectors(repoRoot, 'moonhub_server');
  const expanded = expandShardTargets(repoRoot, 'moonhub_server', serverSelectors);
  assert.ok(expanded.targets.includes('.'));
  assert.equal(expanded.targets.includes('pipeline'), false, 'pipeline should expand to per-file targets');
  assert.ok(expanded.targets.some(target => target === 'pipeline/merge_checks_wbtest.mbt'));
  const serverShards = [1, 2, 3, 4].map(i => selectShardPackages(expanded.targets, `${i}/4`, expanded.weights));
  assert.deepEqual(serverShards.flat().sort(), [...expanded.targets].sort());
});

test('self-check parses optional --shard arguments and rejects invalid combinations', () => {
  const { parseSelfCheckArgs } = require('./self-check.cjs');
  assert.deepEqual(parseSelfCheckArgs([]), { inputsOnly: false, shard: null });
  assert.deepEqual(parseSelfCheckArgs(['--check-inputs']), { inputsOnly: true, shard: null });
  assert.deepEqual(parseSelfCheckArgs(['--shard', '2/4']), {
    inputsOnly: false, shard: { spec: '2/4', index: 2, total: 4 },
  });
  assert.deepEqual(parseSelfCheckArgs(['--shard=4/4']), {
    inputsOnly: false, shard: { spec: '4/4', index: 4, total: 4 },
  });
  assert.throws(() => parseSelfCheckArgs(['--check-inputs', '--shard', '1/4']), /Cannot combine/);
  assert.throws(() => parseSelfCheckArgs(['--shard']), /Usage:/);
  assert.throws(() => parseSelfCheckArgs(['--shard', '5/4']), /Invalid --shard value/);
  assert.throws(() => parseSelfCheckArgs(['--unknown']), /Usage:/);
});

for (const pin of ['0.10.19+testpin-nightly', '1.0.0-rc1+testpin', '1.0.0-rc2+testpin', '1.0.0-rc3+testpin']) for (const mode of ['install', 'failure', 'wrong-version']) {
  test(`a mismatched runner uses an isolated pinned toolchain: ${pin}, ${mode}`, async () => {
    const root = fs.mkdtempSync(path.join(os.tmpdir(), 'moonhub-toolchain-'));
    try {
      fs.mkdirSync(path.join(root, 'deploy'));
      fs.mkdirSync(path.join(root, 'shared/bin'), { recursive: true });
      fs.mkdirSync(path.join(root, 'shared/lib'));
      fs.writeFileSync(path.join(root, 'shared/lib/keep'), 'shared library');
      fs.writeFileSync(path.join(root, 'deploy/base.Dockerfile'), `ARG MOONBIT_VERSION=${pin}\n`);
      const compiler = path.join(root, 'shared/bin/moonc');
      const oldCompiler = '#!/bin/sh\necho "v0.10.15+old (test)"\n';
      fs.writeFileSync(compiler, oldCompiler, { mode: 0o755 });
      const env = { ...process.env, CI: '', MOON_HOME: path.join(root, 'shared'), PATH: path.join(root, 'shared/bin') + ':' + process.env.PATH };
      let installs = 0;
      const run = async (name, command, args, options) => {
        installs++;
        assert.equal(command, 'sh');
        assert.deepEqual(args, ['deploy/install-moonbit.sh', pin]);
        assert.equal(options.env.HOME, env.HOME);
        assert.equal(options.env.MOON_HOME, path.join(root, '.tmp/self-check-moon', pin));
        assert.equal(options.env.PATH.split(path.delimiter)[0], path.join(options.env.MOON_HOME, 'bin'));
        if (mode === 'failure') throw new Error('Download failed');
        fs.mkdirSync(path.join(options.env.MOON_HOME, 'bin'), { recursive: true });
        const version = mode === 'wrong-version' ? '0.10.15+old' : pin;
        fs.writeFileSync(path.join(options.env.MOON_HOME, 'bin/moonc'), '#!/bin/sh\necho "v' + version + ' (test)"\n', { mode: 0o755 });
      };
      if (mode === 'install') {
        const selected = await toolchainEnvironment(root, { env, run });
        assert.equal(installs, 1);
        // Child processes (including npm) must inherit the same compiler/home.
        const result = await runStage('Selected toolchain', process.execPath,
          ['-e', `const {execFileSync}=require('node:child_process'); if (!execFileSync('moonc',['-v'],{encoding:'utf8'}).startsWith('v${pin} ')) process.exit(8); if (process.env.MOON_HOME !== ${JSON.stringify(selected.MOON_HOME)}) process.exit(9);`],
          { cwd: root, env: selected, timeoutMs: 30000, log: () => {} });
        assert.equal(result, undefined);
        assert.deepEqual(await toolchainEnvironment(root, { env, run }), selected);
        assert.equal(installs, 1, 'reuse a verified installation');
        fs.writeFileSync(path.join(selected.MOON_HOME, 'bin/moonc'), oldCompiler, { mode: 0o755 });
        await toolchainEnvironment(root, { env, run });
        assert.equal(installs, 2, 'repair a cached compiler that no longer matches');
      } else {
        await assert.rejects(toolchainEnvironment(root, { env, run }), mode === 'failure' ? /Download failed/ : /does not match/);
        assert.equal(fs.existsSync(path.join(root, '.tmp/self-check-moon', pin, '.moonhub-installed-version')), false);
      }
      assert.equal(fs.readFileSync(compiler, 'utf8'), oldCompiler);
      assert.equal(fs.readFileSync(path.join(root, 'shared/lib/keep'), 'utf8'), 'shared library');
    } finally { fs.rmSync(root, { recursive: true, force: true }); }
  });
}

for (const version of ['0.10.17+093cb8f9c', '0.10.18+fd7c30161-nightly', '1.0.0-rc1+3c0520448', '1.0.0-rc2+ca74ebe6d', '1.0.0-rc3+c5cfbd2c0']) {
  test(`CI keeps the workflow-selected MoonBit toolchain: ${version}`, async () => {
    const root = fs.mkdtempSync(path.join(os.tmpdir(), 'moonhub-ci-moonbit-'));
    try {
      fs.mkdirSync(path.join(root, 'deploy'));
      fs.mkdirSync(path.join(root, 'nightly/bin'), { recursive: true });
      fs.writeFileSync(path.join(root, 'deploy/base.Dockerfile'), 'ARG MOONBIT_VERSION=0.10.17+testpin\n');
      fs.writeFileSync(path.join(root, 'nightly/bin/moonc'), '#!/bin/sh\necho "v' + version + ' (2026-11-02)"\n', { mode: 0o755 });
      const env = {
        ...process.env,
        CI: 'true',
        MOON_HOME: path.join(root, 'nightly'),
        PATH: path.join(root, 'nightly/bin') + path.delimiter + process.env.PATH,
      };
      let installs = 0;
      const selected = await toolchainEnvironment(root, {
        env,
        run: async () => { installs++; throw new Error('CI must not reinstall the deployment pin'); },
      });
      assert.equal(selected, env);
      assert.equal(installs, 0);
    } finally { fs.rmSync(root, { recursive: true, force: true }); }
  });
}

test('development and release check nested assets before testing an archive', t => {
  const development = fs.readFileSync(path.join(__dirname, '../.github/workflows/development.yml'), 'utf8');
  assert.match(development, /run: node scripts\/self-check.cjs --check-inputs\s+- name: Test Wasm CLI/);
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'moonhub-inputs-'));
  t.after(() => fs.rmSync(root, { recursive: true, force: true }));
  const pkg = 'moonhub_server/web/assets';
  fs.mkdirSync(path.join(root, pkg), { recursive: true });
  fs.mkdirSync(path.join(root, 'scripts'));
  fs.mkdirSync(path.join(root, 'deploy'));
  for (const file of ['scripts/self-check.cjs', 'scripts/workspace-modules.cjs', 'scripts/resolve-dependencies.cjs', 'deploy/base.Dockerfile']) {
    fs.copyFileSync(path.join(__dirname, '..', file), path.join(root, file));
  }
  fs.writeFileSync(path.join(root, 'scripts/check-package-boundaries.cjs'), 'console.log("checked boundaries")');
  fs.writeFileSync(path.join(root, 'moonc'), '#!/bin/sh\necho v1.0.0+test\n', { mode: 0o755 });
  fs.writeFileSync(path.join(root, 'moon'), `#!/bin/sh
set -eu
case "$*" in
  fmt) echo formatted > ${pkg}/main.mbt ;;
  '-C moonhub_server info') echo current > ${pkg}/pkg.generated.mbti ;;
  *'build --target wasm'*) exit 9 ;;
esac
`, { mode: 0o755 });
  fs.writeFileSync(path.join(root, pkg, 'moon.pkg'), '');
  assert.ok(snapshotInputs(root).has(pkg + '/moon.pkg'));
  for (const args of [['--check-inputs'], []]) {
    for (const drift of ['format', 'stale', 'missing', 'clean']) {
      fs.writeFileSync(path.join(root, pkg, 'main.mbt'), drift === 'format' ? 'unformatted' : 'formatted\n');
      const api = path.join(root, pkg, 'pkg.generated.mbti');
      if (drift === 'missing') fs.unlinkSync(api);
      else fs.writeFileSync(api, drift === 'stale' ? 'obsolete' : 'current\n');
      const result = spawnSync(process.execPath, ['scripts/self-check.cjs', ...args], {
        cwd: root, encoding: 'utf8', env: { ...process.env, CI: 'true', PATH: root + ':' + process.env.PATH },
      });
      if (drift === 'clean') {
        assert.match(result.stdout, /checked boundaries/);
        if (args.length) assert.equal(result.status, 0, result.stderr);
        else assert.match(result.stderr, /Wasm CLI build: exit 9/);
      } else {
        assert.notEqual(result.status, 0);
        const change = drift === 'missing' ? 'added' : 'modified';
        const file = drift === 'format' ? 'main.mbt' : 'pkg.generated.mbti';
        assert.ok(result.stderr.includes(`${change} ${pkg}/${file}`), result.stderr);
        assert.doesNotMatch(result.stdout, /Package boundaries|Wasm CLI/);
      }
    }
  }
});
