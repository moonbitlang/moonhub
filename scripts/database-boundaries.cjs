const assert = require('node:assert/strict');
const { readFileSync } = require('node:fs');
const { modules } = require('./workspace-modules.cjs');
const path = require('node:path');
const { execFileSync } = require('node:child_process');
const root = path.resolve(__dirname, '..');

const symbols = ['Database::batch_execute'];
for (const handle of ['Database', 'DbTransaction', 'DbReadSnapshot']) {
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

// Resolve imported names at their use sites. Name-only lookups can select an
// unrelated workspace Row, or return no references for an external method.
const driverLocations = new Map();
for (const [symbol, file, token] of [
  ['Row', 'db_driver.mbt', '@pgclient.Row'],
  ['ToSql', 'db_driver.mbt', '@pgclient.ToSql'],
  ['Row::get_name', 'schema.mbt', '.get_name('],
]) {
  const source = 'moonhub_server/database/' + file;
  const lines = readFileSync(path.join(root, source), 'utf8').split('\n');
  const line = lines.findIndex(text => text.includes(token));
  assert.ok(line >= 0, 'Missing PostgreSQL reference for ' + symbol);
  const column = lines[line].indexOf(token) + token.indexOf('.') + 2;
  driverLocations.set(symbol, source + ':' + (line + 1) + ':' + column);
}

// Moon marks test blocks even when they occur in a production source file.
function violations(symbol, refs) {
  const appError = constructors.has(symbol);
  if (!appError && !symbols.includes(symbol) && !driverLocations.has(symbol)) return [];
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
  for (const [index, symbol] of [...symbols, ...driverLocations.keys(), ...constructors.keys()].entries()) {
    const location = constructors.get(symbol) ?? driverLocations.get(symbol);
    const lookup = location ? ['--loc', location] : [symbol];
    const args = ['ide', 'find-references', ...lookup, '--json'];
    if (index) args.push('--no-check');
    const refs = JSON.parse(execFileSync('moon', args, { cwd: root, encoding: 'utf8', maxBuffer: 8 * 1024 * 1024 }));
    if (location && driverLocations.has(symbol)) assert.ok(refs?.length, 'No references for ' + symbol);
    failures.push(...violations(symbol, refs || []));
  }
  return failures;
}

function checkInterface(source) {
  return !/\b(Row|ToSql|FromSql|ClientError|postgres|pgclient|pgpool|\w+_sql)\b/.test(source);
}

function forbiddenDependency(from, target, production) {
  const server = from.module === modules.server.name;
  if (target.module === modules.server.name && target.rel === 'database/test_support') {
    return production && !(server && ['test_support', 'web/testkit'].includes(from.rel));
  }
  if (server && from.rel === 'database') return false;
  if (server && from.rel === 'database/test_support') {
    if (target.module === modules.server.name) return target.rel !== 'database';
    return target.module === 'moonbit-community/postgres' && target.rel !== 'client';
  }
  if (target.module === 'moonbit-community/postgres') {
    return !(server && from.rel.startsWith('database/') && target.rel === 'client' && production);
  }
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
