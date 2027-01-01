const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { createHash } = require('node:crypto');
const vm = require('node:vm');
const { execFileSync, spawnSync } = require('node:child_process');
const { test } = require('node:test');
const {
  archiveContentsMatch,
  checkMooncakesVersion,
  modules: moonhubModules,
  publishedPackageMatches,
} = require('./check-mooncakes-version.cjs');
const { checkBump: checkMooncakesSkillBump, checkRegistry: checkMooncakesSkillRegistry } = require('./check-mooncakes-skill-version.cjs');
const { registryDependencies } = require('./check-mooncakes-packages.cjs');

const root = path.resolve(__dirname, '..');
const ci = fs.readFileSync(path.join(root, '.github/workflows/ci.yml'), 'utf8');
const frontendWorkflow = fs.readFileSync(path.join(root, '.github/workflows/frontend-checks.yml'), 'utf8');
const frontendAction = fs.readFileSync(path.join(root, '.github/actions/frontend-checks/action.yml'), 'utf8');
const releaseWorkflow = fs.readFileSync(path.join(root, '.github/workflows/release.yml'), 'utf8');
const deployDocument = JSON.parse(fs.readFileSync(path.join(root, 'deploy/github-deploy-document.json'), 'utf8'));
const mooncakesRelease = fs.readFileSync(path.join(root, 'deploy/mooncakes-release.sh'), 'utf8');
const { release, runnerReleasePlatforms, releaseRequiresApplicationDeployment } = require('./github-release.cjs');
const development = fs.readFileSync(path.join(root, '.github/workflows/development.yml'), 'utf8');
const results = ['success', 'failure', 'cancelled', 'skipped'];

test('all parallel release checks are in one fail-fast matrix on the candidate SHA', () => {
  const matrix = ci.match(/^  checks:\n([\s\S]*?)(?=^  windows-runner-bundle:)/m)?.[1];
  assert.ok(matrix);
  assert.match(matrix, /strategy:\n      fail-fast: true\n      matrix:\n        include:/);
  assert.match(matrix, /actions\/checkout@[a-f0-9]+[\s\S]*fetch-depth: .*matrix\.check == 'mooncakes-version' && '0'/);
  assert.doesNotMatch(matrix, /^\s+(ref|continue-on-error|needs):/m);
  const checks = {
    'self-check': /name: Build and test MoonHub\n        if: matrix\.check == 'self-check'\n        run: node scripts\/self-check\.cjs --shard \$\{\{ matrix\.shard \}\}/,
    'docker-ssh': /name: Exercise the production Web and SSH image\n        if: matrix\.check == 'docker-ssh'/,
    'windows-runner': /name: Test Windows VM job accounts\n        if: matrix\.check == 'windows-runner'/,
    'macos-runner': /name: Test native runtime and prepared-slot lifecycle\n        if: matrix\.check == 'macos-runner'/,
    frontend: /uses: \.\/\.github\/actions\/frontend-checks\n        if: matrix\.check == 'frontend'\n        with:\n          repository-navigation-only: 'false'\n          shard-index: \$\{\{ matrix\.shard \}\}\n          shard-total: '5'/,
    'build-deploy-regressions': /name: Test build, deployment and Compose scripts\n        if: matrix\.check == 'build-deploy-regressions'/,
    'mooncakes-version': /name: Check Mooncakes modules and skill\n        if: matrix\.check == 'mooncakes-version'[\s\S]*inputs\.baseline[\s\S]*mooncakes-release\.sh check/,
  };
  assert.deepEqual([...matrix.matchAll(/^          - check: (\S+)$/gm)].map(match => match[1]), [
    'self-check', 'self-check', 'self-check', 'self-check',
    'docker-ssh', 'windows-runner', 'macos-runner',
    'frontend', 'frontend', 'frontend', 'frontend', 'frontend',
    'build-deploy-regressions', 'mooncakes-version',
  ]);
  assert.deepEqual(
    [...matrix.matchAll(/check: self-check[\s\S]*?shard: '([^']+)'/g)].map(match => match[1]),
    ['1/4', '2/4', '3/4', '4/4'],
  );
  assert.deepEqual(
    [...matrix.matchAll(/check: frontend[\s\S]*?shard: '([^']+)'/g)].map(match => match[1]),
    ['1', '2', '3', '4', '5'],
  );
  assert.match(matrix, /actions\/cache@55cc8345863c7cc4c66a329aec7e433d2d1c52a9[\s\S]*release-buildx-v1-/);
  assert.match(matrix, /--allow=fs\.write=\$RUNNER_TEMP[\s\S]*cache-to=type=local,dest=\$RUNNER_TEMP\/buildx-cache-new,mode=max[\s\S]*--allow=fs\.read=\$RUNNER_TEMP[\s\S]*cache-from=type=local,src=\$RUNNER_TEMP\/buildx-cache/);
  assert.match(matrix, /docker pull busybox:1\.37[\s\S]*docker pull postgres:16-bookworm[\s\S]*package-linux-runner-release\.sh[\s\S]*wait "\$busybox_pull_pid"\s+wait "\$postgres_pull_pid"[\s\S]*linux-vm-ci\.sh/);
  for (const command of Object.values(checks)) assert.match(matrix, command);
  for (const artifact of ['image-artifact', 'image-checksum', 'linux-bundle-artifact', 'linux-bundle-checksum']) {
    assert.ok(ci.includes('value: ${{ jobs.checks.outputs.' + artifact + ' }}'));
  }
});

test('the release gate requires a successful matrix and the conditional Windows bundle', () => {
  const dependencies = ci.match(/name: CI required\n    if: \$\{\{ always\(\) \}\}\n    needs: \[([^\]]+)\]/)?.[1];
  assert.equal(dependencies, 'checks, windows-runner-bundle');
  assert.ok(ci.includes('CHECKS_RESULT: ${{ needs.checks.result }}'));
  assert.ok(ci.includes('WINDOWS_RUNNER_BUNDLE_RESULT: ${{ needs.windows-runner-bundle.result }}'));
  assert.match(ci, /windows-runner-bundle:\n    name: Pin tested Windows runner artifact\n    if: inputs\.update-windows-ami\n    needs: checks/);
  const gate = ci.match(/      - name: Require all checks to succeed[\s\S]*?        run: \|\n((?:          .+\n)+)/)?.[1];
  assert.ok(gate);
  for (const updateWindows of [true, false]) {
    for (const checks of results) {
      for (const windows of results) {
        const { status } = spawnSync('bash', ['-e', '-c', gate], {
          env: { ...process.env, CHECKS_RESULT: checks, WINDOWS_RUNNER_BUNDLE_RESULT: windows, UPDATE_WINDOWS_AMI: String(updateWindows) },
        });
        assert.equal(status === 0, checks === 'success' && windows === (updateWindows ? 'success' : 'skipped'),
          `updateWindows=${updateWindows} checks=${checks} windows=${windows}`);
      }
    }
  }
});

const mooncakesModule = 'hackwaly/moonhub';
const moonManifest = version => `name = "${mooncakesModule}"\nversion = "${version}"\n`;

test('a version unchanged from production skips Mooncakes while a bump must clear registry history', async () => {
  const productionManifest = moonManifest('0.1.2');
  const noRegistry = async () => assert.fail('unexpected Mooncakes request');
  const unchanged = await checkMooncakesVersion(moonManifest('0.1.2') + '// Other changes\n', noRegistry, { productionManifest });
  assert.equal(unchanged.publish, false);
  for (const version of ['0.1.1', '0.1.2-rc.1', '0.1.2+rebuild']) {
    await assert.rejects(checkMooncakesVersion(moonManifest(version), noRegistry, { productionManifest }), /higher SemVer precedence than production version 0\.1\.2/);
  }
  const fetchHistory = async () => Response.json({ module: mooncakesModule, versions: [{ version: '0.1.3' }] });
  await assert.rejects(checkMooncakesVersion(moonManifest('0.1.3'), fetchHistory, { productionManifest }), /must be newer than 0\.1\.3/);
  assert.equal((await checkMooncakesVersion(moonManifest('0.1.4'), fetchHistory, { productionManifest })).publish, true);
});

test('new library and runner modules support their first Mooncakes release', async () => {
  for (const key of ['shared_types', 'domain', 'api', 'diff_protocol', 'io', 'runner_protocol', 'runner_runtime', 'runner']) {
    const { name } = moonhubModules[key];
    const manifest = `name = "${name}"\nversion = "0.1.0"\n`;
    const result = await checkMooncakesVersion(manifest, async url => {
      assert.equal(url, `https://mooncakes.io/api/v0/manifest/${name}`);
      return new Response(null, { status: 404 });
    }, { moduleName: name });
    assert.equal(result.publish, true, name);
    assert.match(result.message, /first Mooncakes release/);
  }
});

test('each module version check writes the module-specific publication output', () => {
  const fixture = fs.mkdtempSync(path.join(os.tmpdir(), 'moonhub-module-version-check-'));
  try {
    const script = path.join(root, 'scripts/check-mooncakes-version.cjs');
    for (const [key, { name, directory }] of Object.entries(moonhubModules)) {
      const outputName = key === 'cli' ? 'publish' : `publish_${key}`;
      const baselineVersion = key === 'cli' ? '0.1.2' : '0.0.0';
      const candidateVersion = key === 'cli' ? '0.1.3' : '0.1.1';
      fs.mkdirSync(path.join(fixture, directory), { recursive: true });
      fs.writeFileSync(path.join(fixture, directory, 'moon.mod'), `name = "${name}"\nversion = "${candidateVersion}"\n`);
      const baseline = path.join(fixture, `${key}-baseline.mod`);
      fs.writeFileSync(baseline, `name = "${name}"\nversion = "${baselineVersion}"\n`);
      const output = path.join(fixture, `${key}-output`);
      fs.writeFileSync(output, '');
      const result = spawnSync(process.execPath, [script, '--detect-bump', baseline], {
        cwd: fixture,
        env: { ...process.env, MOONHUB_MODULE: key, GITHUB_OUTPUT: output },
        encoding: 'utf8',
      });
      assert.equal(result.status, 0, result.stderr);
      assert.equal(fs.readFileSync(output, 'utf8'), `${outputName}=true\n`, key);
    }
  } finally {
    fs.rmSync(fixture, { recursive: true, force: true });
  }
});

test('Mooncakes skill releases use immutable SemVer versions and detect publication retries', () => {
  assert.equal(checkMooncakesSkillBump('0.1.0', '').publish, true);
  assert.equal(checkMooncakesSkillBump('0.1.0', '0.1.0').publish, false);
  assert.equal(checkMooncakesSkillBump('0.1.1', '0.1.0').publish, true);
  assert.throws(() => checkMooncakesSkillBump('0.1.0+build', '0.1.0'), /higher SemVer precedence/);
  assert.throws(() => checkMooncakesSkillBump('0.1.0', '0.1.1'), /higher SemVer precedence than production version/);

  const registry = [{ owner: 'Hackwaly', name: 'moonhub', version: '0.1.0' }];
  assert.deepEqual(checkMooncakesSkillRegistry('0.1.0', registry), {
    publish: false, alreadyPublished: true, message: 'hackwaly/moonhub@0.1.0 is already published',
  });
  assert.equal(checkMooncakesSkillRegistry('0.1.1', registry).publish, true);
  assert.throws(() => checkMooncakesSkillRegistry('0.1.0+build', registry), /must be newer than published version/);
  assert.throws(() => checkMooncakesSkillRegistry('0.0.9', registry), /must be newer than published version/);
});

test('release checks the registry and exact skill contents before and after approval', () => {
  assert.match(ci, /mooncakes-release\.sh check "\$RELEASE_BASELINE"/);
  assert.match(development, /scripts\/github-release\.cjs package-baseline[\s\S]*mooncakes-release\.sh check "\$RELEASE_BASELINE"/);
  assert.match(releaseWorkflow, /mooncakes-release\.sh publish "\$EXPECTED_BASELINE"/);
  assert.match(mooncakesRelease, /moonx moonbit-community\/skills list --json[\s\S]*--check-registry[\s\S]*diff -ru skills\/moonhub/);
  assert.match(mooncakesRelease, /if \[\[ "\$mode" == check \]\]; then[\s\S]*node scripts\/check-mooncakes-packages\.cjs[\s\S]*exit 0\nfi[\s\S]*moonx moonbit-community\/skills --moon-home "\$MOON_HOME" publish skills\/moonhub/);
});

test('staged registry metadata preserves the packaged dependency pins', () => {
  assert.deepEqual({ ...registryDependencies('import {\n  "a/b@0.1.0", // comment\n  "x/y@1.0.0-rc.1+build",\n}') }, {
    'a/b': '0.1.0', 'x/y': '1.0.0-rc.1+build',
  });
  assert.deepEqual({ ...registryDependencies('name = "a/b"\n') }, {});
  assert.throws(() => registryDependencies('import { "a/b", }'), /Expected a versioned registry dependency/);
  assert.throws(() => registryDependencies('import { "a/b@0.1.0", "a/b@0.1.1", }'), /Duplicate registry dependency/);
});

test('Mooncakes release retries skip verified uploads and publish the remaining artifacts in order', () => {
  const fixture = fs.mkdtempSync(path.join(os.tmpdir(), 'moonhub-mooncakes-release-'));
  try {
    const source = path.join(fixture, 'source');
    const bin = path.join(fixture, 'bin');
    fs.mkdirSync(path.join(source, 'deploy'), { recursive: true });
    fs.mkdirSync(bin);
    fs.writeFileSync(path.join(source, 'deploy/base.Dockerfile'), 'ARG MOONBIT_VERSION=1.0.0+test\n');
    fs.writeFileSync(path.join(source, 'deploy/install-moonbit.sh'), 'test -z "${MOONCAKES_CREDENTIALS+x}"\nmkdir -p "$MOON_HOME"\n');
    fs.mkdirSync(path.join(source, 'skills'));
    fs.writeFileSync(path.join(source, 'skills/moonhub.version'), '0.1.0\n');
    for (const { directory, name } of Object.values(moonhubModules)) {
      fs.mkdirSync(path.join(source, directory));
      fs.writeFileSync(path.join(source, directory, 'moon.mod'), `name = "${name}"\nversion = "0.1.0"\n`);
    }
    const git = (...args) => execFileSync('git', args, { cwd: source, encoding: 'utf8' }).trim();
    git('init', '-q');
    git('add', '.');
    git('-c', 'core.hooksPath=/dev/null', '-c', 'user.name=Test', '-c', 'user.email=test@example.invalid', 'commit', '-qm', 'candidate');
    const sha = git('rev-parse', 'HEAD');
    fs.writeFileSync(path.join(bin, 'moonc'), '#!/bin/sh\necho v1.0.0+test\n', { mode: 0o755 });
    fs.writeFileSync(path.join(bin, 'node'), `#!/bin/sh
if [ "$1" = -p ]; then echo "shared_types domain api diff_protocol io runner_protocol runner_runtime runner cli"; exit 0; fi
if [ "$1" = scripts/check-mooncakes-packages.cjs ]; then
  shift 2
  printf '%s\\n' "$@" > "$CHECKED"
  test "$FAIL_MODULE" != archive
  exit $?
fi
case "$1 $2" in
  *check-mooncakes-version.cjs" --detect-bump") echo publish=true ;;
  *check-mooncakes-version.cjs" --prepare-publish")
    if grep -qx "$MOONHUB_MODULE" "$UPLOADED"; then echo publish=false; else echo publish=true; fi ;;
  *check-mooncakes-skill-version.cjs" --detect-bump"|*check-mooncakes-skill-version.cjs" --check-registry") echo publish=true ;;
  *) exit 99 ;;
esac >> "$GITHUB_OUTPUT"
`, { mode: 0o755 });
    fs.writeFileSync(path.join(bin, 'moon'), `#!/bin/sh
set -eu
if [ "$1" = update ]; then exit 0; fi
test "$1" = -C && test "$3" = publish
test -z "\${MOONCAKES_CREDENTIALS+x}"
test "$(cat "$MOON_HOME/credentials.json")" = fixture-token
echo "$2" >> "$PUBLISHED"
test "$2" != "$FAIL_MODULE"
if [ "$2" = moonhub ]; then echo cli; else echo "\${2#moonhub_}"; fi >> "$UPLOADED"
`, { mode: 0o755 });
    fs.writeFileSync(path.join(bin, 'moonx'), `#!/bin/sh
set -eu
if [ "$2" = list ]; then echo '[]'; exit 0; fi
test "$4" = publish
test "$(cat "$MOON_HOME/credentials.json")" = fixture-token
echo skill >> "$PUBLISHED"
`, { mode: 0o755 });
    const published = path.join(fixture, 'published');
    const uploaded = path.join(fixture, 'uploaded');
    const checked = path.join(fixture, 'checked');
    fs.writeFileSync(published, '');
    fs.writeFileSync(uploaded, '');
    const run = (mode, fail = '') => spawnSync('bash', [path.join(root, 'deploy/mooncakes-release.sh'), mode, sha], {
      cwd: source, encoding: 'utf8', env: {
        ...process.env, PATH: `${bin}:${process.env.PATH}`, GITHUB_SHA: sha, GITHUB_WORKSPACE: source,
        RUNNER_TEMP: fixture, MOONCAKES_CREDENTIALS: 'fixture-token', PUBLISHED: published,
        UPLOADED: uploaded, CHECKED: checked, FAIL_MODULE: fail,
      },
    });
    const check = run('check');
    assert.equal(check.status, 0, check.stderr);
    assert.equal(fs.readFileSync(published, 'utf8'), '');
    assert.equal(fs.readFileSync(checked, 'utf8'), Object.values(moonhubModules).map(({ directory }) => directory).join('\n') + '\n');
    assert.notEqual(run('check', 'archive').status, 0);
    assert.notEqual(run('publish', 'moonhub_runner_protocol').status, 0);
    assert.equal(fs.readFileSync(published, 'utf8'), 'moonhub_shared_types\nmoonhub_domain\nmoonhub_api\nmoonhub_diff_protocol\nmoonhub_io\nmoonhub_runner_protocol\n');
    fs.writeFileSync(published, '');
    const retry = run('publish');
    assert.equal(retry.status, 0, retry.stdout + retry.stderr);
    assert.equal(fs.readFileSync(published, 'utf8'), 'moonhub_runner_protocol\nmoonhub_runner_runtime\nmoonhub_runner\nmoonhub\nskill\n');
    assert.ok(fs.readdirSync(fixture).every(name => !name.startsWith('mooncakes-release.')));
  } finally {
    fs.rmSync(fixture, { recursive: true, force: true });
  }
});

test('the production push comparison emits a publish decision from both manifests', () => {
  const fixture = fs.mkdtempSync(path.join(os.tmpdir(), 'moonhub-mooncakes-bump-'));
  try {
    const script = path.join(root, 'scripts/check-mooncakes-version.cjs');
    fs.mkdirSync(path.join(fixture, 'moonhub'));
    fs.writeFileSync(path.join(fixture, 'baseline'), moonManifest('0.1.2'));
    fs.writeFileSync(path.join(fixture, 'moonhub/moon.mod'), moonManifest('0.1.2'));
    for (const [version, expected] of [['0.1.2', 'false'], ['0.1.3', 'true'], ['0.1.1', null]]) {
      fs.writeFileSync(path.join(fixture, 'moonhub/moon.mod'), moonManifest(version));
      const output = path.join(fixture, 'output');
      fs.writeFileSync(output, '');
      const result = spawnSync(process.execPath, [script, '--detect-bump', 'baseline'], {
        cwd: fixture, env: { ...process.env, MOONHUB_MODULE: 'cli', GITHUB_OUTPUT: output }, encoding: 'utf8',
      });
      assert.equal(result.status === 0, expected !== null, result.stderr);
      assert.equal(fs.readFileSync(output, 'utf8'), expected === null ? '' : `publish=${expected}\n`);
    }
  } finally {
    fs.rmSync(fixture, { recursive: true, force: true });
  }
});

test('Mooncakes releases must exceed the global SemVer maximum, including yanked versions', async () => {
  const history = [
    { version: '2.0.0-rc.2' }, { version: '1.9.0' }, { version: '2.0.0-rc.10+build.1', yanked: true },
  ];
  const fetchHistory = async url => {
    assert.equal(url, `https://mooncakes.io/api/v0/manifest/${mooncakesModule}`);
    return Response.json({ module: mooncakesModule, versions: history });
  };
  for (const version of ['1.10.0', '2.0.0-rc.3', '2.0.0-rc.10+build.2']) {
    await assert.rejects(checkMooncakesVersion(moonManifest(version), fetchHistory), /must be newer than 2\.0\.0-rc\.10\+build\.1/);
  }
  for (const version of ['2.0.0-rc.10.1', '2.0.0-rc.next', '2.0.0', '3.0.0-alpha']) {
    const result = await checkMooncakesVersion(moonManifest(version), fetchHistory);
    assert.equal(result.publish, true);
    assert.match(result.message, /is newer than 2\.0\.0-rc\.10\+build\.1/);
  }
  history.push({ version: '2.0.0' });
  await assert.rejects(checkMooncakesVersion(moonManifest('2.0.0-rc.next'), fetchHistory), /must be newer than 2\.0\.0,/);
});

test('Mooncakes version checks fail closed when the manifest or registry history is invalid', async () => {
  const valid = moonManifest('0.10.0');
  const releases = [{ version: '0.9.0' }];
  const fetchHistory = async () => Response.json({ module: mooncakesModule, versions: releases });
  assert.match((await checkMooncakesVersion(valid, fetchHistory)).message, /0\.10\.0 is newer than 0\.9\.0/);
  await assert.rejects(checkMooncakesVersion(moonManifest('0.09.0'), fetchHistory), /Invalid SemVer version/);
  await assert.rejects(checkMooncakesVersion(moonManifest('0.10.0-rc.01'), fetchHistory), /Invalid SemVer version/);
  await assert.rejects(checkMooncakesVersion(valid + 'version = "0.11.0"\n', fetchHistory), /Expected one version field/);
  await assert.rejects(checkMooncakesVersion(valid.replace(mooncakesModule, 'other/moonhub'), fetchHistory), /Unexpected module name/);
  await assert.rejects(checkMooncakesVersion(valid, async () => { throw new Error('offline'); }), /offline/);
  for (const status of [404, 503]) {
    await assert.rejects(checkMooncakesVersion(valid, async () => new Response(null, { status })), new RegExp(`HTTP ${status}`));
  }
  await assert.rejects(checkMooncakesVersion(valid, async () => new Response('bad json')), SyntaxError);
  await assert.rejects(checkMooncakesVersion(valid, async () => Response.json({ module: mooncakesModule, versions: [] })), /Expected published version history/);
  releases.push({ version: 'broken' });
  await assert.rejects(checkMooncakesVersion(valid, fetchHistory), /Invalid SemVer version/);
});

test('the publisher accepts a matching package despite ZIP entry order differences', async () => {
  const fixture = fs.mkdtempSync(path.join(os.tmpdir(), 'moonhub-mooncakes-archive-'));
  try {
    const localDirectory = path.join(fixture, 'local');
    const publishedDirectory = path.join(fixture, 'published');
    const changedDirectory = path.join(fixture, 'changed');
    for (const directory of [localDirectory, publishedDirectory, changedDirectory]) {
      fs.mkdirSync(directory);
    }
    for (const [directory, files] of [
      [localDirectory, [['moon.mod', 'module'], ['a.txt', 'first'], ['z.txt', 'last']]],
      [publishedDirectory, [['moon.mod', 'module'], ['z.txt', 'last'], ['a.txt', 'first']]],
      [changedDirectory, [['moon.mod', 'module'], ['z.txt', 'modified'], ['a.txt', 'first']]],
    ]) {
      for (const [name, contents] of files) fs.writeFileSync(path.join(directory, name), contents);
    }
    const localArchive = path.join(fixture, 'local.zip');
    const publishedArchive = path.join(fixture, 'published.zip');
    const changedArchive = path.join(fixture, 'changed.zip');
    for (const [directory, archive, files] of [
      [localDirectory, localArchive, ['moon.mod', 'a.txt', 'z.txt']],
      [publishedDirectory, publishedArchive, ['moon.mod', 'z.txt', 'a.txt']],
      [changedDirectory, changedArchive, ['moon.mod', 'z.txt', 'a.txt']],
    ]) {
      execFileSync('python3', ['-m', 'zipfile', '-c', archive, ...files], { cwd: directory });
    }

    assert.notEqual(
      createHash('sha256').update(fs.readFileSync(localArchive)).digest('hex'),
      createHash('sha256').update(fs.readFileSync(publishedArchive)).digest('hex'),
    );
    assert.equal(archiveContentsMatch(localArchive, publishedArchive), true);
    assert.equal(archiveContentsMatch(localArchive, changedArchive), false);

    const publishedBytes = fs.readFileSync(publishedArchive);
    const checksum = createHash('sha256').update(publishedBytes).digest('hex');
    const fetchPackage = async url => {
      assert.equal(url, 'https://download.mooncakes.io/user/hackwaly/moonhub/0.1.2.zip');
      return new Response(publishedBytes);
    };
    assert.equal(
      await publishedPackageMatches('hackwaly/moonhub', '0.1.2', checksum, localArchive, fetchPackage),
      true,
    );
    await assert.rejects(
      publishedPackageMatches('hackwaly/moonhub', '0.1.2', 'b'.repeat(64), localArchive, fetchPackage),
      /does not match its registry checksum/,
    );
  } finally {
    fs.rmSync(fixture, { recursive: true, force: true });
  }
});

test('the publisher accepts an already uploaded version only if its package contents match', async () => {
  const version = '0.1.2';
  const checksum = 'a'.repeat(64);
  let exact = { module: mooncakesModule, version, metadata: { checksum } };
  const requested = [];
  const fetchHistory = async url => {
    requested.push(url);
    return Response.json(url.endsWith(`@${version}`) ? exact : {
      module: mooncakesModule, versions: [{ version: '0.1.3' }, { version }],
    });
  };
  const publishedPackageMatches = async (name, requestedVersion, registryChecksum) => {
    assert.equal(name, mooncakesModule);
    assert.equal(requestedVersion, version);
    return registryChecksum === exact.metadata.checksum && registryChecksum === checksum;
  };
  const result = await checkMooncakesVersion(moonManifest(version), fetchHistory, { publishedPackageMatches });
  assert.equal(result.publish, false);
  assert.match(result.message, /already published with matching package contents/);
  assert.deepEqual(requested, [
    `https://mooncakes.io/api/v0/manifest/${mooncakesModule}`,
    `https://mooncakes.io/api/v0/manifest/${mooncakesModule}@${version}`,
  ]);
  exact.metadata.checksum = 'b'.repeat(64);
  await assert.rejects(
    checkMooncakesVersion(moonManifest(version), fetchHistory, { publishedPackageMatches }),
    /different package contents/,
  );
  exact = { ...exact, version: '0.1.3' };
  await assert.rejects(checkMooncakesVersion(moonManifest(version), fetchHistory, { publishedPackageMatches }), /Expected Mooncakes metadata/);
  await assert.rejects(checkMooncakesVersion(moonManifest('0.1.1'), fetchHistory, { publishedPackageMatches }), /must be newer than 0\.1\.3/);
});

test('release and development CI share the browser checks on their calling commit', () => {
  assert.match(development, /uses: \.\/\.github\/workflows\/frontend-checks.yml\n    with:\n      repository-navigation-only: true/);
  assert.match(frontendWorkflow, /on:\n  workflow_call:/);
  assert.match(frontendWorkflow, /uses: \.\/\.github\/actions\/frontend-checks[\s\S]*repository-navigation-only:.*inputs\.repository-navigation-only/);
  assert.match(frontendAction, /default: 'false'[\s\S]*using: composite/);
  assert.match(frontendAction, /npm run build --prefix js[\s\S]*npm run check --prefix js[\s\S]*npm run test:browser/);
  assert.match(frontendAction, /name: Upload browser failure evidence\n\s*if: .*failure\(\)/);
  assert.doesNotMatch(frontendWorkflow, /^  (push|pull_request|workflow_dispatch):/m);
  assert.doesNotMatch(frontendWorkflow + frontendAction, /^\s+(ref|continue-on-error):/m);
  assert.doesNotMatch(frontendWorkflow + frontendAction, /secrets: inherit|id-token: write/);
});

test('runner publication uses AMI and numeric launch template releases independently of application deployment', () => {
  assert.match(releaseWorkflow, /on:\n  workflow_dispatch:\n/);
  assert.match(releaseWorkflow, /GITHUB_REPOSITORY.*moonbitlang\/moonhub.*GITHUB_REF.*refs\/heads\/development/);
  assert.match(releaseWorkflow, /needs: candidate\n    uses: \.\/\.github\/workflows\/ci.yml/);
  assert.match(releaseWorkflow, /needs: \[candidate, checks\][\s\S]*environment: production\n    permissions:\n      actions: read\n      contents: write\n      id-token: write/);
  assert.match(releaseWorkflow, /runner_release\.py find[\s\S]*runner_release\.py build[\s\S]*runner_release\.py publish[\s\S]*role-to-assume: \$\{\{ vars\.AWS_RUNNER_IMAGE_ROLE_ARN \}\}/);
  assert.match(releaseWorkflow, /REFRESH_RUNNER_IMAGES: \$\{\{ inputs\.refresh_runner_images \}\}[\s\S]*UPDATE_RUNNERS: \$\{\{ needs\.candidate\.outputs\.update-runners \}\}/);
  assert.match(releaseWorkflow, /name: Deploy and verify the release SHA[\s\S]*name: Require verified production health[\s\S]*name: Publish AMIs through launch template defaults/);
  assert.match(releaseWorkflow, /name: Publish AMIs through launch template defaults[\s\S]*runner_release\.py publish/);
  assert.doesNotMatch(releaseWorkflow, /(?:RELEASE_)?RUNNER_MANIFEST_SHA: \$\{\{ needs\.candidate\.outputs\.update-runners/);
  assert.match(releaseWorkflow, /runner-only release[\s\S]*github-release\.cjs begin[\s\S]*runner_release\.py publish/);
  assert.equal(deployDocument.mainSteps[0].inputs.timeoutSeconds, '7200');
  assert.match(releaseWorkflow, /mooncakes-release\.sh publish[\s\S]*steps\.release\.outputs\.refresh-only != 'true'[\s\S]*needs\.candidate\.outputs\.runner-only != 'true'/);
  assert.match(releaseWorkflow, /name: Reserve application release[\s\S]*name: Publish AMIs through launch template defaults[\s\S]*name: Publish runner-only GitHub Release[\s\S]*run: node scripts\/github-release\.cjs finish/);
  assert.match(releaseWorkflow, /update-runners: \$\{\{ steps\.baseline\.outputs\.update-runners \}\}/);
  assert.match(releaseWorkflow, /needs: candidate[\s\S]*update-runners: \$\{\{ needs\.candidate\.outputs\.update-runners == 'true' \}\}/);
  assert.match(releaseWorkflow, /update-windows-ami: \$\{\{ contains\(needs\.candidate\.outputs\.runner-platforms, 'windows'\) \}\}/);
  assert.match(releaseWorkflow, /update-linux-amis: \$\{\{ contains\(needs\.candidate\.outputs\.runner-platforms, 'linux'\) \}\}/);
  assert.match(releaseWorkflow, /AWS_RUNNER_IMAGE_ROLE_ARN[\s\S]*needs\.candidate\.outputs\.update-runners == 'true'/);
  assert.match(releaseWorkflow, /artifact-ids: \$\{\{ needs\.checks\.outputs\.windows-artifact \}\}[\s\S]*windows-vm-runner\.zip[\s\S]*runner_release\.py publish[\s\S]*name: Publish runner-only GitHub Release/);
  assert.match(releaseWorkflow, /name: Clean retained runner release resources[\s\S]*continue-on-error: true[\s\S]*runner_release_cleanup\.py[\s\S]*name: Report runner cleanup failure/);
  assert.match(ci, /name: tested-windows-vm-runner-\$\{\{ github\.run_attempt \}\}[\s\S]*?windows-vm-runner\.zip[\s\S]*windows-vm-runner\.sha256/);
  assert.match(ci, /windows-runner-bundle:[\s\S]*if: inputs\.update-windows-ami[\s\S]*tested-windows-vm-runner-\$\{\{ github\.run_attempt \}\}/);
  assert.match(ci, /inputs\.update-windows-ami && \(github\.event_name != 'pull_request'/);
  assert.equal((releaseWorkflow.match(/^    environment:/gm) || []).length, 1);
  assert.match(releaseWorkflow, /GH_TOKEN: \$\{\{ github\.token \}\}[\s\S]*REFRESH_RUNNER_IMAGES:[\s\S]*run: node scripts\/github-release\.cjs check/);
  assert.match(releaseWorkflow, /GH_TOKEN: \$\{\{ github\.token \}\}[\s\S]*run: node scripts\/github-release\.cjs finish/);
  assert.doesNotMatch(releaseWorkflow + ci, /compare\/|branches\/development/);
  assert.doesNotMatch(ci + development, /secrets\.(MOONCAKES_CREDENTIALS|RELEASE_APP_PRIVATE_KEY)|id-token: write/);
  assert.match(ci, /workflow_call:[\s\S]*jobs\.checks\.outputs\.image-artifact/);
  assert.match(ci, /linux-bundle-checksum:[\s\S]*linux-bundle-artifact:[\s\S]*sha256sum.*linux-runner-bundles\.tar\.gz[\s\S]*id: upload-linux-bundles[\s\S]*if: matrix\.check == 'docker-ssh' && inputs\.update-linux-amis/);
  assert.match(ci, /Build native Ubuntu runner bundles[\s\S]*package-linux-runner-release\.sh[\s\S]*linux-vm-ci\.sh[\s\S]*Package tested release images[\s\S]*images=\("moonhub:\$release" "moonhub-controller:\$release"\)[\s\S]*docker save/);
  assert.doesNotMatch(ci, /runner-images\.tar\.gz/);
  for (const platform of ['windows', 'macos']) {
    assert.ok(ci.includes(`name: ${platform}-vm-runner-\${{ github.sha }}\n          overwrite: true`));
  }
});

test('runner AMI builds follow shared and platform-specific inputs', () => {
  const runDiff = (...files) => runnerReleasePlatforms('a'.repeat(40), 'b'.repeat(40), (_, args) => {
    assert.deepEqual(args.slice(0, 4), ['diff', '--name-only', '--no-renames', '-z']);
    return files.join('\0');
  });
  for (const file of [
    'deploy/base.Dockerfile', 'deploy/runner_release.py', 'LICENSE', 'moon.work',
    'moonhub_runner/provider/client.mbt', 'moonhub_runner_runtime/runner/actions/runtime.mjs',
    'moonhub_runner_protocol/pipeline/protocol/types.mbt', 'moonhub_shared_types/types.mbt',
    'scripts/resolve-dependencies.cjs', '.github/workflows/ci.yml',
  ]) assert.deepEqual(runDiff(file), { linux: true, windows: true }, file);
  for (const file of [
    'deploy/build-production-images.sh',
    'deploy/package-linux-runner-release.sh', 'deploy/package-lock.json', '.dockerignore',
  ]) assert.deepEqual(runDiff(file), { linux: true, windows: false }, file);
  for (const file of ['deploy/production_runner_release.py', 'deploy/production-runner-state.cjs']) {
    assert.deepEqual(runDiff(file), { linux: true, windows: true }, file);
  }
  for (const file of ['deploy/windows/install-vm-image.ps1', 'deploy/windows/install-build-tools.ps1',
    'deploy/windows/build-tools.json', 'deploy/windows/runtime.json', 'scripts/build-windows-runner.ps1']) {
    assert.deepEqual(runDiff(file), { linux: false, windows: true }, file);
  }
  assert.deepEqual(runDiff('deploy/ubuntu/job-tools.sh'), { linux: true, windows: false });
  for (const file of [
    'moonhub_server/web/views/issues/issues.mbt', 'moonhub_server/database/schema.mbt', 'moonhub_domain/types.mbt',
    'moonhub_api/v1/types.mbt', 'moonhub_diff_protocol/types.mbt',
    'deploy/runner-releases.md', '.github/workflows/release.yml', 'README.md',
  ]) assert.deepEqual(runDiff(file), { linux: false, windows: false }, file);
  assert.equal(releaseRequiresApplicationDeployment('a'.repeat(40), 'b'.repeat(40), true, (_, args) => {
    assert.deepEqual(args.slice(0, 4), ['diff', '--name-only', '--no-renames', '-z']);
    return 'deploy/runner-releases.md';
  }), true);
  assert.equal(releaseRequiresApplicationDeployment('a'.repeat(40), 'b'.repeat(40), true, () => ''), false);
  assert.equal(releaseRequiresApplicationDeployment('a'.repeat(40), 'b'.repeat(40), true, () => 'moonhub_runner_runtime/runtime.mbt'), true);
  for (const file of [
    'deploy/runner_release.py',
    'deploy/production-runner-state.cjs', 'deploy/runner_release_cleanup.py',
  ]) {
    assert.equal(releaseRequiresApplicationDeployment('a'.repeat(40), 'b'.repeat(40), true, () => file), false, file);
  }
  for (const file of ['deploy/production_runner_release.py', 'deploy/production-runner-state.cjs']) {
    assert.deepEqual(runDiff(file), { linux: true, windows: true }, file);
  }
  assert.equal(releaseRequiresApplicationDeployment('a'.repeat(40), 'b'.repeat(40), false, () => assert.fail('did not inspect paths without runner changes')), true);
  assert.deepEqual(runDiff('deploy/ubuntu/ci-host.sh', 'deploy/windows/ci-host.ps1'), { linux: true, windows: true });
  assert.deepEqual(runDiff(), { linux: false, windows: false });
});

test('release drafts prevent competing publication and retries preserve exact release identity', () => {
  const baseline = 'a'.repeat(40);
  const sha = 'b'.repeat(40);
  const tag = `moonhub-release-${sha}`;
  const fixture = fs.mkdtempSync(path.join(os.tmpdir(), 'moonhub-release-state-'));
  try {
    const output = path.join(fixture, 'output');
    const releases = [];
    const tags = new Map();
    const writes = [];
    let review = true;
    let approved = false;
    let immutable = true;
    let oldWorkflow = 'disabled_manually';
    let oldRunStatus = 'completed';
    let movedTag;
    const policies = [{ name: 'development', type: 'branch' }];
    const run = (mode, overrides = {}) => release(mode, {
      env: { GITHUB_REPOSITORY: 'moonbitlang/moonhub', GITHUB_REF: 'refs/heads/development',
        GITHUB_EVENT_NAME: 'workflow_dispatch', GITHUB_SHA: sha, GITHUB_OUTPUT: output, GITHUB_RUN_ID: '123',
        GITHUB_SERVER_URL: 'https://github.com',
        RELEASE_BASELINE_SHA: baseline, EXPECTED_BASELINE: baseline, ...overrides },
      git: (command, args) => {
        if (args[0] === 'diff') return overrides.CHANGED_FILES || '';
        assert.deepEqual([command, ...args], ['git', 'merge-base', '--is-ancestor', overrides.EXPECTED_BASELINE || baseline, overrides.GITHUB_SHA || sha]);
      },
      log: () => {},
      api: (endpoint, { method = 'GET', body } = {}) => {
        if (method !== 'GET') writes.push(method);
        if (endpoint.endsWith('/environments/production')) return {
          id: 7,
          can_admins_bypass: false,
          deployment_branch_policy: { protected_branches: false, custom_branch_policies: true },
          protection_rules: review ? [{ type: 'required_reviewers', prevent_self_review: false, reviewers: [{}] }] : [],
        };
        if (endpoint.endsWith('/deployment-branch-policies')) return [{ branch_policies: policies }];
        if (endpoint.endsWith('/actions/workflows')) return [{ workflows: [
          { id: 9, path: '.github/workflows/production-deploy.yml', state: oldWorkflow },
        ] }];
        if (endpoint.endsWith('/actions/workflows/9/runs')) return [
          { workflow_runs: [{ id: 789, status: 'completed' }] },
          { workflow_runs: [{ id: 456, status: oldRunStatus }] },
        ];
        if (endpoint.endsWith('/actions/runs/123/approvals')) return [
          { state: 'approved', environments: [{ id: approved ? 7 : 8 }] },
        ];
        if (endpoint.endsWith('/actions/runs/123')) return {
          status: 'completed', conclusion: 'success', event: 'workflow_dispatch',
          head_branch: 'development', head_sha: sha,
        };
        if (endpoint.endsWith('/releases') && method === 'GET') return [releases];
        if (endpoint.endsWith('/releases') && method === 'POST') {
          releases.push({ ...body, id: 1 });
          return releases[0];
        }
        if (endpoint.endsWith('/releases/1') && method === 'PATCH') {
          Object.assign(releases[0], body, { immutable, published_at: '2026-12-13T00:00:00Z' });
          if (movedTag) tags.set(tag, movedTag);
          return releases[0];
        }
        if (endpoint.includes('/git/matching-refs/tags/')) return Array.from(tags.keys(), name => ({ ref: `refs/tags/${name}` }));
        if (endpoint.includes('/git/ref/tags/')) {
          return { object: { type: 'commit', sha: tags.get(endpoint.split('/').at(-1)) } };
        }
        if (endpoint.endsWith('/git/refs') && method === 'POST') {
          tags.set(body.ref.split('/').at(-1), body.sha);
          return body;
        }
        assert.fail(`Unexpected request ${method} ${endpoint}`);
      },
    });
    run('package-baseline', { GITHUB_EVENT_NAME: 'pull_request', GITHUB_BASE_REF: 'development' });
    assert.equal(fs.readFileSync(output, 'utf8'), `sha=${baseline}\n`);
    fs.writeFileSync(output, '');
    run('baseline');
    assert.equal(fs.readFileSync(output, 'utf8'), `sha=${baseline}\nupdate-runners=false\nrunner-platforms=\nrunner-only=false\n`);
    fs.writeFileSync(output, '');
    run('baseline', { CHANGED_FILES: 'moonhub_server/web/views/issues/issues.mbt' });
    assert.equal(fs.readFileSync(output, 'utf8'), `sha=${baseline}\nupdate-runners=false\nrunner-platforms=\nrunner-only=false\n`);
    fs.writeFileSync(output, '');
    run('baseline', { CHANGED_FILES: 'moonhub_runner/provider/client.mbt' });
    assert.equal(fs.readFileSync(output, 'utf8'), `sha=${baseline}\nupdate-runners=true\nrunner-platforms=linux,windows\nrunner-only=false\n`);
    fs.writeFileSync(output, '');
    run('baseline', { CHANGED_FILES: 'deploy/ubuntu/ci-host.sh' });
    assert.equal(fs.readFileSync(output, 'utf8'), `sha=${baseline}\nupdate-runners=true\nrunner-platforms=linux\nrunner-only=true\n`);
    fs.writeFileSync(output, '');
    run('baseline', { CHANGED_FILES: 'moonhub_runner/provider/asg.mbt' });
    assert.equal(fs.readFileSync(output, 'utf8'), `sha=${baseline}\nupdate-runners=true\nrunner-platforms=linux,windows\nrunner-only=false\n`);
    fs.writeFileSync(output, '');
    run('baseline', { REFRESH_RUNNER_IMAGES: 'true', CHANGED_FILES: 'moonhub_server/web/views/issues/issues.mbt' });
    assert.equal(fs.readFileSync(output, 'utf8'), `sha=${baseline}\nupdate-runners=true\nrunner-platforms=linux,windows\nrunner-only=false\n`);
    fs.writeFileSync(output, '');
    run('baseline', { GITHUB_SHA: baseline });
    assert.equal(fs.readFileSync(output, 'utf8'), `sha=${baseline}\nupdate-runners=false\nrunner-platforms=\nrunner-only=false\n`);
    assert.throws(() => run('baseline', { REFRESH_RUNNER_IMAGES: 'maybe' }), /Invalid runner image refresh input/);
    fs.writeFileSync(output, '');
    run('baseline', { SKIP_RUNNER_IMAGES: 'true', CHANGED_FILES: 'moonhub_runner/provider/client.mbt' });
    assert.equal(fs.readFileSync(output, 'utf8'), `sha=${baseline}\nupdate-runners=false\nrunner-platforms=\nrunner-only=false\n`);
    assert.throws(() => run('baseline', { SKIP_RUNNER_IMAGES: 'true', REFRESH_RUNNER_IMAGES: 'true' }), /Choose either skip or refresh/);
    review = false;
    assert.throws(() => run('baseline'), /disable prevent-self-review/);
    review = true;
    approved = true;
    assert.throws(() => run('begin', { GITHUB_REF: 'refs/heads/topic' }));
    assert.throws(() => run('begin', { EXPECTED_BASELINE: 'd'.repeat(40) }), /baseline changed/);
    policies.push({ name: 'production', type: 'branch' });
    assert.throws(() => run('baseline'), /allow only the development branch/);
    policies.pop();
    oldWorkflow = 'active';
    assert.throws(() => run('baseline'), /Disable the former Production deployment workflow/);
    oldWorkflow = 'disabled_manually';
    approved = false;
    assert.throws(() => run('check'), /recorded approval/);
    assert.throws(() => run('begin'), /recorded approval/);
    approved = true;
    for (const status of ['queued', 'in_progress', 'waiting']) {
      oldRunStatus = status;
      assert.throws(() => run('baseline'), /Wait for the former Production deployment run 456/);
      assert.throws(() => run('begin'), /Wait for the former Production deployment run 456/);
    }
    oldRunStatus = 'completed';
    run('check');
    // An AMI build or drain failure after the read-only check lets a newer SHA proceed.
    run('check', { GITHUB_SHA: 'c'.repeat(40) });
    assert.throws(() => run('finish'), /Missing release draft/);
    assert.deepEqual(writes, []);
    run('begin');
    run('check');
    run('begin');
    assert.deepEqual(writes, ['POST']);
    assert.ok(releases[0].draft);
    assert.match(releases[0].body, /actions\/runs\/123/);
    assert.equal(tags.size, 0);
    for (const mode of ['check', 'begin']) {
      assert.throws(() => run(mode, { GITHUB_SHA: 'c'.repeat(40) }), /Pending release .* is not tied to a completed failed development Release run/);
    }
    tags.set(tag, baseline);
    assert.throws(() => run('finish'), /different commit/);
    assert.ok(releases[0].draft);
    tags.delete(tag);
    immutable = false;
    assert.throws(() => run('finish'), /is mutable/);
    assert.throws(() => run('begin'), /is mutable/);
    assert.throws(() => run('baseline'), /is mutable/);
    releases[0].draft = true;
    immutable = true;
    movedTag = baseline;
    assert.throws(() => run('finish'), /release tag points to a different commit/);
    assert.throws(() => run('baseline'), /release tag points to a different commit/);
    releases[0].draft = true;
    tags.set(tag, sha);
    movedTag = undefined;
    run('finish');
    assert.equal(tags.get(tag), sha);
    assert.equal(releases[0].draft, false);
    fs.writeFileSync(output, '');
    run('check', { REFRESH_RUNNER_IMAGES: 'true', UPDATE_RUNNERS: 'true', EXPECTED_BASELINE: sha });
    assert.equal(fs.readFileSync(output, 'utf8'), 'refresh-only=true\n');
    run('begin', { REFRESH_RUNNER_IMAGES: 'true', UPDATE_RUNNERS: 'true', EXPECTED_BASELINE: sha });
    assert.equal(fs.readFileSync(output, 'utf8'), 'refresh-only=true\n');
    assert.deepEqual(writes, ['POST', 'POST', 'PATCH', 'PATCH', 'PATCH']);
    assert.throws(() => run('check', { REFRESH_RUNNER_IMAGES: 'true', UPDATE_RUNNERS: 'false', EXPECTED_BASELINE: sha }), /must run runner release CI/);
    fs.writeFileSync(output, '');
    run('check');
    assert.throws(() => run('begin'), /published after eligibility was checked/);
    assert.deepEqual(writes, ['POST', 'POST', 'PATCH', 'PATCH', 'PATCH']);
    assert.match(fs.readFileSync(output, 'utf8'), /completed=true/);
  } finally {
    fs.rmSync(fixture, { recursive: true, force: true });
  }
});

for (const failedStep of ['Build and cold-test runner AMIs', 'Publish Mooncakes modules and skill']) {
test('release can resume an untagged draft after verified deployment and ' + failedStep + ' failure', () => {
  const baseline = 'a'.repeat(40);
  const failedCandidate = 'b'.repeat(40);
  const candidate = 'c'.repeat(40);
  const failedTag = `moonhub-release-${failedCandidate}`;
  const tag = `moonhub-release-${candidate}`;
  const fixture = fs.mkdtempSync(path.join(os.tmpdir(), 'moonhub-release-recovery-'));
  try {
    const output = path.join(fixture, 'output');
    fs.writeFileSync(output, '');
    const releases = [
      { id: 1, tag_name: `moonhub-release-${baseline}`, target_commitish: baseline,
        draft: false, prerelease: false, published_at: '2026-12-24T20:16:20Z', immutable: true },
      { id: 2, tag_name: failedTag, target_commitish: failedCandidate, draft: true,
        body: 'Production release pending for prior candidate.\n\nRelease workflow: https://github.com/moonbitlang/moonhub/actions/runs/456',
        assets: [] },
    ];
    const tags = new Map([[`moonhub-release-${baseline}`, baseline]]);
    const writes = [];
    let sourceWorkflow = '.github/workflows/release.yml';
    let sourceHealth = 'success';
    let sourceStatus = 'completed';
    const run = (mode, { deferRecovery, ...extra } = {}) => release(mode, {
      deferRecovery,
      env: { GITHUB_REPOSITORY: 'moonbitlang/moonhub', GITHUB_REF: 'refs/heads/development',
        GITHUB_EVENT_NAME: 'workflow_dispatch', GITHUB_SHA: candidate, GITHUB_OUTPUT: output,
        GITHUB_RUN_ID: '789', GITHUB_SERVER_URL: 'https://github.com', RELEASE_BASELINE_SHA: baseline,
        EXPECTED_BASELINE: baseline, ...extra },
      git: (command, args) => {
        assert.equal(command, 'git');
        if (args[0] === 'merge-base') {
          assert.equal(args[1], '--is-ancestor');
          assert.ok([baseline, failedCandidate].includes(args[2]));
          assert.equal(args[3], candidate);
          return '';
        }
        assert.fail(`Unexpected git operation ${args.join(' ')}`);
      },
      log: () => {},
      api: (endpoint, { method = 'GET', body } = {}) => {
        if (method !== 'GET') writes.push({ endpoint, method, body });
        if (endpoint.endsWith('/environments/production')) return {
          id: 7,
          can_admins_bypass: false,
          deployment_branch_policy: { protected_branches: false, custom_branch_policies: true },
          protection_rules: [{ type: 'required_reviewers', prevent_self_review: false, reviewers: [{}] }],
        };
        if (endpoint.endsWith('/deployment-branch-policies')) return [{ branch_policies: [{ name: 'development', type: 'branch' }] }];
        if (endpoint.endsWith('/actions/workflows')) return [{ workflows: [] }];
        if (endpoint.endsWith('/actions/runs/789/approvals')) return [{ state: 'approved', environments: [{ id: 7 }] }];
        if (endpoint.endsWith('/actions/runs/456') || endpoint.endsWith('/actions/runs/456/attempts/2')) return {
          status: endpoint.endsWith('/attempts/2') ? 'completed' : sourceStatus,
          conclusion: 'failure', event: 'workflow_dispatch',
          head_branch: 'development', head_sha: failedCandidate, path: sourceWorkflow, run_attempt: 2,
        };
        if (endpoint.endsWith('/actions/runs/456/attempts/2/jobs')) return [{ jobs: [{ name: 'Publish to production', conclusion: 'failure', steps: [
          { name: 'Deploy and verify the release SHA', conclusion: 'success' },
          { name: 'Require verified production health', conclusion: sourceHealth },
          { name: 'Reserve application release', conclusion: 'success' },
          { name: failedStep, conclusion: 'failure' },
          { name: 'Publish GitHub Release', conclusion: 'skipped' },
        ] }] }];
        if (endpoint.endsWith('/releases') && method === 'GET') return [releases];
        if (endpoint.endsWith('/releases/2') && method === 'PATCH') {
          Object.assign(releases[1], body);
          if (!body.tag_name) releases[1].tag_name = 'untagged-placeholder';
          return releases[1];
        }
        if (endpoint.endsWith('/releases/1')) return releases[0];
        if (endpoint.includes('/git/matching-refs/tags/')) {
          const requestedTag = endpoint.split('/').at(-1);
          return tags.has(requestedTag) ? [{ ref: `refs/tags/${requestedTag}` }] : [];
        }
        if (endpoint.includes('/git/ref/tags/')) {
          return { object: { type: 'commit', sha: tags.get(endpoint.split('/').at(-1)) } };
        }
        assert.fail(`Unexpected request ${method} ${endpoint}`);
      },
    });

    sourceWorkflow = '.github/workflows/other.yml';
    assert.throws(() => run('check'), /not tied to a completed failed development Release run/);
    sourceWorkflow = '.github/workflows/release.yml';
    sourceHealth = 'failure';
    assert.throws(() => run('check'), /after verified deployment/);
    sourceHealth = 'success';
    assert.throws(() => run('check', { RUNNER_ONLY: 'true' }), /pending application release/);
    tags.set(tag, baseline);
    assert.throws(() => run('check'), /release tag points to a different commit/);
    tags.delete(tag);
    run('check');
    assert.deepEqual(writes, []);
    run('begin', { deferRecovery: true });
    assert.equal(writes.length, 1);
    assert.equal(writes[0].body.tag_name, failedTag);
    assert.equal(writes[0].body.target_commitish, failedCandidate);
    assert.equal(releases[1].tag_name, failedTag);
    assert.equal(releases[1].target_commitish, failedCandidate);
    assert.match(releases[1].body, /^Recovery source attempt: 2$/m);
    const pinnedBody = releases[1].body;
    releases[1].body += 'Recovery source attempt: 3\n';
    assert.throws(() => run('check'), /invalid recovery attempt/);
    releases[1].body = pinnedBody;
    sourceStatus = 'queued';
    run('check');
    run('begin', { deferRecovery: true });
    assert.equal(writes.length, 1);
    run('begin');
    assert.equal(releases[1].tag_name, tag);
    assert.equal(releases[1].target_commitish, candidate);
    assert.match(releases[1].body, failedStep.startsWith('Build')
      ? /Resumed after runner AMI cold-test failure/ : /Resumed after Mooncakes publication failure/);
    assert.deepEqual(writes.map(({ method, endpoint }) => [method, endpoint]), [
      ['PATCH', 'repos/moonbitlang/moonhub/releases/2'],
      ['PATCH', 'repos/moonbitlang/moonhub/releases/2'],
    ]);
  } finally {
    fs.rmSync(fixture, { recursive: true, force: true });
  }
});
}

test('release publishing requires the tested checkout and uses one immutable tag per attempt', () => {
  const fixture = fs.mkdtempSync(path.join(os.tmpdir(), 'moonhub-ecr-publish-'));
  const log = path.join(fixture, 'docker.log');
  try {
    fs.writeFileSync(path.join(fixture, 'git'), '#!/bin/sh\nprintf "%s\\n" "$CHECKED_OUT_SHA"\n', { mode: 0o755 });
    fs.writeFileSync(path.join(fixture, 'aws'), `#!/bin/sh
case "$2" in
  describe-repositories) printf '%s\n' "$IMMUTABLE_REPOS" ;;
  get-login-password) printf '%s\n' fixture-password ;;
  *) exit 1 ;;
esac
`, { mode: 0o755 });
    fs.writeFileSync(path.join(fixture, 'docker'), `#!/bin/sh
printf '%s\n' "$*" >> "$TEST_LOG"
case "$1" in
  image) printf 'linux/amd64 %s\n' "$BUILT_SHA" ;;
  login) read -r password && [ "$password" = fixture-password ] ;;
esac
`, { mode: 0o755 });
    const sha = 'a'.repeat(40);
    const prefix = '123456789012.dkr.ecr.us-west-2.amazonaws.com/moonhub-release';
    const publish = (extra = {}) => {
      fs.writeFileSync(log, '');
      return spawnSync('bash', ['deploy/publish-release-images.sh'], { cwd: root, encoding: 'utf8', env: {
        ...process.env, PATH: `${fixture}:${process.env.PATH}`, TEST_LOG: log, RELEASE_ECR_PREFIX: prefix,
        GITHUB_SHA: sha, CHECKED_OUT_SHA: sha, BUILT_SHA: sha, GITHUB_RUN_ID: '123', GITHUB_RUN_ATTEMPT: '2', IMMUTABLE_REPOS: '2', ...extra,
      } });
    };
    for (const extra of [{ CHECKED_OUT_SHA: 'wrong' }, { BUILT_SHA: 'wrong' }, { RELEASE_ECR_PREFIX: 'other-registry.invalid' },
      { GITHUB_RUN_ATTEMPT: 'bad' }, { IMMUTABLE_REPOS: '1' }]) {
      const rejected = publish(extra);
      assert.notEqual(rejected.status, 0, JSON.stringify(extra));
      assert.doesNotMatch(fs.readFileSync(log, 'utf8'), /(?:login|push) /);
    }
    const result = publish();
    assert.equal(result.status, 0, result.stderr);
    const commands = fs.readFileSync(log, 'utf8').trimEnd().split('\n');
    assert.equal(commands.filter(line => line.startsWith('image inspect ')).length, 2);
    assert.deepEqual(commands.filter(line => line.startsWith('push ')), ['web', 'controller']
      .map(role => `push ${prefix}/${role}:${sha}-123-2`));
  } finally {
    fs.rmSync(fixture, { recursive: true, force: true });
  }
});

test('CI pin readers accept archived prereleases and reject unpinned versions', () => {
  const workflows = [ci, frontendAction];
  const readers = workflows.map(workflow => {
    const read = workflow.match(/- name: Read production MoonBit version[\s\S]*?node <<'NODE'\n([\s\S]*?)^ +NODE$/m)?.[1];
    assert.ok(read);
    return read;
  });
  const windows = fs.readFileSync(path.join(root, 'scripts/windows-moonbit-runtime-smoke.cjs'), 'utf8');
  const windowsRead = windows.match(/const version = [\s\S]*?(?=const script =)/)?.[0];
  assert.ok(windowsRead);
  for (const pin of ['0.10.21+06da1ed44', '0.10.21+06da1ed44-nightly', '1.0.0-rc1+3c0520448', '1.0.0-rc2+ca74ebe6d', '1.0.0-rc3+c5cfbd2c0', '1.0.0-rc.1+testpin']) {
    const dockerfile = `ARG MOONBIT_VERSION=${pin}\n`;
    for (const read of readers) {
      let written;
      vm.runInNewContext(read, {
        process: { env: { GITHUB_ENV: 'env-file' } },
        require: name => name === 'node:fs' ? {
          readFileSync: () => dockerfile,
          appendFileSync: (file, value) => { assert.equal(file, 'env-file'); written = value; },
        } : require(name),
      });
      assert.equal(written, `MOONBIT_VERSION=${pin}\n`);
    }
    assert.equal(vm.runInNewContext(windowsRead + '\nversion', {
      fs: { readFileSync: () => dockerfile }, assert,
    }), pin);
  }
  for (const pin of ['latest', 'nightly', 'pre-release', '1.0.0-rc1', '1.0.0-rc1+', '1.0.0-rc2', '1.0.0-rc2+', '1.0.0-rc3', '1.0.0-rc3+']) {
    for (const read of readers) {
      assert.throws(() => vm.runInNewContext(read, {
        require: name => name === 'node:fs' ? { readFileSync: () => `ARG MOONBIT_VERSION=${pin}\n` } : require(name),
      }), /Expected one exact production MoonBit pin/);
    }
    assert.throws(() => vm.runInNewContext(windowsRead, {
      fs: { readFileSync: () => `ARG MOONBIT_VERSION=${pin}\n` }, assert,
    }), /Missing production MoonBit pin/);
  }
});

test('compiler verification rejects a successful install of the wrong version', () => {
  const pin = fs.readFileSync(path.join(root, 'deploy/base.Dockerfile'), 'utf8').match(/^ARG MOONBIT_VERSION=(.+)$/m)[1];
  for (const workflow of [ci, frontendAction]) {
    const verify = workflow.match(/- name: Verify MoonBit version[\s\S]*?node <<'NODE'\n([\s\S]*?)^ +NODE$/m)?.[1];
    assert.ok(verify);
    for (const actual of [`v${pin} (date)\n`, 'v0.0.0+wrong (date)\n', 'stable\n', '']) {
      const run = () => vm.runInNewContext(verify, {
        process: { env: { MOONBIT_VERSION: pin } },
        require: name => name === 'node:child_process' ? { execFileSync: () => actual } : require(name),
      });
      if (actual.startsWith(`v${pin} `)) run();
      else assert.throws(run);
    }
  }
});

test('development PR cancellation and production serialization have independent scopes', () => {
  assert.match(development, /pull_request:\n    branches: \[development\]/);
  assert.match(development, /name: Development required/);
  const linux = development.match(/^  linux:\n([\s\S]*?)(?=^  [a-z-]+:)/m)?.[1];
  assert.ok(linux);
  assert.match(linux, /name: Development Linux tests[\s\S]*timeout-minutes: 60/);
  assert.match(development, /group: development-ci-\$\{\{ github.event.pull_request.number \}\}\n  cancel-in-progress: true/);
  assert.doesNotMatch(development, /^    paths/mi, 'required development check must always run');
  assert.doesNotMatch(development, /id-token: write|uses: .*deploy\.yml/);
  assert.match(releaseWorkflow, /group: moonhub-release\n  cancel-in-progress: false/);
  assert.match(releaseWorkflow, /environment: production/);
});

test('Development required accepts only checks selected by the successful change detector', () => {
  const gate = development.match(/      - name: Require all development checks to succeed[\s\S]*?        run: \|\n((?:          .+\n)+)/)?.[1];
  assert.ok(gate);
  const areas = ['linux', 'postgres', 'frontend', 'mooncakes', 'windows'];
  const jobs = [
    { id: 'linux', area: 'linux', resultVar: 'LINUX_RESULT' },
    { id: 'linux-runner-bundle', area: 'linux', resultVar: 'LINUX_RUNNER_BUNDLE_RESULT' },
    { id: 'linux-runner', area: 'linux', resultVar: 'LINUX_RUNNER_RESULT' },
    { id: 'linux-server', area: 'linux', resultVar: 'LINUX_SERVER_RESULT' },
    { id: 'postgres', area: 'postgres', resultVar: 'POSTGRES_RESULT' },
    { id: 'frontend', area: 'frontend', resultVar: 'FRONTEND_RESULT' },
    { id: 'mooncakes', area: 'mooncakes', resultVar: 'MOONCAKES_RESULT' },
    { id: 'windows', area: 'windows', resultVar: 'WINDOWS_RESULT' },
  ];
  assert.ok(development.includes('needs: [changes, ' + jobs.map(job => job.id).join(', ') + ']'));
  const defaults = { CHANGES_RESULT: 'success' };
  for (const area of areas) {
    const name = area.toUpperCase();
    defaults[name + '_ENABLED'] = 'false';
    assert.ok(development.includes(area + ': ${{ steps.changes.outputs.' + area + ' }}'));
    assert.ok(development.includes(name + '_ENABLED: ${{ needs.changes.outputs.' + area + ' }}'));
  }
  for (const job of jobs) {
    defaults[job.resultVar] = 'skipped';
    assert.ok(development.includes(job.resultVar + ': ${{ needs.' + job.id + '.result }}'));
  }
  const passes = overrides => spawnSync('bash', ['-e', '-c', gate], {
    env: { ...process.env, ...defaults, ...overrides },
  }).status === 0;
  assert.ok(passes({}));
  assert.ok(!passes({ CHANGES_RESULT: 'failure' }));
  for (const job of jobs) {
    const enabledVar = job.area.toUpperCase() + '_ENABLED';
    const siblings = jobs.filter(other => other.area === job.area && other.id !== job.id);
    for (const enabled of ['true', 'false', '']) {
      for (const result of results) {
        const siblingState = Object.fromEntries(
          siblings.map(other => [other.resultVar, enabled === 'true' ? 'success' : 'skipped']),
        );
        const expected = enabled === 'true' ? result === 'success' : enabled === 'false' && result === 'skipped';
        assert.equal(passes({ ...siblingState, [enabledVar]: enabled, [job.resultVar]: result }),
          expected, [job.id, enabled, result].join(' '));
      }
    }
  }
});

test('development and release CI run the same pinned Windows CLI checks', () => {
  const pr = development.match(/^  windows:\n([\s\S]+?)(?=^  required:)/m)?.[1];
  const release = ci.match(/^  checks:\n([\s\S]+?)(?=^  windows-runner-bundle:)/m)?.[1];
  assert.match(pr, /needs: changes\s+if: needs\.changes\.outputs\.windows == 'true'/);
  assert.match(pr, /runs-on: windows-2025/);
  assert.match(pr, /shell: pwsh\s+run: \.\/scripts\/test-windows-cli\.ps1/);
  assert.match(release, /check: windows-runner\s+name: Windows runner\s+os: windows-2025/);
  assert.match(release, /name: Test Windows CLI\s+if: matrix\.check == 'windows-runner'\s+shell: pwsh\s+run: \.\/scripts\/test-windows-cli\.ps1\s+- name: Build Windows worker and task runtime\s+if: matrix\.check == 'windows-runner'\s+shell: pwsh\s+run: \.\/scripts\/build-windows-runner\.ps1/);
  assert.doesNotMatch(pr + release, /continue-on-error:/);
  const script = fs.readFileSync(path.join(root, 'scripts/test-windows-cli.ps1'), 'utf8');
  assert.match(script, /deploy\/base\.Dockerfile[\s\S]*MOONBIT_INSTALL_VERSION = \$pin[\s\S]*moonc -v[\s\S]*-ne "v\$pin"/);
  assert.match(script, /foreach \(\$target in 'native', 'wasm'\)/);
  const lines = script.split(/\r?\n/).map(line => line.trim());
  for (const command of [
    'moon -C moonhub build --target $target --strip --deny-warn cmd/moonhub',
    'moon -C moonhub test --target $target --strip --deny-warn cli',
    'node scripts/cli-wasm-smoke.cjs', 'node scripts/cli-wasm-smoke.cjs --native',
  ]) {
    const index = lines.indexOf(command);
    assert.ok(index >= 0, command);
    assert.match(lines[index + 1], /if \(\$LASTEXITCODE -ne 0\) \{ throw/);
  }
});

test('Wasm CI selects only packages that declare Wasm support', () => {
  const wasmStep = development.match(/      - name: Test Wasm CLI\n        run: \|\n((?:          .+\n)+)/)?.[1];
  assert.ok(wasmStep);
  assert.match(wasmStep, /moon -C moonhub test --target wasm --strip --deny-warn -p hackwaly\/moonhub\/cli\n/);
  assert.match(wasmStep, /moon -C moonhub_runner_protocol test --target wasm --strip --deny-warn pipeline\/environment/);
  assert.doesNotMatch(wasmStep, /pipeline\/actions|pipeline\/protocol/);
});

test('Shared domain and protocol suites run on all four backends', () => {
  const sharedStep = development.match(/      - name: Test Shared across targets\n        run: \|\n((?:          .+\n)+)/)?.[1];
  assert.ok(sharedStep);
  for (const target of ['native', 'wasm', 'wasm-gc', 'js']) {
    for (const name of ['moonhub_shared_types', 'moonhub_domain', 'moonhub_api', 'moonhub_diff_protocol']) {
      const selector = name === 'moonhub_api' ? ' -p hackwaly/moonhub_api/v1' : '';
      assert.ok(sharedStep.includes(`moon -C ${name} test --target ${target} --strip --deny-warn${selector}`), target);
    }
  }
});

test('runner action dependencies are installed before runtime and server pipeline tests', () => {
  const command = 'npm ci --prefix moonhub_runner_runtime/runner/actions --ignore-scripts --no-audit --no-fund';
  const linuxRunner = development.match(/^  linux-runner:\n([\s\S]*?)(?=^  linux-server:)/m)?.[1];
  const linuxServer = development.match(/^  linux-server:\n([\s\S]*?)(?=^  postgres:)/m)?.[1];
  assert.ok(linuxRunner && linuxServer);
  for (const [job, consumer] of [
    [linuxRunner, '      - name: Test VM runner lifecycle'],
    [linuxServer, '      - name: Test native Server suite'],
  ]) {
    const install = job.indexOf('      - name: Install action runtime test dependencies');
    const tests = job.indexOf(consumer);
    assert.ok(install >= 0 && install < tests, consumer);
    assert.equal(job.split(command).length - 1, 1, consumer);
  }
});

test('native CLI CI tests only native packages in each module', () => {
  const nativeStep = development.match(/      - name: Test native CLI workflow\n(?:        if: .+\n)?        run: \|\n((?:          .+\n)+)/)?.[1];
  assert.ok(nativeStep);
  assert.match(nativeStep, /moon -C moonhub test --target native --strip --deny-warn -p hackwaly\/moonhub\/cli\n/);
  assert.match(nativeStep, /node scripts\/cli-smoke\.cjs --repository-only/);
  assert.doesNotMatch(nativeStep, /-p hackwaly\/moonhub(?:_server)?\n/);
});

test('Development Linux runs the complete native Server graph across shards with the release smoke enabled', () => {
  const linux = development.match(/^  linux:\n([\s\S]*?)(?=^  linux-runner-bundle:)/m)?.[1];
  const linuxRunnerBundle = development.match(/^  linux-runner-bundle:\n([\s\S]*?)(?=^  linux-runner:)/m)?.[1];
  const linuxRunner = development.match(/^  linux-runner:\n([\s\S]*?)(?=^  linux-server:)/m)?.[1];
  const linuxServer = development.match(/^  linux-server:\n([\s\S]*?)(?=^  postgres:)/m)?.[1];
  assert.ok(linux && linuxRunnerBundle && linuxRunner && linuxServer);
  for (const job of [linux, linuxRunnerBundle, linuxRunner, linuxServer]) {
    assert.match(job, /needs: changes\s+if: needs\.changes\.outputs\.linux == 'true'/);
  }
  assert.ok(linux.includes('moonhub_io test --target native --strip --deny-warn filelock'));
  assert.ok(linux.includes('scripts/github-ci-test.cjs'));
  assert.ok(linuxRunnerBundle.includes('deploy/package-linux-runner-release.sh'));
  assert.ok(linuxRunnerBundle.includes('scripts/linux-vm-ci.sh'));
  assert.doesNotMatch(linuxRunnerBundle, /Install and verify pinned MoonBit|Resolve MoonBit dependencies/);
  assert.match(linuxRunnerBundle, /docker pull busybox:1\.37[\s\S]*docker pull postgres:16-bookworm[\s\S]*package-linux-runner-release\.sh[\s\S]*wait "\$busybox_pull_pid"\s+wait "\$postgres_pull_pid"[\s\S]*linux-vm-ci\.sh/);
  for (const command of ['runner --filter \'implicit checkout*\'', 'runner/actions/dependencies.test.mjs']) {
    assert.ok(linuxRunner.includes(command), command);
  }
  assert.match(linuxServer, /fail-fast: false\s+matrix:\s+shard: \[1, 2, 3, 4\]/);
  assert.equal(linuxServer.match(/node scripts\/test-module\.cjs moonhub_server --shard \$\{\{ matrix\.shard \}\}\/4/g)?.length, 1);
  assert.doesNotMatch(linux + linuxRunnerBundle + linuxRunner + linuxServer, /moon -C moonhub_server test/);
  assert.match(linuxServer, /name: Test native Server suite\s+env:\s+RELEASE_GH_SMOKE: '1'\s+run: node scripts\/test-module\.cjs moonhub_server --shard \$\{\{ matrix\.shard \}\}\/4/);
  assert.match(linuxServer, /name: Test PostgreSQL-backed deployment and release scripts\s+if: matrix\.shard == 2\s+run: \|\s+node --test scripts\/production-deploy-test\.cjs\s+python3 scripts\/runner-release-test\.py/);
  assert.match(linuxServer, /name: Test native CLI workflow\s+if: matrix\.shard == 3/);
  for (const command of ['npm run build --prefix js',
    'moon -C moonhub_server build --target native --strip --deny-warn . cmd/moonhub-diff-worker',
    'scripts/start-test-postgres.sh']) {
    assert.ok(linuxServer.includes(command) && linuxServer.indexOf(command) < linuxServer.indexOf('Test native Server suite'), command);
  }
  const { nativePackageSelectors } = require('./self-check.cjs');
  const { discoverPackageTestFiles, expandShardTargets, selectShardPackages } = require('./test-module.cjs');
  const allPackages = nativePackageSelectors(root, 'moonhub_server');
  const { targets, weights } = expandShardTargets(root, 'moonhub_server', allPackages);
  const sharded = [1, 2, 3, 4].map(shard => selectShardPackages(targets, `${shard}/4`, weights));
  const combined = sharded.flat().sort();
  assert.deepEqual(combined, [...targets].sort(), 'server shards must cover every native target once');
  assert.equal(new Set(combined).size, targets.length, 'server shards must be disjoint');
  const covered = new Set(combined);
  for (const pkg of ['.', 'repository', 'database', 'collaboration', 'gitops', 'diff/compute',
    'pipeline/workflow', 'pipeline/runtime', 'web/context', 'web/views/auth',
    'web/views/repositories', 'web/views/pipelines', 'web/pipeline_api', 'web/mcp', 'web/git_http',
    'web/api/common', 'web/api/native', 'web/api/github', 'web', 'web/views/merge_requests',
    'web/testkit/page', 'web/views/account', 'web/views/issues', 'web/views/namespaces',
    'web/views/releases', 'web/views/notifications', 'web/views/settings', 'web/assets', 'web/ui']) {
    assert.ok(covered.has(pkg), pkg);
  }
  const pipelineFiles = discoverPackageTestFiles(root, 'moonhub_server', 'pipeline').map(file => file.target);
  assert.ok(pipelineFiles.length > 20, 'pipeline should split across multiple test files');
  for (const file of pipelineFiles) {
    assert.ok(covered.has(file), file);
  }
  assert.ok(sharded.every(shard => shard.some(target => target.startsWith('pipeline/'))),
    'pipeline test files should be distributed across all server shards');
  for (const workflow of [linuxServer, ci]) {
    assert.match(workflow, /MOONHUB_TEST_METRICS=1 bash scripts\/start-test-postgres\.sh/);
    assert.match(workflow, /if: always\(\)(?: && matrix\.check == 'self-check')?\s+run: bash scripts\/postgres-summary\.sh/);
  }
});

test('disposable test PostgreSQL containers disable crash-recovery durability overhead without touching production compose', () => {
  const startPg = fs.readFileSync(path.join(root, 'scripts/start-test-postgres.sh'), 'utf8');
  const compose = fs.readFileSync(path.join(root, 'compose.yaml'), 'utf8');
  for (const flag of ['max_locks_per_transaction=512', 'fsync=off', 'synchronous_commit=off',
    'full_page_writes=off', 'checkpoint_timeout=30min', 'max_wal_size=1GB']) {
    assert.ok(startPg.includes(`-c ${flag}`), flag);
  }
  assert.ok(startPg.includes('--tmpfs /tmp/pgdata-root:rw,size=2g'));
  assert.ok(startPg.includes('--env PGDATA=/tmp/pgdata-root/data'));
  assert.doesNotMatch(compose, /fsync=off|synchronous_commit=off|full_page_writes=off|tmpfs/);
});

test('start-test-postgres.sh retries transient Docker Hub pull failures and skips pull when cached', () => {
  const fixture = fs.mkdtempSync(path.join(os.tmpdir(), 'moonhub-start-pg-test-'));
  try {
    const bin = path.join(fixture, 'bin');
    fs.mkdirSync(bin);
    fs.writeFileSync(path.join(bin, 'sleep'), '#!/bin/sh\nexit 0\n', { mode: 0o755 });
    fs.writeFileSync(path.join(bin, 'docker'), `#!/usr/bin/env bash
set -euo pipefail
echo "$*" >> "$FAKE_DOCKER_LOG"
case "$1" in
  image)
    [[ "\${FAKE_IMAGE_PRESENT:-0}" == 1 ]]
    ;;
  pull)
    count=0
    if [[ -f "$FAKE_PULL_COUNT" ]]; then count=$(cat "$FAKE_PULL_COUNT"); fi
    count=$((count + 1))
    echo "$count" > "$FAKE_PULL_COUNT"
    if ((count <= FAKE_PULL_FAILURES)); then
      echo 'Error response from daemon: received unexpected HTTP status: 502 Bad Gateway' >&2
      exit 1
    fi
    ;;
  run)
    echo 'fake-container-id'
    ;;
  exec)
    exit 0
    ;;
  port)
    echo '127.0.0.1:54321'
    ;;
  *)
    exit 1
    ;;
esac
`, { mode: 0o755 });

    const runScript = (name, extraEnv) => {
      const caseDir = path.join(fixture, name);
      fs.mkdirSync(caseDir);
      const githubEnv = path.join(caseDir, 'github.env');
      const dockerLog = path.join(caseDir, 'docker.log');
      const pullCount = path.join(caseDir, 'pull.count');
      fs.writeFileSync(githubEnv, '');
      const result = spawnSync('bash', [path.join(root, 'scripts/start-test-postgres.sh')], {
        encoding: 'utf8',
        env: {
          ...process.env,
          PATH: `${bin}:${process.env.PATH}`,
          TMPDIR: caseDir,
          GITHUB_ENV: githubEnv,
          GITHUB_ACTIONS: 'false',
          TEST_POSTGRES_VERSION: '16',
          FAKE_DOCKER_LOG: dockerLog,
          FAKE_PULL_COUNT: pullCount,
          FAKE_IMAGE_PRESENT: '0',
          FAKE_PULL_FAILURES: '0',
          ...extraEnv,
        },
      });
      return {
        result,
        githubEnv: fs.readFileSync(githubEnv, 'utf8'),
        log: fs.existsSync(dockerLog) ? fs.readFileSync(dockerLog, 'utf8').trim().split('\n') : [],
      };
    };

    const retried = runScript('retry-success', { FAKE_PULL_FAILURES: '2' });
    assert.equal(retried.result.status, 0, retried.result.stderr);
    assert.equal(retried.log.filter(line => line === 'pull postgres:16-alpine').length, 3);
    assert.ok(retried.log.some(line => line.startsWith('run ') && line.includes('postgres:16-alpine')));
    assert.match(retried.githubEnv, /^MOONHUB_TEST_POSTGRES_CONFIG=/m);

    const cached = runScript('cached', { FAKE_IMAGE_PRESENT: '1', FAKE_PULL_FAILURES: '9' });
    assert.equal(cached.result.status, 0, cached.result.stderr);
    assert.equal(cached.log.filter(line => line.startsWith('pull ')).length, 0);
    assert.ok(cached.log.some(line => line.startsWith('run ')));

    const exhausted = runScript('exhausted', { FAKE_PULL_FAILURES: '9' });
    assert.equal(exhausted.result.status, 1);
    assert.equal(exhausted.log.filter(line => line === 'pull postgres:16-alpine').length, 4);
    assert.equal(exhausted.log.filter(line => line.startsWith('run ')).length, 0);
  } finally {
    fs.rmSync(fixture, { recursive: true, force: true });
  }
});

test('frontend Playwright workflow shards evenly across isolated runners while keeping one worker per server', () => {
  const frontend = fs.readFileSync(path.join(root, '.github/workflows/frontend-checks.yml'), 'utf8');
  const playwrightConfig = fs.readFileSync(path.join(root, 'js/playwright.config.ts'), 'utf8');
  assert.match(frontend, /name: Playwright \(\$\{\{ matrix\.shard \}\}\/5\)/);
  assert.match(frontend, /fail-fast: false\s+matrix:\s+shard: \[1, 2, 3, 4, 5\]/);
  assert.match(frontend, /shard-index: \$\{\{ matrix\.shard \}\}\s+shard-total: '5'/);
  assert.match(frontendAction, /docker pull "\$image"[\s\S]*&\s+pull_pid=\$![\s\S]*moon -C moonhub_server build[\s\S]*wait "\$pull_pid"/);
  assert.match(frontendAction, /shard_args=\("--shard=\$\{PLAYWRIGHT_SHARD_INDEX\}\/\$\{PLAYWRIGHT_SHARD_TOTAL\}"\)/);
  assert.match(frontendAction, /npm run test:browser -- "\$\{specs\[@\]\}" "\$\{shard_args\[@\]\}"/);
  assert.match(frontendAction, /name: browser-failure-evidence-\$\{\{ github\.run_attempt \}\}\$\{\{ inputs\.shard-index != '' && format\('-shard-\{0\}-of-\{1\}', inputs\.shard-index, inputs\.shard-total\) \|\| '' \}\}/);
  assert.match(playwrightConfig, /\bfullyParallel:\s*true\b/);
  assert.match(playwrightConfig, /\bworkers:\s*1\b/);
});

test('PostgreSQL summaries count advisory lock queries using the transfer metrics filter', () => {
  const summary = fs.readFileSync(path.join(root, 'scripts/postgres-summary.sh'), 'utf8');
  const metrics = fs.readFileSync(path.join(root, 'moonhub_server/database/test_support/metrics.mbt'), 'utf8');
  const filter = String.raw`query ~* '^\s*WITH resource AS .*pg_advisory_xact_lock'`;
  assert.ok(summary.includes(`'| Advisory lock queries | ' || coalesce(sum(calls),0) || ' |' FROM pg_stat_statements WHERE ${filter}`));
  assert.ok(summary.includes('| Authorization checks | Advisory lock queries |'));
  assert.ok(metrics.includes(`SUM(calls) FILTER (WHERE ${filter})`));
});

test('Development CI tests PostgreSQL 18 once and keeps deployment recovery in that job', () => {
  const postgres = development.match(/^  postgres:\n([\s\S]+?)(?=^  frontend:)/m)?.[1];
  assert.ok(postgres);
  assert.match(postgres, /name: Development PostgreSQL 18 tests/);
  assert.match(postgres, /TEST_POSTGRES_VERSION: '18'/);
  assert.match(postgres, /run: bash scripts\/postgres-backend-test\.sh[\s\S]*name: Test deployment recovery\n\s+run: node --test scripts\/deploy-script-test\.cjs/);
  assert.doesNotMatch(postgres, /strategy:|matrix:|postgres-version:|postgres:16/);
});

test('disposable Linux VM CI prefers archive.ubuntu.com over the Azure mirror without changing AMI installer', () => {
  const vmCi = fs.readFileSync(path.join(root, 'scripts/linux-vm-ci.sh'), 'utf8');
  const installer = fs.readFileSync(path.join(root, 'deploy/ubuntu/install-vm-runtime.sh'), 'utf8');
  assert.ok(vmCi.includes('configure_ci_apt /etc/apt "$work"'));
  assert.ok(vmCi.indexOf('configure_ci_apt /etc/apt "$work"') < vmCi.indexOf('deploy/ubuntu/install-vm-runtime.sh'));
  assert.doesNotMatch(installer, /azure\.archive\.ubuntu\.com|apt-mirrors\.txt/);

  const fixture = fs.mkdtempSync(path.join(os.tmpdir(), 'moonhub-linux-vm-ci-apt-'));
  try {
    const azureApt = path.join(fixture, 'azure-apt');
    fs.mkdirSync(path.join(azureApt, 'sources.list.d'), { recursive: true });
    fs.writeFileSync(path.join(azureApt, 'apt-mirrors.txt'),
      'http://azure.archive.ubuntu.com/ubuntu/\tpriority:1\nhttp://archive.ubuntu.com/ubuntu/\tpriority:2\n');
    fs.writeFileSync(path.join(azureApt, 'sources.list.d/ubuntu.sources'),
      'Types: deb\nURIs: http://azure.archive.ubuntu.com/ubuntu/\nSuites: noble\n');
    const customApt = path.join(fixture, 'custom-apt');
    fs.mkdirSync(path.join(customApt, 'sources.list.d'), { recursive: true });
    const customMirror = 'https://mirror.example.invalid/ubuntu/\tpriority:1\n';
    fs.writeFileSync(path.join(customApt, 'apt-mirrors.txt'), customMirror);

    for (const aptDir of [azureApt, customApt]) {
      const result = spawnSync('bash', ['-c', 'source "$1" && configure_ci_apt "$2"', '_',
        path.join(root, 'scripts/linux-vm-ci.sh'), aptDir], { encoding: 'utf8' });
      assert.equal(result.status, 0, result.stderr);
      const conf = fs.readFileSync(path.join(aptDir, 'apt.conf.d/99moonhub-ci-apt'), 'utf8');
      assert.ok(conf.includes('Acquire::Languages "none";'));
      assert.ok(conf.includes('Acquire::https::Timeout "30";'));
    }

    assert.equal(fs.readFileSync(path.join(azureApt, 'apt-mirrors.txt'), 'utf8'),
      'https://archive.ubuntu.com/ubuntu/\tpriority:1\nhttp://archive.ubuntu.com/ubuntu/\tpriority:2\nhttp://azure.archive.ubuntu.com/ubuntu/\tpriority:3\n');
    assert.equal(fs.readFileSync(path.join(azureApt, 'sources.list.d/ubuntu.sources'), 'utf8'),
      'Types: deb\nURIs: https://archive.ubuntu.com/ubuntu/\nSuites: noble\n');
    assert.equal(fs.readFileSync(path.join(customApt, 'apt-mirrors.txt'), 'utf8'), customMirror);
  } finally {
    fs.rmSync(fixture, { recursive: true, force: true });
  }
});

// Application acceptance belongs to its own repository, not the product gate.
test('required MoonHub CI does not execute openseek application workflows', () => {
  assert.doesNotMatch(ci, /openseek|MOONHUB_DESKTOP_WINDOWS_SMOKE|desktop_windows_wbtest|Dockerfile[.]build/);
  assert.match(ci, /scripts[\/]acceptance-http-proxy-test[.]mjs/);
  assert.match(ci, /scripts[\/]run-native-test-test[.]cjs/);
});

test('all GitHub Actions workflows pin third-party actions to Node 24 commit SHAs', () => {
  const workflowFiles = [
    ...fs.readdirSync(path.join(root, '.github/workflows')).map(file => `.github/workflows/${file}`),
    '.github/actions/frontend-checks/action.yml',
  ];
  const deprecatedNode20Shas = new Set([
    '49933ea5288caeca8642d1e84afbd3f7d6820020', // actions/setup-node v4 (node20)
    'ea165f8d65b6e75b540449e92b4886f43607fa02', // actions/upload-artifact v4 (node20)
    '634f93cb2916e3fdff6788551b99b062d0335ce0', // actions/download-artifact v5.0.0 (node20)
    '0400d5f644dc74513175e3cd8d07132dd4860809', // actions/cache v4.2.4 (node20)
  ]);
  for (const file of workflowFiles) {
    const content = fs.readFileSync(path.join(root, file), 'utf8');
    for (const match of content.matchAll(/^\s*(?:-\s*)?uses:\s*([^\s#]+)/gm)) {
      const ref = match[1];
      if (ref.startsWith('./')) continue;
      const shaMatch = ref.match(/^[^@]+@([a-f0-9]{40})$/);
      assert.ok(shaMatch, `${file}: expected full 40-char commit SHA pin for ${ref}`);
      assert.ok(!deprecatedNode20Shas.has(shaMatch[1]), `${file}: deprecated Node 20 action ${ref}`);
    }
  }
});
