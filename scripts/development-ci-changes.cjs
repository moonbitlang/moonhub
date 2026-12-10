const { execFileSync } = require('node:child_process');

function changedFiles(base, head, run = execFileSync) {
  return run('git', ['diff', '--name-only', base, head], { encoding: 'utf8' })
    .trim().split('\n').filter(Boolean);
}

function moonModOnlyChanges(base, head, run = execFileSync) {
  const paths = changedFiles(base, head, run);
  if (!paths.includes('moon.mod')) return false;
  const diff = run('git', ['diff', '--unified=0', base, head, '--', 'moon.mod'], { encoding: 'utf8' });
  const edits = diff.split('\n').filter(line => /^[+-]/.test(line) && !line.startsWith('+++') && !line.startsWith('---'));
  const removed = edits.filter(line => /^-\s*version\s*=/.test(line));
  const added = edits.filter(line => /^\+\s*version\s*=/.test(line));
  return edits.length === 2 && removed.length === 1 && added.length === 1;
}

function matchesPath(file, prefixes, exactPaths = []) {
  return exactPaths.includes(file) || prefixes.some(prefix => file.startsWith(prefix));
}

function classifyChangedFiles(files, { moonModDependencyChange = false } = {}) {
  const source = files.filter(file => file !== 'moon.mod');
  const moonBitSource = /(^|\/)(?:[^/]+\.(?:mbt|mbti|mbt\.md)|moon\.pkg(?:\.json)?)$/;
  const linuxDirectories = [
    '.github/workflows/', '.githooks/', 'cmd/', 'cli/', 'collaboration/', 'database/', 'db/',
    'deploy/', 'diff/', 'domain/', 'filelock/', 'gitops/', 'identity/', 'pipeline/',
    'repository/', 'runner/', 'scripts/', 'web/',
  ];
  const linuxRootFiles = [
    'management.mbt', 'management_wbtest.mbt', 'provider_cli.mbt', 'provider_cli_wbtest.mbt',
    'ssh.mbt', 'ssh_wbtest.mbt', 'moonhub.mbt', 'moonhub_wbtest.mbt', 'moon.pkg', 'moon.pkg.json',
  ];
  const postgresDirectories = ['database/', 'db/'];
  const frontendDirectories = ['js/', 'web/', 'assets/'];
  const frontendWorkflow = ['.github/workflows/frontend-checks.yml'];
  const managedImageDirectories = [
    'deploy/', 'filelock/', 'pipeline/', 'provider/', 'runner/', 'cmd/moonhub-runner/',
  ];
  const managedImageFiles = [
    'Dockerfile', '.github/workflows/ci.yml', '.github/workflows/managed-dind-images.yml',
    'scripts/managed-images-ci.sh', 'scripts/managed-runner-smoke.cjs',
    'scripts/build-production-images.sh', 'scripts/docker-smoke.sh',
    'scripts/production-dind-test.cjs', 'scripts/production-managed-dind-test.cjs',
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
      matchesPath(file, postgresDirectories, ['scripts/postgres-backend-test.sh'])),
    frontend: moonModDependencyChange || source.some(file =>
      matchesPath(file, frontendDirectories, frontendWorkflow)),
    managedImages: moonModDependencyChange || source.some(file =>
      matchesPath(file, managedImageDirectories, managedImageFiles)),
  };
}

function classifyDiff(base, head, run = execFileSync) {
  const files = changedFiles(base, head, run);
  const versionOnlyMoonMod = moonModOnlyChanges(base, head, run);
  return classifyChangedFiles(files, {
    moonModDependencyChange: files.includes('moon.mod') && !versionOnlyMoonMod,
  });
}

if (require.main === module) {
  const [base, head] = process.argv.slice(2);
  if (!base || !head) throw new Error('Usage: development-ci-changes.cjs BASE_SHA HEAD_SHA');
  const result = classifyDiff(base, head);
  for (const [name, enabled] of Object.entries(result)) console.log(`${name}=${enabled}`);
}

module.exports = { changedFiles, classifyChangedFiles, classifyDiff, moonModOnlyChanges };
