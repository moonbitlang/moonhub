const assert = require('node:assert/strict');
const { readFileSync } = require('node:fs');
const { modules } = require('./workspace-modules.cjs');
const path = require('node:path');
const { execFileSync } = require('node:child_process');
const root = path.resolve(__dirname, '..');

const symbols = ['DbRow', 'DbParam', 'DbFromValue', 'DbRow::get_name', 'DbClient::batch_execute'];
for (const handle of ['DbClient', 'DbTransaction', 'DbReadSnapshot']) {
  for (const method of ['query_all', 'query_one', 'query_opt', 'execute']) {
    if (handle !== 'DbReadSnapshot' || method !== 'execute') symbols.push(handle + '::' + method);
  }
}

// Resolve each constructor by its declaration, even when other types use the same name.
function appErrorConstructors() {
  const file = 'moonhub_domain/errors.mbt';
  const lines = readFileSync(path.join(root, file), 'utf8').split('\n');
  const start = lines.findIndex(line => /\bsuberror AppError\s*\{/.test(line));
  assert.ok(start >= 0, 'Missing AppError declaration');
  const constructors = new Map();
  for (let i = start + 1; i < lines.length; i++) {
    const line = lines[i];
    if (/^\s*\}/.test(line)) {
      assert.ok(constructors.size, 'Missing AppError constructors');
      return constructors;
    }
    if (/^\s*(?:\/\/.*)?$/.test(line)) continue;
    const match = line.match(/^\s*([A-Z]\w*)\s*(?:\(.*\))?\s*(?:\/\/.*)?$/);
    assert.ok(match, 'Update AppError constructor detection for: ' + line);
    constructors.set('AppError::' + match[1], file + ':' + (i + 1) + ':' + (line.indexOf(match[1]) + 1));
  }
  throw new Error('Unterminated AppError declaration');
}

const constructors = appErrorConstructors();

// Moon marks test blocks even when they occur in a production source file.
function violations(symbol, refs) {
  const appError = constructors.has(symbol);
  if (!appError && !symbols.includes(symbol)) return [];
  const failures = [];
  for (const ref of refs) {
    const file = path.relative(root, ref.path).split(path.sep).join('/');
    if (appError) {
      if (ref.is_test) continue;
      if (/^moonhub_server\/database\/[^/]+\//.test(file)) {
        failures.push(file + ':' + ref.range + ' uses ' + symbol + ' in a database query package');
      }
      continue;
    }
    const database = file.startsWith('moonhub_server/database/');
    const driverTest = /^moonhub_server\/database\/[^/]+_wbtest\.mbt$/.test(file);
    const fixture = file.startsWith('moonhub_server/database/test_support/');
    if (database && (!ref.is_test || driverTest || fixture)) continue;
    failures.push(file + ':' + ref.range + ' uses ' + symbol + ' outside the database driver boundary');
  }
  return failures;
}

function inventory() {
  const failures = [];
  for (const [index, symbol] of [...symbols, ...constructors.keys()].entries()) {
    const lookup = constructors.has(symbol) ? ['--loc', constructors.get(symbol)] : [symbol];
    const args = ['ide', 'find-references', ...lookup, '--json'];
    if (index) args.push('--no-check');
    const refs = JSON.parse(execFileSync('moon', args, { cwd: root, encoding: 'utf8', maxBuffer: 8 * 1024 * 1024 }));
    failures.push(...violations(symbol, refs || []));
  }
  return failures;
}

function checkInterface(source) {
  return !/\b(DbRow|DbParam|DbFromValue|DbError|moondb|postgres|pgclient|pgpool|\w+_sql)\b/.test(source);
}

function forbiddenDependency(from, target, production) {
  const server = from.module === modules.server.name;
  if (target.module === modules.server.name && target.rel === 'database/test_support') {
    return production && !(server && ['test_support', 'web/testkit'].includes(from.rel));
  }
  if (server && from.rel === 'database') return false;
  if (server && from.rel === 'database/test_support') {
    if (target.module === modules.server.name) return target.rel !== 'database';
    return target.module === 'moonbit-community/postgres';
  }
  if (['moonbitstack/moondb', 'moonbit-community/postgres'].includes(target.module)) return true;
  return production && server && from.rel.startsWith('database/') &&
    target.module === modules.server.name &&
    !['database', 'pipeline/workflow', 'identity/model', 'repository/model', 'gitops/model'].includes(target.rel);
}

const workspace = new Set(Object.values(modules).map(module => module.name));

function checkDependencies(graph, backend) {
  const failures = [];
  for (const edge of graph.edges) {
    const production = edge.kinds.includes('source');
    const from = graph.nodes[edge.from];
    const target = graph.nodes[edge.to];
    if (workspace.has(from.module) && forbiddenDependency(from, target, production)) {
      failures.push(`${backend}: ${from.module}/${from.rel} must not import ${target.module}/${target.rel} in ${production ? 'production' : 'tests'}`);
    }
  }
  assert.deepEqual(failures, [], failures.join('\n'));
}

module.exports = { inventory, violations, checkInterface, checkDependencies };
