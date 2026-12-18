const path = require('node:path');
const { execFileSync } = require('node:child_process');
const root = path.resolve(__dirname, '..');

const symbols = ['DbRow', 'DbParam', 'DbRow::get_name', 'DbClient::batch_execute'];
for (const handle of ['DbClient', 'DbTransaction', 'DbReadSnapshot']) {
  for (const method of ['query_all', 'query_one', 'query_opt', 'execute']) {
    if (handle !== 'DbReadSnapshot' || method !== 'execute') symbols.push(handle + '::' + method);
  }
}

// Moon marks test blocks even when they occur in a production source file.
function violations(symbol, refs) {
  if (!symbols.includes(symbol)) return [];
  const failures = [];
  for (const ref of refs) {
    const file = path.relative(root, ref.path).split(path.sep).join('/');
    if (ref.is_test || /^moonhub_server\/(database\/|(?:test_support|web\/testkit)\/[^/]+$)/.test(file)) continue;
    failures.push(file + ':' + ref.range + ' uses ' + symbol + ' outside database');
  }
  return failures;
}

function inventory() {
  const failures = [];
  for (const [index, symbol] of symbols.entries()) {
    const args = ['ide', 'find-references', symbol, '--json'];
    if (index) args.push('--no-check');
    const refs = JSON.parse(execFileSync('moon', args, { cwd: root, encoding: 'utf8', maxBuffer: 8 * 1024 * 1024 }));
    failures.push(...violations(symbol, refs || []));
  }
  return failures;
}

function checkInterface(source) {
  return !/\b(DbRow|DbParam|DbFromValue|\w+_sql)\b/.test(source);
}

function forbiddenDependency(from, target) {
  if (from === 'database') return false;
  if (['moonbitstack/moondb', 'moonbit-community/postgres'].includes(target.module)) return true;
  return from.startsWith('database/') && target.module === 'hackwaly/moonhub_server' &&
    !['database', 'pipeline/workflow'].includes(target.rel) && !target.rel.endsWith('/model');
}

module.exports = { inventory, violations, checkInterface, forbiddenDependency };
