const { execFileSync } = require('node:child_process');
const { moduleVersion } = require('./check-mooncakes-version.cjs');
const { dependencies, modules, published } = require('./workspace-modules.cjs');

const cliManifest = `${modules.cli.directory}/moon.mod`;
const cliVersion = `${modules.cli.directory}/cli/version.mbt`;

function checkCliVersion(head, run) {
  // A local build can regenerate version.mbt and hide an incomplete commit.
  const read = file => run('git', ['cat-file', 'blob', `${head}:${file}`], { encoding: 'utf8' });
  try {
    const { version } = moduleVersion(read(cliManifest), modules.cli.name);
    if (read(cliVersion) !== `const MODULE_VERSION = "${version}"\n`) {
      throw new Error(`Expected exactly the generated constant for ${version}`);
    }
  } catch (cause) {
    throw new Error(`Check ${cliManifest} and regenerate ${cliVersion} with ` +
      `moonx moonbit-community/gen_version@0.0.3 -i ${cliManifest} -o ${cliVersion}`, { cause });
  }
}

function changedFiles(base, head, run = execFileSync) {
  return run('git', ['diff', '--name-only', '--no-renames', '-z', base, head], { encoding: 'utf8' })
    .split('\0').filter(Boolean);
}

function moonModOnlyChanges(base, head, run = execFileSync, paths = changedFiles(base, head, run)) {
  const manifests = paths.filter(file => file === 'moon.mod' || file.endsWith('/moon.mod'));
  if (!manifests.length) return false;
  const diff = run('git', ['diff', '--unified=0', '--no-renames', base, head, '--', ...manifests], { encoding: 'utf8' });
  const files = diff.split(/^diff --git /m).slice(1);
  return files.length === manifests.length && files.every(file => {
    const edits = file.split('\n').filter(line => /^[+-]/.test(line) && !line.startsWith('+++') && !line.startsWith('---'));
    const removed = edits.filter(line => /^-\s*version\s*=/.test(line));
    const added = edits.filter(line => /^\+\s*version\s*=/.test(line));
    return edits.length === 2 && removed.length === 1 && added.length === 1;
  });
}

function matchesPath(file, prefixes, exactPaths = []) {
  return exactPaths.includes(file) || prefixes.some(prefix => file.startsWith(prefix));
}

function classifyChangedFiles(files, { moonModDependencyChange = false } = {}) {
  const source = files.filter(file => file !== 'moon.mod' && !file.endsWith('/moon.mod'));
  const moonBitSource = /(^|\/)(?:[^/]+\.(?:mbt|mbti|mbt\.md)|moon\.pkg(?:\.json)?)$/;
  const linuxDirectories = [
    '.github/workflows/', '.github/actions/', '.githooks/',
    ...Object.values(modules).map(({ directory }) => directory + '/'),
    'db/', 'deploy/', 'scripts/',
  ];
  const linuxRootFiles = ['moon.work'];
  const cliDirectories = ['cli', ...dependencies.cli].map(key => modules[key].directory + '/');
  const mooncakesDirectories = [...Object.values(published).map(({ directory }) => directory + '/'), 'skills/moonhub/'];
  const mooncakesInputs = [
    'moon.work', '.gitignore', '.moonignore', 'README.md', 'skills/moonhub.version',
    '.github/workflows/development.yml', '.github/workflows/release.yml', '.github/workflows/ci.yml',
    'deploy/base.Dockerfile', 'deploy/install-moonbit.sh', 'deploy/mooncakes-release.sh',
    'scripts/check-mooncakes-version.cjs', 'scripts/check-mooncakes-skill-version.cjs',
    'scripts/check-mooncakes-packages.cjs', 'scripts/github-release.cjs', 'scripts/workspace-modules.cjs',
    'scripts/development-ci-changes.cjs',
  ];
  const windowsInputs = [
    '.github/workflows/development.yml', '.github/workflows/ci.yml', 'deploy/base.Dockerfile',
    'scripts/test-windows-cli.ps1', 'scripts/cli-wasm-smoke.cjs', 'scripts/fixtures/cli-wasm-server.cjs', 'scripts/resolve-dependencies.cjs',
    'scripts/workspace-modules.cjs', 'scripts/development-ci-changes.cjs',
  ];
  const postgresDirectories = ['moonhub_server/database/', 'db/'];
  const postgresInputs = [
    'deploy/base.Dockerfile', 'deploy/postgres-client.cjs', 'deploy/upgrade-identity.cjs',
    'deploy/pr-sha-inventory.cjs', 'deploy/production-provider-state.cjs',
    'deploy/production-runner-state.cjs', 'deploy/production-readiness.cjs',
    'deploy/active-attempts.cjs', 'scripts/postgres-backend-test.sh',
    'scripts/start-test-postgres.sh',
  ];
  const frontendDirectories = [
    'moonhub_shared_types/', 'moonhub_domain/', 'moonhub_diff_protocol/',
    'moonhub_server/web/', 'moonhub_server/pipeline/runtime/', 'js/',
  ];
  const frontendWorkflow = [
    '.github/workflows/frontend-checks.yml', '.github/actions/frontend-checks/action.yml',
    'deploy/base.Dockerfile', 'scripts/fixtures/postgres.cjs', 'scripts/start-test-postgres.sh',
  ];
  const documentationOnly = /^(?:docs\/|README(?:\.[^/]+)?$|LICENSE(?:\.[^/]+)?$|CHANGELOG(?:\.[^/]+)?$|\.github\/[^/]+$)/;

  const hasMoonBitSource = source.some(file => moonBitSource.test(file));
  const hasUnclassifiedFile = source.some(file => !documentationOnly.test(file) &&
    !matchesPath(file, linuxDirectories, linuxRootFiles) &&
    !matchesPath(file, frontendDirectories, frontendWorkflow));
  return {
    linux: moonModDependencyChange || hasMoonBitSource || hasUnclassifiedFile ||
      source.some(file => matchesPath(file, linuxDirectories, linuxRootFiles)),
    postgres: moonModDependencyChange || source.some(file =>
      matchesPath(file, postgresDirectories, postgresInputs)),
    frontend: moonModDependencyChange || source.some(file =>
      matchesPath(file, frontendDirectories, frontendWorkflow)),
    windows: moonModDependencyChange || source.some(file =>
      matchesPath(file, cliDirectories, windowsInputs)),
    mooncakes: files.some(file => matchesPath(file, mooncakesDirectories, mooncakesInputs)),
  };
}

function classifyDiff(base, head, run = execFileSync) {
  checkCliVersion(head, run);
  const files = changedFiles(base, head, run);
  const versionOnlyMoonMod = moonModOnlyChanges(base, head, run, files);
  const hasMoonManifest = files.some(file => file === 'moon.mod' || file.endsWith('/moon.mod'));
  const workspaceChange = files.includes('moon.work');
  const sources = versionOnlyMoonMod && files.includes(cliManifest)
    ? files.filter(file => file !== cliVersion) : files;
  return classifyChangedFiles(sources, {
    moonModDependencyChange: (hasMoonManifest && !versionOnlyMoonMod) || workspaceChange,
  });
}

if (require.main === module) {
  const [base, head] = process.argv.slice(2);
  if (!base || !head) throw new Error('Usage: development-ci-changes.cjs BASE_SHA HEAD_SHA');
  const result = classifyDiff(base, head);
  for (const [name, enabled] of Object.entries(result)) console.log(`${name}=${enabled}`);
}

module.exports = { changedFiles, classifyChangedFiles, classifyDiff, moonModOnlyChanges };
