const path = require('node:path');
const { spawnSync } = require('node:child_process');

function resolveDependencies(root, run = spawnSync) {
  // Repeated transitive entries can exceed spawnSync's output buffer. Discard
  // the tree instead of capturing it, while retaining stderr for failures.
  const result = run('moon', ['tree', '--package'], {
    cwd: root, encoding: 'utf8', timeout: 120000,
    stdio: ['ignore', 'ignore', 'pipe'],
  });
  if (result.stderr) process.stderr.write(result.stderr);
  if (result.status !== 0) throw new Error(result.error?.message || 'MoonBit dependency resolution failed');
}
module.exports = { resolveDependencies };
if (require.main === module) {
  try { resolveDependencies(path.resolve(__dirname, '..')); }
  catch (error) { console.error(error.message); process.exitCode = 1; }
}
