const { spawnSync } = require('node:child_process');
const path = require('node:path');
const { nativePackageSelectors } = require('./self-check.cjs');

const modules = new Set([
  'moonhub_server', 'moonhub', 'moonhub_shared', 'moonhub_runner',
  'moonhub_runner_runtime', 'moonhub_runner_protocol',
]);

function main(moduleName, update = false) {
  if (!modules.has(moduleName)) {
    throw new Error(`Usage: node scripts/test-module.cjs <${[...modules].join('|')}> [--update]`);
  }
  const root = path.resolve(__dirname, '..');
  const selectors = nativePackageSelectors(root, moduleName);
  const result = spawnSync('moon', [
    '-C', moduleName, 'test', '--target', 'native', '--strip', '--deny-warn',
    ...(update ? ['--update'] : []),
    '-p', ...selectors,
  ], { cwd: root, stdio: 'inherit' });
  if (result.error) throw result.error;
  process.exitCode = result.status ?? 1;
}

if (require.main === module) {
  try {
    const args = process.argv.slice(2);
    const update = args.includes('--update');
    const moduleName = args.find(arg => arg !== '--update');
    main(moduleName, update);
  }
  catch (error) {
    console.error(error.message);
    process.exitCode = 1;
  }
}

module.exports = { main, modules };
