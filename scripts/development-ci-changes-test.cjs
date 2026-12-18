const assert = require('node:assert/strict');
const { test } = require('node:test');
const { execFileSync } = require('node:child_process');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { classifyChangedFiles, classifyDiff, moonModOnlyChanges } = require('./development-ci-changes.cjs');

test('a version-only moon.mod change skips every expensive development job', () => {
  const run = (_command, args) => {
    if (args[1] === '--name-only') return 'moon.mod\n';
    if (args.at(-1) === 'moon.mod') return 'diff --git a/moon.mod b/moon.mod\n-version = "0.1.1"\n+version = "0.1.2"\n';
    return '-version = "0.1.1"\n+version = "0.1.2"\n';
  };
  assert.equal(moonModOnlyChanges('base', 'head', run), true);
  assert.deepEqual(classifyDiff('base', 'head', run), {
    linux: false, postgres: false, frontend: false, managedImages: false,
  });
});

test('source areas select only their related jobs', () => {
  assert.deepEqual(classifyChangedFiles(['js/src/app.ts']), {
    linux: false, postgres: false, frontend: true, managedImages: false,
  });
  assert.deepEqual(classifyChangedFiles(['database/postgres.mbt']), {
    linux: true, postgres: true, frontend: false, managedImages: false,
  });
  assert.deepEqual(classifyChangedFiles(['deploy/production.sh']), {
    linux: true, postgres: false, frontend: false, managedImages: true,
  });
  assert.deepEqual(classifyChangedFiles(['docs/github-ci.md']), {
    linux: false, postgres: false, frontend: false, managedImages: false,
  });
  assert.deepEqual(classifyChangedFiles(['web/views/repositories/list.mbt']), {
    linux: true, postgres: false, frontend: true, managedImages: false,
  });
  assert.deepEqual(classifyChangedFiles(['scripts/development-ci-changes-test.cjs']), {
    linux: true, postgres: false, frontend: false, managedImages: false,
  });
  assert.deepEqual(classifyChangedFiles(['.github/workflows/development.yml']), {
    linux: true, postgres: false, frontend: false, managedImages: false,
  });
  assert.deepEqual(classifyChangedFiles(['.github/workflows/frontend-checks.yml']), {
    linux: true, postgres: false, frontend: true, managedImages: false,
  });
  assert.deepEqual(classifyChangedFiles(['.github/workflows/ci.yml']), {
    linux: true, postgres: false, frontend: false, managedImages: true,
  });
});

test('PostgreSQL fixture changes exercise the jobs that use them', () => {
  assert.deepEqual(classifyChangedFiles(['scripts/start-test-postgres.sh']), {
    linux: true, postgres: true, frontend: true, managedImages: false,
  });
  assert.deepEqual(classifyChangedFiles(['scripts/fixtures/postgres.cjs']), {
    linux: true, postgres: false, frontend: true, managedImages: false,
  });
});

test('server database changes run Linux and PostgreSQL', () => {
  assert.deepEqual(classifyChangedFiles(['moonhub_server/database/postgres.mbt']), {
    linux: true, postgres: true, frontend: false, managedImages: false,
  });
});

test('server Web changes run Linux and frontend checks without matching webhooks', () => {
  assert.deepEqual(classifyChangedFiles(['moonhub_server/web/views/repositories/browser.mbt']), {
    linux: true, postgres: false, frontend: true, managedImages: false,
  });
  assert.deepEqual(classifyChangedFiles(['moonhub_server/webhooks/moon.pkg']), {
    linux: true, postgres: false, frontend: false, managedImages: false,
  });
});

test('dependency changes in moon.mod run all consumers', () => {
  assert.deepEqual(classifyChangedFiles(['moon.mod'], { moonModDependencyChange: true }), {
    linux: true, postgres: true, frontend: true, managedImages: true,
  });
});

test('workspace module dependency changes run every consumer while version-only module bumps are skipped', () => {
  assert.deepEqual(classifyChangedFiles(['moonhub/moon.mod'], { moonModDependencyChange: true }), {
    linux: true, postgres: true, frontend: true, managedImages: true,
  });
  assert.deepEqual(classifyChangedFiles(['moonhub_shared_types/moon.mod'], { moonModDependencyChange: false }), {
    linux: false, postgres: false, frontend: false, managedImages: false,
  });
  assert.deepEqual(classifyChangedFiles(['moon.work'], { moonModDependencyChange: true }), {
    linux: true, postgres: true, frontend: true, managedImages: true,
  });
});

test('the classifier handles a merge-commit PR head and writes outputs for a version-only bump', () => {
  const fixture = fs.mkdtempSync(path.join(os.tmpdir(), 'moonhub-development-ci-'));
  const git = (...args) => execFileSync('git', args, { cwd: fixture, encoding: 'utf8' }).trim();
  try {
    git('init', '-q', '-b', 'development');
    git('config', 'user.name', 'Development CI test');
    git('config', 'user.email', 'development-ci@example.invalid');
    fs.writeFileSync(path.join(fixture, 'moon.mod'), 'name = "hackwaly/moonhub"\nversion = "0.1.1"\n');
    git('add', 'moon.mod');
    git('commit', '-qm', 'base');
    const base = git('rev-parse', 'HEAD');
    git('switch', '-q', '-c', 'pull-request');
    fs.writeFileSync(path.join(fixture, 'moon.mod'), 'name = "hackwaly/moonhub"\nversion = "0.1.2"\n');
    git('commit', '-qam', 'bump package version');
    git('switch', '-q', 'development');
    git('merge', '--no-ff', '-qm', 'pull request merge', 'pull-request');
    const head = git('rev-parse', 'HEAD');
    const run = (command, args, options) => execFileSync(command, args, { ...options, cwd: fixture });
    const versionBump = {
      linux: false, postgres: false, frontend: false, managedImages: false,
    };
    assert.deepEqual(classifyDiff(base, head, run), versionBump);
    const cliOutput = execFileSync(process.execPath, [
      path.resolve(__dirname, 'development-ci-changes.cjs'), base, head,
    ], { cwd: fixture, encoding: 'utf8' });
    assert.equal(cliOutput, 'linux=false\npostgres=false\nfrontend=false\nmanagedImages=false\n');
    fs.writeFileSync(path.join(fixture, 'moon.mod'), 'name = "hackwaly/moonhub"\nversion = "0.1.3"\n');
    git('commit', '-qam', 'another package version');
    fs.writeFileSync(path.join(fixture, 'README.md'), 'also changed\n');
    git('add', 'README.md');
    git('commit', '-qm', 'document the release');
    assert.deepEqual(classifyDiff(base, git('rev-parse', 'HEAD'), run), {
      linux: false, postgres: false, frontend: false, managedImages: false,
    });
    fs.mkdirSync(path.join(fixture, 'scripts'));
    fs.writeFileSync(path.join(fixture, 'scripts', 'ci-test.cjs'), 'test\n');
    git('add', 'scripts/ci-test.cjs');
    git('commit', '-qm', 'update CI test');
    assert.deepEqual(classifyDiff(base, git('rev-parse', 'HEAD'), run), {
      linux: true, postgres: false, frontend: false, managedImages: false,
    });
    const manifest = fs.readFileSync(path.join(fixture, 'moon.mod'), 'utf8');
    fs.writeFileSync(path.join(fixture, 'moon.mod'), manifest + 'import = { "moonbitlang/x@0.5.9" }\n');
    git('add', 'moon.mod');
    git('commit', '-qm', 'change package dependencies');
    assert.deepEqual(classifyDiff(base, git('rev-parse', 'HEAD'), run), {
      linux: true, postgres: true, frontend: true, managedImages: true,
    });
  } finally {
    fs.rmSync(fixture, { recursive: true, force: true });
  }
});

test('frontend checks include the Shared packages linked by web/client', () => {
  for (const pkg of ['shared_types', 'domain', 'diff_protocol', 'api/v1', 'io/filelock']) {
    const jobs = classifyChangedFiles([`moonhub_${pkg}/types.mbt`]);
    assert.equal(jobs.frontend, ['shared_types', 'domain', 'diff_protocol'].includes(pkg), pkg);
    assert.equal(jobs.linux, true);
  }
});
