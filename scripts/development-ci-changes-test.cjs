const assert = require('node:assert/strict');
const { test } = require('node:test');
const { execFileSync } = require('node:child_process');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { changedFiles, classifyChangedFiles, classifyDiff, moonModOnlyChanges } = require('./development-ci-changes.cjs');

function writeCliVersion(fixture, version) {
  fs.mkdirSync(path.join(fixture, 'moonhub/cli'), { recursive: true });
  fs.writeFileSync(path.join(fixture, 'moonhub/moon.mod'), `name = "hackwaly/moonhub"\nversion = "${version}"\n`);
  fs.writeFileSync(path.join(fixture, 'moonhub/cli/version.mbt'), `const MODULE_VERSION = "${version}"\n`);
}

test('both Git diff queries disable rename detection for manifest changes', () => {
  const run = (_command, args) => {
    assert.ok(args.includes('--no-renames'));
    if (args[1] === '--name-only') return 'moon.mod\0';
    assert.equal(args.at(-1), 'moon.mod');
    return 'diff --git a/moon.mod b/moon.mod\n-version = "0.1.1"\n+version = "0.1.2"\n';
  };
  assert.equal(moonModOnlyChanges('base', 'head', run), true);
});

test('Git paths retain non-ASCII characters, spaces and newlines for job selection', () => {
  const fixture = fs.mkdtempSync(path.join(os.tmpdir(), 'moonhub-ci-paths-'));
  const run = (command, args, options) => execFileSync(command, args, { ...options, cwd: fixture });
  const git = (...args) => run('git', args, { encoding: 'utf8' }).trim();
  try {
    git('init', '-q');
    git('config', 'core.quotePath', 'true');
    git('config', 'diff.renames', 'true');
    writeCliVersion(fixture, '0.1.1');
    git('add', 'moonhub');
    const paths = ['moonhub/cli/登录.mbt', 'moonhub_server/web/a b.mbt', ' docs/guide.md'];
    if (process.platform !== 'win32') paths.push('moonhub_server/database/a\nb.mbt');
    for (const file of paths) {
      const base = git('write-tree');
      const target = path.join(fixture, file);
      fs.mkdirSync(path.dirname(target), { recursive: true });
      fs.writeFileSync(target, 'test\n');
      git('add', '--', file);
      const head = git('write-tree');
      assert.deepEqual(changedFiles(base, head, run), [file]);
      assert.deepEqual(classifyDiff(base, head, run), classifyChangedFiles([file]), file);
    }
    const base = git('write-tree');
    const moved = ['moonhub_server/database/登录 file.mbt', 'moonhub_domain/a b.mbt'];
    for (const [index, file] of moved.entries()) {
      fs.mkdirSync(path.dirname(path.join(fixture, file)), { recursive: true });
      git('mv', '--', paths[index], file);
    }
    const head = git('write-tree');
    assert.deepEqual(changedFiles(base, head, run).sort(), [...paths.slice(0, 2), ...moved].sort());
    assert.deepEqual(classifyDiff(base, head, run), {
      linux: true, postgres: true, frontend: true, windows: true, mooncakes: true,
    });
  } finally {
    fs.rmSync(fixture, { recursive: true, force: true });
  }
});

test('the checked tree must contain exactly the generated CLI version, even if the working tree is repaired', () => {
  const fixture = fs.mkdtempSync(path.join(os.tmpdir(), 'moonhub-ci-version-'));
  const run = (command, args, options) => execFileSync(command, args, { ...options, cwd: fixture, stdio: 'pipe' });
  const git = (...args) => run('git', args, { encoding: 'utf8' }).trim();
  try {
    git('init', '-q');
    git('config', 'core.autocrlf', 'false');
    writeCliVersion(fixture, '0.1.1');
    git('add', '.');
    const base = git('write-tree');
    const file = path.join(fixture, 'moonhub/cli/version.mbt');
    const manifest = path.join(fixture, 'moonhub/moon.mod');
    const version = '0.1.2-rc.1+build';
    for (const change of [
      () => fs.unlinkSync(file),
      () => fs.unlinkSync(manifest),
      () => fs.writeFileSync(file, 'const MODULE_VERSION = "0.1.1"\n'),
      () => fs.appendFileSync(file, 'const EXTRA = 1\n'),
      () => fs.appendFileSync(file, '\n'),
      () => fs.appendFileSync(manifest, 'version = "0.1.3"\n'),
    ]) {
      writeCliVersion(fixture, version);
      change();
      git('add', '-A');
      const head = git('write-tree');
      writeCliVersion(fixture, version);
      assert.throws(() => classifyDiff(base, head, run), /regenerate moonhub\/cli\/version\.mbt.*gen_version/);
    }
    git('add', '.');
    const synced = git('write-tree');
    fs.writeFileSync(file, 'uncommitted change\n');
    assert.deepEqual(classifyDiff(base, synced, run), {
      linux: false, postgres: false, frontend: false, windows: false, mooncakes: true,
    });
    for (const source of ['moonhub_server/database/query.mbt', 'moonhub/cli/auth.mbt']) {
      fs.mkdirSync(path.dirname(path.join(fixture, source)), { recursive: true });
      fs.writeFileSync(path.join(fixture, source), 'source\n');
      git('add', source);
      assert.deepEqual(classifyDiff(base, git('write-tree'), run), {
        ...classifyChangedFiles([source]), mooncakes: true,
      });
      git('read-tree', synced);
    }
    fs.appendFileSync(manifest, 'import { "moonbitlang/async@0.22.9" }\n');
    git('add', 'moonhub/moon.mod');
    assert.deepEqual(classifyDiff(base, git('write-tree'), run), {
      linux: true, postgres: true, frontend: true, windows: true, mooncakes: true,
    });
  } finally {
    fs.rmSync(fixture, { recursive: true, force: true });
  }
});

test('source areas select only their related jobs', () => {
  assert.deepEqual(classifyChangedFiles(['js/src/app.ts']), {
    linux: false, postgres: false, frontend: true, windows: false, mooncakes: false,
  });
  assert.deepEqual(classifyChangedFiles(['moonhub_server/database/postgres.mbt']), {
    linux: true, postgres: true, frontend: false, windows: false, mooncakes: false,
  });
  assert.deepEqual(classifyChangedFiles(['deploy/production-readiness.cjs']), {
    linux: true, postgres: true, frontend: false, windows: false, mooncakes: false,
  });
  assert.deepEqual(classifyChangedFiles(['deploy/production.sh']), {
    linux: true, postgres: false, frontend: false, windows: false, mooncakes: false,
  });
  assert.deepEqual(classifyChangedFiles(['docs/github-ci.md']), {
    linux: false, postgres: false, frontend: false, windows: false, mooncakes: false,
  });
  assert.deepEqual(classifyChangedFiles(['moonhub_server/web/views/repositories/list.mbt']), {
    linux: true, postgres: false, frontend: true, windows: false, mooncakes: false,
  });
  assert.deepEqual(classifyChangedFiles(['moonhub_server/pipeline/runtime/display.mbt']), {
    linux: true, postgres: false, frontend: true, windows: false, mooncakes: false,
  });
  assert.deepEqual(classifyChangedFiles(['deploy/base.Dockerfile']), {
    linux: true, postgres: true, frontend: true, windows: true, mooncakes: true,
  });
  assert.deepEqual(classifyChangedFiles(['scripts/development-ci-changes-test.cjs']), {
    linux: true, postgres: false, frontend: false, windows: false, mooncakes: false,
  });
  assert.deepEqual(classifyChangedFiles(['.github/workflows/development.yml']), {
    linux: true, postgres: false, frontend: false, windows: true, mooncakes: true,
  });
  for (const file of ['.github/workflows/frontend-checks.yml', '.github/actions/frontend-checks/action.yml']) {
    assert.deepEqual(classifyChangedFiles([file]), { linux: true, postgres: false, frontend: true, windows: false, mooncakes: false }, file);
  }
  assert.deepEqual(classifyChangedFiles(['.github/workflows/ci.yml']), {
    linux: true, postgres: false, frontend: false, windows: true, mooncakes: true,
  });
});

test('PostgreSQL fixture changes exercise the jobs that use them', () => {
  assert.deepEqual(classifyChangedFiles(['scripts/start-test-postgres.sh']), {
    linux: true, postgres: true, frontend: true, windows: false, mooncakes: false,
  });
  assert.deepEqual(classifyChangedFiles(['scripts/fixtures/postgres.cjs']), {
    linux: true, postgres: false, frontend: true, windows: false, mooncakes: false,
  });
});

test('server database changes run Linux and PostgreSQL', () => {
  assert.deepEqual(classifyChangedFiles(['moonhub_server/database/postgres.mbt']), {
    linux: true, postgres: true, frontend: false, windows: false, mooncakes: false,
  });
});

test('server Web changes run Linux and frontend checks without matching webhooks', () => {
  assert.deepEqual(classifyChangedFiles(['moonhub_server/web/views/repositories/browser.mbt']), {
    linux: true, postgres: false, frontend: true, windows: false, mooncakes: false,
  });
  assert.deepEqual(classifyChangedFiles(['moonhub_server/webhooks/moon.pkg']), {
    linux: true, postgres: false, frontend: false, windows: false, mooncakes: false,
  });
});

test('dependency changes in moon.mod run all consumers', () => {
  assert.deepEqual(classifyChangedFiles(['moon.mod'], { moonModDependencyChange: true }), {
    linux: true, postgres: true, frontend: true, windows: true, mooncakes: false,
  });
});

test('workspace module dependency changes run every consumer while version-only module bumps are skipped', () => {
  assert.deepEqual(classifyChangedFiles(['moonhub/moon.mod'], { moonModDependencyChange: true }), {
    linux: true, postgres: true, frontend: true, windows: true, mooncakes: true,
  });
  assert.deepEqual(classifyChangedFiles(['moonhub_shared_types/moon.mod'], { moonModDependencyChange: false }), {
    linux: false, postgres: false, frontend: false, windows: false, mooncakes: true,
  });
  assert.deepEqual(classifyChangedFiles(['moon.work'], { moonModDependencyChange: true }), {
    linux: true, postgres: true, frontend: true, windows: true, mooncakes: true,
  });
});

test('the classifier handles a merge-commit PR head and writes outputs for a version-only bump', () => {
  const fixture = fs.mkdtempSync(path.join(os.tmpdir(), 'moonhub-development-ci-'));
  const git = (...args) => execFileSync('git', args, { cwd: fixture, encoding: 'utf8' }).trim();
  try {
    git('init', '-q', '-b', 'development');
    git('config', 'user.name', 'Development CI test');
    git('config', 'user.email', 'development-ci@example.invalid');
    writeCliVersion(fixture, '0.1.1');
    git('add', 'moonhub');
    git('commit', '-qm', 'base');
    const base = git('rev-parse', 'HEAD');
    git('switch', '-q', '-c', 'pull-request');
    writeCliVersion(fixture, '0.1.2');
    git('commit', '-qam', 'bump package version');
    git('switch', '-q', 'development');
    git('merge', '--no-ff', '-qm', 'pull request merge', 'pull-request');
    const head = git('rev-parse', 'HEAD');
    const run = (command, args, options) => execFileSync(command, args, { ...options, cwd: fixture });
    const versionBump = {
      linux: false, postgres: false, frontend: false, windows: false, mooncakes: true,
    };
    assert.deepEqual(classifyDiff(base, head, run), versionBump);
    const cliOutput = execFileSync(process.execPath, [
      path.resolve(__dirname, 'development-ci-changes.cjs'), base, head,
    ], { cwd: fixture, encoding: 'utf8' });
    assert.equal(cliOutput, 'linux=false\npostgres=false\nfrontend=false\nwindows=false\nmooncakes=true\n');
    writeCliVersion(fixture, '0.1.3');
    git('commit', '-qam', 'another package version');
    fs.writeFileSync(path.join(fixture, 'README.md'), 'also changed\n');
    git('add', 'README.md');
    git('commit', '-qm', 'document the release');
    assert.deepEqual(classifyDiff(base, git('rev-parse', 'HEAD'), run), {
      linux: false, postgres: false, frontend: false, windows: false, mooncakes: true,
    });
    fs.mkdirSync(path.join(fixture, 'scripts'));
    fs.writeFileSync(path.join(fixture, 'scripts', 'ci-test.cjs'), 'test\n');
    git('add', 'scripts/ci-test.cjs');
    git('commit', '-qm', 'update CI test');
    assert.deepEqual(classifyDiff(base, git('rev-parse', 'HEAD'), run), {
      linux: true, postgres: false, frontend: false, windows: false, mooncakes: true,
    });
    fs.appendFileSync(path.join(fixture, 'moonhub/moon.mod'), 'import = { "moonbitlang/x@0.5.9" }\n');
    git('add', 'moonhub/moon.mod');
    git('commit', '-qm', 'change package dependencies');
    assert.deepEqual(classifyDiff(base, git('rev-parse', 'HEAD'), run), {
      linux: true, postgres: true, frontend: true, windows: true, mooncakes: true,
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

test('Windows CLI checks follow the client, its modules and the pinned test setup', () => {
  for (const file of [
    'moonhub/cli/auth.mbt', 'moonhub/cmd/moonhub/main.mbt', 'moonhub_shared_types/ids/id.mbt',
    'moonhub_api/v1/releases.mbt', 'moonhub_io/client/moon.pkg', 'moonhub_diff_protocol/types.mbt',
    'moonhub_domain/repositories.mbt', 'deploy/base.Dockerfile', 'scripts/cli-wasm-smoke.cjs',
    'scripts/test-windows-cli.ps1', 'scripts/resolve-dependencies.cjs', 'scripts/workspace-modules.cjs',
    'scripts/development-ci-changes.cjs',
  ]) assert.equal(classifyChangedFiles([file]).windows, true, file);
  for (const file of ['moonhub_server/web/moon.pkg', 'moonhub_runner/provider/windows.mbt', 'docs/cli.md']) {
    assert.equal(classifyChangedFiles([file]).windows, false, file);
  }
});
