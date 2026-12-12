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

const root = path.resolve(__dirname, '..');
const ci = fs.readFileSync(path.join(root, '.github/workflows/ci.yml'), 'utf8');
const deploy = fs.readFileSync(path.join(root, '.github/workflows/deploy.yml'), 'utf8');
const development = fs.readFileSync(path.join(root, '.github/workflows/development.yml'), 'utf8');
const production = fs.readFileSync(path.join(root, '.github/workflows/production-deploy.yml'), 'utf8');
const results = ['success', 'failure', 'cancelled', 'skipped'];

test('the actual aggregate gate rejects every non-success combination', () => {
  const jobs = ['self-check', 'docker-ssh', 'windows-runner', 'macos-runner', 'frontend', 'build-deploy-regressions'];
  const variables = ['SELF_CHECK_RESULT', 'DOCKER_SSH_RESULT', 'WINDOWS_RUNNER_RESULT', 'MACOS_RUNNER_RESULT', 'FRONTEND_RESULT', 'BUILD_DEPLOY_RESULT'];
  const dependencies = ci.match(/name: CI required\n    if: \$\{\{ always\(\) \}\}\n    needs: \[([^\]]+)\]/)?.[1];
  assert.deepEqual(dependencies?.split(', '), [...jobs, 'publish-images', 'mooncakes-version']);
  for (const [index, job] of jobs.entries()) {
    assert.ok(ci.includes(`${variables[index]}: \${{ needs.${job}.result }}`), `missing result for ${job}`);
  }
  const gate = ci.match(/      - name: Require all checks to succeed[\s\S]*?        run: \|\n((?:          .+\n)+)/)?.[1];
  assert.ok(gate, 'missing aggregate shell gate');
  const combinations = jobs.reduce(values => values.flatMap(value => results.map(result => [...value, result])), [[]]);
  for (const combination of combinations) {
    const result = spawnSync('bash', ['-e', '-c', gate], {
      env: { ...process.env, ...Object.fromEntries(variables.map((variable, index) => [variable, combination[index]])) },
      encoding: 'utf8',
    });
    assert.equal(result.status === 0, combination.every(value => value === 'success'), combination.join('/'));
  }
  assert.match(ci, /- name: Require ECR publication when enabled\n\s+if: .*vars\.RELEASE_IMAGE_PUBLISH == '1'\n\s+env:\n\s+PUBLISH_RESULT: \$\{\{ needs\.publish-images\.result \}\}\n\s+run: test "\$PUBLISH_RESULT" = success/);
});

test('production release CI requires the Mooncakes check on the candidate SHA', () => {
  const job = ci.match(/^  mooncakes-version:\n([\s\S]*?)(?=^  required:)/m)?.[1];
  assert.ok(job);
  assert.match(job, /if: github\.repository == 'moonbitlang\/moonhub'/);
  assert.match(job, /actions\/checkout@[a-f0-9]+[\s\S]*contents\/moonhub\/moon\.mod\?ref=production[\s\S]*MOONHUB_MODULE=cli node scripts\/check-mooncakes-version\.cjs --check-bump "\$cli_baseline"[\s\S]*MOONHUB_MODULE=shared node scripts\/check-mooncakes-version\.cjs --check-bump "\$shared_baseline"/);
  assert.doesNotMatch(job, /^\s+(ref|continue-on-error|needs):/m);
  const gate = ci.match(/- name: Require the Mooncakes version check\n\s+if: github\.repository == 'moonbitlang\/moonhub'\n\s+env:\n\s+MOONCAKES_VERSION_RESULT: \$\{\{ needs\.mooncakes-version\.result \}\}\n\s+run: (.+)/)?.[1];
  assert.ok(gate);
  for (const result of results) {
    const { status } = spawnSync('bash', ['-c', gate], { env: { ...process.env, MOONCAKES_VERSION_RESULT: result } });
    assert.equal(status === 0, result === 'success', result);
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

test('runner protocol, runtime and provider modules support their first Mooncakes release', async () => {
  for (const key of ['shared', 'runner_protocol', 'runner_runtime', 'runner']) {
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

test('Mooncakes skill CI validates registry history before production publication', () => {
  const versionJob = ci.match(/^  mooncakes-version:\n([\s\S]*?)(?=^  required:)/m)?.[1];
  assert.ok(versionJob);
  assert.match(versionJob, /Install pinned MoonBit toolchain[\s\S]*deploy\/install-moonbit\.sh/);
  assert.match(versionJob, /moonx moonbit-community\/skills list --json[\s\S]*--detect-bump "\$skill_baseline"[\s\S]*--check-registry "\$registry"/);
  assert.match(versionJob, /grep -q 'HTTP 404'[\s\S]*grep -q '\^already_published=true\$'/);
  assert.doesNotMatch(versionJob, /\brg\b/);
  assert.match(versionJob, /published-moonhub-skill[\s\S]*diff -ru skills\/moonhub/);

  const bump = production.match(/^  mooncakes-skill-bump:\n([\s\S]+?)(?=^  publish-mooncakes:)/m)?.[1];
  assert.ok(bump);
  assert.match(bump, /needs: verify[\s\S]*if: github\.event_name == 'push' \|\| inputs\.publish_skill_only == true[\s\S]*--detect-bump "\$baseline"/);
  assert.match(bump, /grep -q 'HTTP 404'/);
  assert.doesNotMatch(bump, /\brg\b/);

  const publish = production.match(/^  publish-mooncakes:\n([\s\S]+)$/m)?.[1];
  assert.ok(publish);
  assert.match(publish, /needs: \[verify, deploy, mooncakes-bump, mooncakes-skill-bump\]/);
  assert.match(publish, /steps\.skill-release\.outputs\.already_published == 'true'[\s\S]*diff -ru skills\/moonhub/);
  assert.match(publish, /moonx moonbit-community\/skills --moon-home "\$MOON_HOME" publish skills\/moonhub --version "\$version"/);
  assert.equal([...production.matchAll(/secrets\.MOONCAKES_CREDENTIALS/g)].length, 2);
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
      execFileSync('zip', ['-q', archive, ...files], { cwd: directory });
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

test('additional checks run alongside the standard jobs on the calling commit', () => {
  for (const job of ['frontend', 'build-deploy-regressions']) {
    const caller = ci.match(new RegExp(`^  ${job}:\\n([\\s\\S]*?)(?=^  [a-z-]+:)`, 'm'))?.[1];
    assert.ok(caller, `missing ${job} job`);
    assert.doesNotMatch(caller, /\b(needs|if|continue-on-error|ref):/, `${job} must run independently on the calling commit and block on failures`);
  }
  assert.match(ci, /uses: \.\/\.github\/workflows\/frontend-checks.yml/);
  const workflow = fs.readFileSync(path.join(root, '.github/workflows/frontend-checks.yml'), 'utf8');
  assert.match(workflow, /on:\n  workflow_call:/);
  assert.doesNotMatch(workflow, /^  (push|pull_request|workflow_dispatch):/m);
  assert.doesNotMatch(workflow, /^\s+(ref|continue-on-error):/m);
  assert.doesNotMatch(workflow, /secrets: inherit|id-token: write/);
});

test('only production pushes or manual retries can deploy after release verification', () => {
  const eligibility = deploy.match(/if: >-\n\s+\${\{ ([\s\S]*?) \}\}/)?.[1];
  assert.ok(eligibility);
  for (const event of ['pull_request', 'push', 'workflow_dispatch', 'workflow_run']) {
    for (const ref of ['refs/heads/master', 'refs/heads/development', 'refs/heads/production', 'refs/tags/production']) {
      for (const repository of ['moonbitlang/moonhub', 'other/moonhub']) {
        const eligible = repository === 'moonbitlang/moonhub' && ref === 'refs/heads/production' &&
          (event === 'push' || event === 'workflow_dispatch');
        assert.equal(vm.runInNewContext(eligibility, { github: { event_name: event, ref, repository } }), eligible);
      }
    }
  }
  assert.match(production, /on:\n  push:\n    branches: \[production\]\n  workflow_dispatch:/);
  assert.match(production, /  deploy:\n    needs: verify/);
  assert.match(production, /    uses: \.\/\.github\/workflows\/deploy.yml/);
  assert.match(ci, /on:\n  push:\n    branches: \['codex\/release\/\*\*'\]/);
  assert.match(ci, /Require a commit from development[\s\S]*compare\/\$GITHUB_SHA\.\.\.development/);
  assert.doesNotMatch(ci, /uses: .*deploy\.yml/);
  const docker = ci.match(/^  docker-ssh:\n([\s\S]*?)(?=^  publish-images:)/m)?.[1];
  const publish = ci.match(/^  publish-images:\n([\s\S]*?)(?=^  windows-runner:)/m)?.[1];
  assert.ok(docker);
  assert.ok(publish);
  assert.equal([...ci.matchAll(/id-token: write/g)].length, 1);
  assert.doesNotMatch(docker, /id-token: write|configure-aws-credentials/);
  assert.match(docker, /Verify Ubuntu and Debian runner tools[\s\S]*Check publication eligibility[\s\S]*docker save[\s\S]*actions\/upload-artifact@/);
  assert.match(publish, /needs: docker-ssh\n\s+environment: release-images/);
  assert.match(publish, /id-token: write[\s\S]*artifact-ids: \$\{\{ needs\.docker-ssh\.outputs\.image-artifact \}\}[\s\S]*sha256sum --check --strict[\s\S]*docker load[\s\S]*configure-aws-credentials[\s\S]*Publish release images to ECR/);
  assert.match(deploy, /on:\n  workflow_call:/);
  assert.doesNotMatch(deploy, /^  (push|pull_request|workflow_dispatch):/m);
  assert.doesNotMatch(deploy, /^\s+ref:/m, 'deployment must check out the production push commit');
});

test('production verifies the exact SHA through successful CI runs and a successful gate job', () => {
  const script = production.match(/      - name: Require successful release CI for this SHA[\s\S]*?        run: \|\n((?:          .+\n)+)/)?.[1];
  assert.ok(script);
  const fixture = fs.mkdtempSync(path.join(os.tmpdir(), 'moonhub-release-ci-'));
  try {
    const publisher = (attempt, { execution = attempt, conclusion = 'success' } = {}) => ({
      name: 'Publish release images', run_attempt: attempt, conclusion,
      started_at: `2026-12-08T09:1${execution}:00Z`,
      completed_at: `2026-12-08T09:1${execution}:30Z`,
      steps: [{ name: 'Publish release images to ECR', conclusion }],
    });
    const jobs = (...entries) => JSON.stringify({ jobs: entries });
    fs.writeFileSync(path.join(fixture, 'gh'), `#!/bin/sh
case "$*" in
  *actions/workflows/ci.yml/runs*)
    case "$*" in
      *"head_sha=$GITHUB_SHA"*"event=push"*"status=success"*'startswith("codex/release/")'*)
        [ "$PROBE" != api-error ] || exit 1
        [ "$PROBE" = empty ] || printf '123\\t2\\n'
        ;;
      *) exit 1 ;;
    esac
    ;;
  *actions/runs/123/jobs*'name == "CI required" and .conclusion == "success"'*)
    [ "$PROBE" = failed-job ] || echo "CI required"
    ;;
  *actions/runs/123/jobs*'filter=all'*)
    case "$PROBE" in
      ci-missing) echo '${jobs()}' ;;
      ci-future) echo '${jobs(publisher(3))}' ;;
      ci-replaced) echo '${jobs(publisher(1), publisher(2, { conclusion: 'failure' }))}' ;;
      ci-reused) printf '%s\\n' '${jobs(publisher(2, { execution: 1 }))}' '${jobs(publisher(1))}' ;;
      ci-republished) echo '${jobs(publisher(1), publisher(2))}' ;;
      *) echo '${jobs(publisher(1))}' ;;
    esac
    ;;
  *actions/runs/123*)
    [ "$PROBE" = ci-restarted ] || echo 2
    ;;
  *) exit 1 ;;
esac
`, { mode: 0o755 });
    const output = path.join(fixture, 'output');
    const imageSets = { 'ci-success': '123-1', 'ci-reused': '123-1', 'ci-republished': '123-2' };
    for (const probe of ['success', 'empty', 'failed-job', 'api-error', 'ci-success', 'ci-missing', 'ci-future', 'ci-replaced', 'ci-reused', 'ci-republished', 'ci-restarted']) {
      fs.writeFileSync(output, '');
      const { status } = spawnSync('bash', ['-c', script], {
        env: {
          ...process.env, PATH: fixture + ':' + process.env.PATH, PROBE: probe,
          GITHUB_REPOSITORY: 'moonbitlang/moonhub', GITHUB_SHA: 'a'.repeat(40), GITHUB_OUTPUT: output,
          PRODUCTION_IMAGE_SOURCE: probe.startsWith('ci-') ? 'ci' : 'ec2',
        },
      });
      const imageSet = imageSets[probe];
      assert.equal(status === 0, probe === 'success' || Boolean(imageSet), probe);
      assert.equal(fs.readFileSync(output, 'utf8'), imageSet ? `image_set=${imageSet}\n` : '');
    }
  } finally {
    fs.rmSync(fixture, { recursive: true, force: true });
  }
});

test('Mooncakes publication requires a verified deployment and cleans up its scoped credentials', () => {
  assert.match(production, /workflow_dispatch:\n\s+inputs:\n\s+publish_skill_only:[\s\S]*type: boolean[\s\S]*default: false[\s\S]*publish_mooncakes_only:[\s\S]*type: boolean[\s\S]*default: false/);
  assert.match(production, /publish_mooncakes_only:[\s\S]*type: boolean[\s\S]*default: false/);
  const verify = production.match(/^  verify:\n([\s\S]+?)(?=^  deploy:)/m)?.[1];
  assert.ok(verify);
  assert.match(verify, /verified-deployment: \$\{\{ steps\.deployment\.outputs\.verified \}\}/);
  assert.match(verify, /Require an earlier successful deployment for publication recovery[\s\S]*publish_skill_only == true \|\| inputs\.publish_mooncakes_only == true[\s\S]*status=completed[\s\S]*deploy \/ deploy[\s\S]*verified=true/);
  const deployJob = production.match(/^  deploy:\n([\s\S]+?)(?=^  mooncakes-bump:)/m)?.[1];
  assert.ok(deployJob);
  assert.match(deployJob, /if: github\.event_name == 'push' \|\| \(inputs\.publish_skill_only != true && inputs\.publish_mooncakes_only != true\)/);
  const bump = production.match(/^  mooncakes-bump:\n([\s\S]+?)(?=^  mooncakes-skill-bump:)/m)?.[1];
  assert.ok(bump);
  assert.match(bump, /needs: verify\n\s+if: github\.event_name == 'push' \|\| inputs\.publish_mooncakes_only == true/);
  assert.match(bump, /publish: \$\{\{ steps\.version\.outputs\.publish \}\}[\s\S]*publish_shared: \$\{\{ steps\.version\.outputs\.publish_shared \}\}/);
  assert.match(bump, /publish_runner_protocol: \$\{\{ steps\.version\.outputs\.publish_runner_protocol \}\}[\s\S]*publish_runner_runtime: \$\{\{ steps\.version\.outputs\.publish_runner_runtime \}\}[\s\S]*publish_runner: \$\{\{ steps\.version\.outputs\.publish_runner \}\}/);
  assert.match(bump, /PREVIOUS_PRODUCTION_SHA: \$\{\{ github\.event\.before \}\}[\s\S]*contents\/moonhub\/moon\.mod\?ref=\$PREVIOUS_PRODUCTION_SHA[\s\S]*MOONHUB_MODULE=cli node scripts\/check-mooncakes-version\.cjs --detect-bump "\$cli_baseline"[\s\S]*MOONHUB_MODULE=shared node scripts\/check-mooncakes-version\.cjs --detect-bump "\$shared_baseline"/);
  assert.match(bump, /if: github\.event_name == 'push' \|\| inputs\.publish_mooncakes_only == true[\s\S]*PUBLISH_MOONCAKES_ONLY: \$\{\{ inputs\.publish_mooncakes_only \}\}[\s\S]*for output in publish publish_shared publish_runner_protocol publish_runner_runtime publish_runner/);
  const versionStep = bump.match(/- name: Compare publishable modules with the pre-push production SHA[\s\S]*?run: \|\n((?:          .+\n)+)/)?.[1];
  assert.ok(versionStep);
  const publishRecoveryFixture = fs.mkdtempSync(path.join(os.tmpdir(), 'moonhub-mooncakes-recovery-output-'));
  try {
    fs.writeFileSync(path.join(publishRecoveryFixture, 'gh'), '#!/bin/sh\nexit 90\n', { mode: 0o755 });
    const output = path.join(publishRecoveryFixture, 'output');
    fs.writeFileSync(output, '');
    const result = spawnSync('bash', ['-e', '-c', versionStep], { encoding: 'utf8', env: {
      ...process.env,
      PATH: `${publishRecoveryFixture}:${process.env.PATH}`,
      GITHUB_EVENT_NAME: 'workflow_dispatch',
      PUBLISH_MOONCAKES_ONLY: 'true',
      GITHUB_OUTPUT: output,
    } });
    assert.equal(result.status, 0, result.stdout + result.stderr);
    assert.equal(fs.readFileSync(output, 'utf8'), [
      'publish=true',
      'publish_shared=true',
      'publish_runner_protocol=true',
      'publish_runner_runtime=true',
      'publish_runner=true',
      '',
    ].join('\n'));
  } finally {
    fs.rmSync(publishRecoveryFixture, { recursive: true, force: true });
  }
  const skillBump = production.match(/^  mooncakes-skill-bump:\n([\s\S]+?)(?=^  publish-mooncakes:)/m)?.[1];
  assert.ok(skillBump);
  assert.match(skillBump, /if: github\.event_name == 'push' \|\| inputs\.publish_skill_only == true[\s\S]*GITHUB_EVENT_NAME[\s\S]*publish=true/);
  const job = production.match(/^  publish-mooncakes:\n([\s\S]+)$/m)?.[1];
  assert.ok(job);
  assert.match(job, /needs: \[verify, deploy, mooncakes-bump, mooncakes-skill-bump\]/);
  assert.match(job, /if: >-[\s\S]*always\(\)[\s\S]*needs\.verify\.result == 'success'[\s\S]*needs\.deploy\.result == 'success'[\s\S]*needs\.verify\.outputs\.verified-deployment == 'true'[\s\S]*needs\.mooncakes-skill-bump\.outputs\.publish == 'true'/);
  assert.match(job, /publish_skill_only == true \|\| inputs\.publish_mooncakes_only == true/);
  assert.match(job, /environment:\n\s+name: production\n\s+deployment: false/);
  assert.match(job, /concurrency:\n\s+group: moonhub-mooncakes\n\s+cancel-in-progress: false/);
  assert.match(job, /ref: \$\{\{ github\.sha \}\}/);
  assert.match(job, /Prepare release and recheck version[\s\S]*PUBLISH_CLI: \$\{\{ needs\.mooncakes-bump\.outputs\.publish \}\}[\s\S]*PUBLISH_SHARED: \$\{\{ needs\.mooncakes-bump\.outputs\.publish_shared \}\}[\s\S]*git archive "\$GITHUB_SHA"[\s\S]*moon update[\s\S]*MOONHUB_MODULE=shared[\s\S]*--prepare-publish[\s\S]*MOONHUB_MODULE=cli[\s\S]*--prepare-publish/);
  assert.match(job, /MOONHUB_MODULE=runner_protocol[\s\S]*MOONHUB_MODULE=shared[\s\S]*MOONHUB_MODULE=runner_runtime[\s\S]*MOONHUB_MODULE=runner[\s\S]*MOONHUB_MODULE=cli/);
  assert.match(job, /PUBLISH_RUNNER_PROTOCOL: \$\{\{ needs\.mooncakes-bump\.outputs\.publish_runner_protocol \}\}[\s\S]*PUBLISH_RUNNER_RUNTIME: \$\{\{ needs\.mooncakes-bump\.outputs\.publish_runner_runtime \}\}[\s\S]*PUBLISH_RUNNER: \$\{\{ needs\.mooncakes-bump\.outputs\.publish_runner \}\}/);
  assert.match(job, /moon -C moonhub_runner_protocol publish\n\s+moon update[\s\S]*moon -C moonhub_shared publish\n\s+moon update[\s\S]*moon -C moonhub_runner_runtime publish\n\s+moon update[\s\S]*moon -C moonhub_runner publish\n\s+moon update[\s\S]*moon -C moonhub publish/);
  assert.match(job, /PUBLISH_CLI: \$\{\{ steps\.release\.outputs\.publish \}\}[\s\S]*PUBLISH_SHARED: \$\{\{ steps\.release\.outputs\.publish_shared \}\}[\s\S]*PUBLISH_RUNNER_PROTOCOL: \$\{\{ steps\.release\.outputs\.publish_runner_protocol \}\}[\s\S]*PUBLISH_RUNNER_RUNTIME: \$\{\{ steps\.release\.outputs\.publish_runner_runtime \}\}[\s\S]*PUBLISH_RUNNER: \$\{\{ steps\.release\.outputs\.publish_runner \}\}[\s\S]*moon -C moonhub_shared publish[\s\S]*moon -C moonhub publish/);
  assert.match(job, /if: >-[\s\S]*steps\.release\.outputs\.publish_shared == 'true'[\s\S]*steps\.release\.outputs\.publish_runner_protocol == 'true'/);
  assert.match(deploy, /value: \$\{\{ jobs\.deploy\.outputs\.deployed \}\}[\s\S]*deployed: \$\{\{ steps\.ssm\.outputs\.deployed \}\}/);
  assert.doesNotMatch(ci + development + deploy, /secrets\.MOONCAKES_CREDENTIALS/);
  assert.equal([...production.matchAll(/secrets\.MOONCAKES_CREDENTIALS/g)].length, 2);
  const deploymentRecovery = verify.match(/- name: Require an earlier successful deployment for publication recovery[\s\S]*?run: \|\n((?:          .+\n)+)/)?.[1];
  assert.ok(deploymentRecovery);
  const recoveryFixture = fs.mkdtempSync(path.join(os.tmpdir(), 'moonhub-deployment-recovery-'));
  try {
    fs.writeFileSync(path.join(recoveryFixture, 'gh'), `#!/bin/sh
case "$*" in
  *production-deploy.yml/runs*) printf '123\\n' ;;
  *actions/runs/123/jobs*) [ "$PROBE" = deployed ] && printf 'deploy / deploy\\n' ;;
  *) exit 1 ;;
esac
`, { mode: 0o755 });
    for (const probe of ['deployed', 'missing']) {
      const output = path.join(recoveryFixture, `output-${probe}`);
      fs.writeFileSync(output, '');
      const result = spawnSync('bash', ['-e', '-c', deploymentRecovery], { encoding: 'utf8', env: {
        ...process.env, PATH: `${recoveryFixture}:${process.env.PATH}`, PROBE: probe,
        GITHUB_REPOSITORY: 'moonbitlang/moonhub', GITHUB_SHA: 'a'.repeat(40),
        GITHUB_OUTPUT: output,
      } });
      assert.equal(result.status === 0, probe === 'deployed', result.stdout + result.stderr);
      assert.equal(fs.readFileSync(output, 'utf8'), probe === 'deployed' ? 'verified=true\n' : '');
    }
  } finally {
    fs.rmSync(recoveryFixture, { recursive: true, force: true });
  }
  const publish = job.match(/- name: Publish module\n[\s\S]*?run: \|\n((?:          .+\n)+)/)?.[1];
  assert.ok(publish);

  const fixture = fs.mkdtempSync(path.join(os.tmpdir(), 'moonhub-mooncakes-'));
  try {
    const credentials = '{"token":"fixture-secret","username":"hackwaly"}';
    fs.writeFileSync(path.join(fixture, 'moon'), `#!/bin/bash
set -eu
case "$*" in
  '-C moonhub_runner_protocol publish') module=runner_protocol ;;
  '-C moonhub_shared publish') module=shared ;;
  '-C moonhub_runner_runtime publish') module=runner_runtime ;;
  '-C moonhub_runner publish') module=runner ;;
  '-C moonhub publish') module=cli ;;
  'update') echo 'registry-updated'; exit 0 ;;
  *) exit 90 ;;
esac
test -z "\${MOONCAKES_CREDENTIALS+x}"
test "$(cat "$MOON_HOME/credentials.json")" = "$EXPECTED_CREDENTIALS"
test "$(ls -l "$MOON_HOME/credentials.json" | cut -c 1-10)" = '-rw-------'
echo "$module-called"
test "\${PUBLISH_FAIL_MODULE:-}" != "$module"
`, { mode: 0o755 });
    const scenarios = [
      { secret: '', flags: { PUBLISH_CLI: 'true', PUBLISH_SHARED: 'true' }, expected: 1, calls: [] },
      { secret: credentials, flags: { PUBLISH_CLI: 'true', PUBLISH_SHARED: 'true' }, expected: 0, calls: ['shared-called', 'registry-updated', 'cli-called'] },
      { secret: credentials, flags: { PUBLISH_CLI: 'true', PUBLISH_SHARED: 'false' }, expected: 0, calls: ['cli-called'] },
      { secret: credentials, flags: { PUBLISH_CLI: 'true', PUBLISH_SHARED: 'true', PUBLISH_FAIL_MODULE: 'shared' }, expected: 1, calls: ['shared-called'] },
      {
        secret: credentials,
        flags: {
          PUBLISH_RUNNER_PROTOCOL: 'true', PUBLISH_SHARED: 'true',
          PUBLISH_RUNNER_RUNTIME: 'true', PUBLISH_RUNNER: 'true', PUBLISH_CLI: 'true',
        },
        expected: 0,
        calls: [
          'runner_protocol-called', 'registry-updated',
          'shared-called', 'registry-updated',
          'runner_runtime-called', 'registry-updated',
          'runner-called', 'registry-updated',
          'cli-called',
        ],
      },
    ];
    for (const scenario of scenarios) {
      const result = spawnSync('bash', ['-e', '-c', publish], { encoding: 'utf8', env: {
        ...process.env, MOON_HOME: fixture, PATH: `${fixture}:${process.env.PATH}`,
        MOONCAKES_CREDENTIALS: scenario.secret, EXPECTED_CREDENTIALS: credentials,
        PUBLISH_STATUS: '0', ...scenario.flags,
      } });
      assert.equal(result.status, scenario.expected, result.stdout + result.stderr);
      assert.deepEqual(
        result.stdout.split('\n').filter(line => line.endsWith('-called') || line === 'registry-updated'),
        scenario.calls,
      );
      assert.doesNotMatch(result.stdout + result.stderr, /fixture-secret/);
      assert.ok(!fs.existsSync(path.join(fixture, 'credentials.json')));
    }
  } finally {
    fs.rmSync(fixture, { recursive: true, force: true });
  }
});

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
        GITHUB_SHA: sha, CHECKED_OUT_SHA: sha, BUILT_SHA: sha, GITHUB_RUN_ID: '123', GITHUB_RUN_ATTEMPT: '2', IMMUTABLE_REPOS: '3', ...extra,
      } });
    };
    for (const extra of [{ CHECKED_OUT_SHA: 'wrong' }, { BUILT_SHA: 'wrong' }, { RELEASE_ECR_PREFIX: 'other-registry.invalid' },
      { GITHUB_RUN_ATTEMPT: 'bad' }, { IMMUTABLE_REPOS: '2' }]) {
      const rejected = publish(extra);
      assert.notEqual(rejected.status, 0, JSON.stringify(extra));
      assert.doesNotMatch(fs.readFileSync(log, 'utf8'), /(?:login|push) /);
    }
    const result = publish();
    assert.equal(result.status, 0, result.stderr);
    const commands = fs.readFileSync(log, 'utf8').trimEnd().split('\n');
    assert.equal(commands.filter(line => line.startsWith('image inspect ')).length, 5);
    assert.deepEqual(commands.filter(line => line.startsWith('push ')), ['web', 'runner', 'controller']
      .map(role => `push ${prefix}/${role}:${sha}-123-2`).concat(['22.04','24.04'].map(version=>`push ${prefix}/runner:${sha}-123-2-ubuntu-${version}`)));
  } finally {
    fs.rmSync(fixture, { recursive: true, force: true });
  }
});

test('CI pin readers accept archived prereleases and reject unpinned versions', () => {
  const workflows = [ci, fs.readFileSync(path.join(root, '.github/workflows/frontend-checks.yml'), 'utf8')];
  const readers = workflows.map(workflow => {
    const read = workflow.match(/      - name: Read production MoonBit version[\s\S]*?node <<'NODE'\n([\s\S]*?)          NODE/)?.[1];
    assert.ok(read);
    return read;
  });
  const windows = fs.readFileSync(path.join(root, 'scripts/windows-moonbit-runtime-smoke.cjs'), 'utf8');
  const windowsRead = windows.match(/const version = [\s\S]*?(?=const name =)/)?.[0];
  assert.ok(windowsRead);
  for (const pin of ['0.10.21+06da1ed44', '0.10.21+06da1ed44-nightly', '1.0.0-rc1+3c0520448', '1.0.0-rc2+ca74ebe6d', '1.0.0-rc.1+testpin']) {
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
  for (const pin of ['latest', 'nightly', '1.0.0-rc1', '1.0.0-rc1+', '1.0.0-rc2', '1.0.0-rc2+']) {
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
  for (const workflow of [ci, fs.readFileSync(path.join(root, '.github/workflows/frontend-checks.yml'), 'utf8')]) {
    const verify = workflow.match(/      - name: Verify MoonBit version[\s\S]*?node <<'NODE'\n([\s\S]*?)          NODE/)?.[1];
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
  assert.match(linux, /name: Development Linux tests[\s\S]*timeout-minutes: 20/);
  assert.match(development, /group: development-ci-\$\{\{ github.event.pull_request.number \}\}\n  cancel-in-progress: true/);
  assert.doesNotMatch(development, /^    paths/mi, 'required development check must always run');
  assert.doesNotMatch(development, /id-token: write|uses: .*deploy\.yml/);
  assert.match(deploy, /group: moonhub-production\n      cancel-in-progress: false/);
  assert.match(deploy, /environment: production/);
});

test('Development required accepts only checks selected by the successful change detector', () => {
  const gate = development.match(/      - name: Require all development checks to succeed[\s\S]*?        run: \|\n((?:          .+\n)+)/)?.[1];
  assert.ok(gate);
  const scenarios = [
    { enabled: ['false', 'false', 'false', 'false'], results: ['skipped', 'skipped', 'skipped', 'skipped'], changes: 'success', expected: true },
    { enabled: ['true', 'false', 'false', 'false'], results: ['success', 'skipped', 'skipped', 'skipped'], changes: 'success', expected: true },
    { enabled: ['true', 'false', 'false', 'false'], results: ['skipped', 'skipped', 'skipped', 'skipped'], changes: 'success', expected: false },
    { enabled: ['false', 'false', 'false', 'false'], results: ['skipped', 'skipped', 'skipped', 'skipped'], changes: 'failure', expected: false },
  ];
  for (const scenario of scenarios) {
    const names = ['LINUX', 'POSTGRES', 'FRONTEND', 'MANAGED_IMAGES'];
    const env = Object.fromEntries(names.flatMap((name, index) => [
      [`${name}_ENABLED`, scenario.enabled[index]], [`${name}_RESULT`, scenario.results[index]],
    ]));
    const { status } = spawnSync('bash', ['-e', '-c', gate], {
      env: { ...process.env, ...env, CHANGES_RESULT: scenario.changes },
    });
    assert.equal(status === 0, scenario.expected, JSON.stringify(scenario));
  }
});

test('Wasm CI selects only packages that declare Wasm support', () => {
  const wasmStep = development.match(/      - name: Test Wasm CLI\n        run: \|\n((?:          .+\n)+)/)?.[1];
  assert.ok(wasmStep);
  assert.match(wasmStep, /moon -C moonhub test --target wasm --strip --deny-warn -p hackwaly\/moonhub\/cli\n/);
  assert.match(wasmStep, /moon -C moonhub_shared test --target wasm --strip --deny-warn domain diff\/protocol/);
  assert.match(wasmStep, /moon -C moonhub_runner_protocol test --target wasm --strip --deny-warn pipeline\/environment/);
  assert.doesNotMatch(wasmStep, /pipeline\/actions|pipeline\/protocol/);
});

test('runner action dependencies are installed before runtime tests', () => {
  const install = development.indexOf('      - name: Install action runtime test dependencies');
  const runtimeTests = development.indexOf('      - name: Test managed runner environments');
  assert.ok(install >= 0 && install < runtimeTests);
  assert.equal(
    development.split('npm ci --prefix moonhub_runner_runtime/runner/actions --ignore-scripts --no-audit --no-fund').length - 1,
    1,
  );
});

test('native CLI CI tests only native packages in each module', () => {
  const nativeStep = development.match(/      - name: Test native CLI workflow\n        run: \|\n((?:          .+\n)+)/)?.[1];
  assert.ok(nativeStep);
  assert.match(nativeStep, /moon -C moonhub test --target native --strip --deny-warn -p hackwaly\/moonhub\/cli\n/);
  assert.match(nativeStep, /node scripts\/test-module\.cjs moonhub_server\n/);
  assert.doesNotMatch(nativeStep, /-p hackwaly\/moonhub(?:_server)?\n/);
});

test('Development CI tests PostgreSQL 18 once and keeps deployment recovery in that job', () => {
  const postgres = development.match(/^  postgres:\n([\s\S]+?)(?=^  frontend:)/m)?.[1];
  assert.ok(postgres);
  assert.match(postgres, /name: Development PostgreSQL 18 tests/);
  assert.match(postgres, /MOONHUB_TEST_POSTGRES_VERSION: '18'/);
  assert.match(postgres, /run: bash scripts\/postgres-backend-test\.sh[\s\S]*name: Test deployment recovery\n\s+run: node --test scripts\/deploy-script-test\.cjs/);
  assert.doesNotMatch(postgres, /strategy:|matrix:|postgres-version:|postgres:16/);
  assert.match(development, /needs: \[changes, linux, postgres, frontend, managed-images\]/);
});

// Application acceptance belongs to its own repository, not the product gate.
test('required MoonHub CI does not execute openseek application workflows', () => {
  assert.doesNotMatch(ci, /openseek|MOONHUB_DESKTOP_WINDOWS_SMOKE|desktop_windows_wbtest|Dockerfile[.]build/);
  assert.match(ci, /node scripts[\/]windows-runner-smoke[.]cjs/);
  assert.match(ci, /scripts[\/]acceptance-http-proxy-test[.]mjs/);
  assert.match(ci, /scripts[\/]run-native-test-test[.]cjs/);
});

test('managed-image acceptance is path-triggered on PRs and included in the existing release checks',()=>{
  assert.match(development,/moon -C moonhub_runner build --target native --strip --deny-warn cmd\/moonhub-runner\n\s+node scripts\/managed-runner-smoke.cjs --environments/);
  assert.match(development,/changes:\n    name: Detect changed areas[\s\S]*development-ci-changes\.cjs/);
  assert.match(development,/managed-images:\n    needs: changes\n    if: needs\.changes\.outputs\.managed-images == 'true'[\s\S]*uses: \.\/\.github\/workflows\/managed-dind-images.yml\n    with:\n      changed-only: true/);
  assert.match(development,/needs: \[changes, linux, postgres, frontend, managed-images\]/);
  assert.match(development,/LINUX_ENABLED: \$\{\{ needs\.changes\.outputs\.linux \}\}/);
  assert.match(development,/POSTGRES_RESULT: \$\{\{ needs\.postgres\.result \}\}/);
  assert.match(development,/check_result "\$POSTGRES_ENABLED" "\$POSTGRES_RESULT"/);
  assert.match(development,/check_result "\$MANAGED_IMAGES_ENABLED" "\$MANAGED_IMAGES_RESULT"/);
  const workflow=fs.readFileSync(path.join(root,'.github/workflows/managed-dind-images.yml'),'utf8');
  assert.match(workflow,/git diff --name-only "\$BASE_SHA" HEAD/);
  assert.match(workflow,/Dockerfile deploy\/ scripts\/ moonhub_runner\/ moonhub_runner_runtime\/ moonhub_runner_protocol\/ moonhub_shared\//);
  assert.match(workflow,/run: bash scripts\/managed-images-ci.sh/);
  assert.match(ci,/name: Accept managed DinD images\n        run: MOONHUB_MANAGED_REUSE_DEBIAN=1 bash scripts\/managed-images-ci.sh/);
  for(const test of ['production-deploy-test.cjs','production-dind-test.cjs','production-managed-dind-test.cjs']) {
    assert.ok(development.includes('scripts/'+test));assert.ok(ci.includes('scripts/'+test));
  }
});

test('managed-image path selection runs without ripgrep and rejects failed Git queries',()=>{
  const workflow=fs.readFileSync(path.join(root,'.github/workflows/managed-dind-images.yml'),'utf8');
  const block=workflow.match(/      - name: Check image-related paths[\s\S]*?        run: \|\n((?:          .*\n)+)/)?.[1];
  assert.ok(block);const script=block.replace(/^          /gm,'');
  const fixture=fs.mkdtempSync(path.join(os.tmpdir(),'moonhub-image-paths-'));
  try{
    // This PATH deliberately contains no rg, matching the GitHub runner.
    fs.writeFileSync(path.join(fixture,'git'),'#!/bin/sh\n[ "$TEST_DIFF" != error ] || exit 2\n[ "$TEST_DIFF" != changed ] || printf "Dockerfile\\n"\nexit 0\n',{mode:0o755});
    for(const [changedOnly,diff,expected] of [['true','changed','true'],['true','empty','false'],['false','error','true'],['true','error',null]]){
      const output=path.join(fixture,'output');fs.writeFileSync(output,'');
      const result=spawnSync('/bin/bash',['-e','-o','pipefail','-c',script],{encoding:'utf8',env:{...process.env,PATH:fixture,BASE_SHA:'a'.repeat(40),CHANGED_ONLY:changedOnly,TEST_DIFF:diff,GITHUB_OUTPUT:output}});
      if(expected===null)assert.notEqual(result.status,0,'a failed path query silently skipped image acceptance');
      else{assert.equal(result.status,0,result.stderr);assert.equal(fs.readFileSync(output,'utf8').trim(),'run='+expected);}
    }
  }finally{fs.rmSync(fixture,{recursive:true,force:true});}
});
