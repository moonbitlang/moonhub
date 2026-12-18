const path = require('node:path');
const { spawnSync } = require('node:child_process');
const { directories: modules } = require('./workspace-modules.cjs');

function resolveDependencies(root, run = spawnSync) {
  // Repeated transitive entries can exceed spawnSync's output buffer. Discard
  // the tree instead of capturing it, while retaining stderr for failures.
  for (const module of modules) {
    const result = run('moon', ['-C', module, 'tree', '--package'], {
      cwd: root, encoding: 'utf8', timeout: 120000,
      stdio: ['ignore', 'ignore', 'pipe'],
    });
    if (result.stderr) process.stderr.write(result.stderr);
    if (result.status !== 0) {
      throw new Error(result.error?.message || `MoonBit dependency resolution failed for ${module}`);
    }
  }
}
module.exports = { resolveDependencies };
if (require.main === module) {
  try { resolveDependencies(path.resolve(__dirname, '..')); }
  catch (error) { console.error(error.message); process.exitCode = 1; }
}
