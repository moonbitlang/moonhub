const assert = require('node:assert/strict');
const path = require('node:path');
const { violations, checkInterface, checkDependencies } = require('./database-boundaries.cjs');
const ref = file => ({ path: path.resolve(__dirname, '../moonhub_server', file), range: '2:4-2:11' });
const service = ref('identity/example.mbt');
assert.equal(violations('DbClient::execute', [service]).length, 1);
assert.equal(violations('DbTransaction::query_one', [service, service]).length, 2);
assert.deepEqual(violations('DbRow::get_name', [
  { ...service, is_test: true }, ref('database/identity/user.mbt'),
  ref('test_support/fixtures.mbt'), ref('web/testkit/web.mbt'),
]), []);
assert.equal(violations('DbParam', [ref('test_support/nested/file.mbt')]).length, 1);
assert.deepEqual(violations('DiffExecutor::execute', [ref('gitops/structured_diff.mbt')]), []);
assert.equal(checkInterface('pub fn list() -> Array[@database.DbRow]'), false);
assert.equal(checkInterface('pub let running_attempt_sql : String'), false);

const query = ref('database/identity/user.mbt');
assert.equal(violations('AppError::Unauthorized', [query]).length, 1);
assert.deepEqual(violations('AppError::BadRequest', [
  service, ref('database/client.mbt'), { ...query, is_test: true },
]), []);

const server = rel => ({ module: 'hackwaly/moonhub_server', rel });
function graph(from, target, kinds = ['source']) {
  return {
    status: 'success', version: 3, root: [0],
    nodes: [from, target], edges: [{ from: 0, to: 1, kinds }],
  };
}
const mail = server('database/mail');
for (const rel of ['identity', 'database/runtime', 'web', 'web/model']) {
  assert.throws(() => checkDependencies(graph(mail, server(rel)), 'native'), /must not import/);
}
for (const rel of ['database', 'identity/model', 'pipeline/workflow']) {
  checkDependencies(graph(mail, server(rel)), 'native');
}
for (const module of ['moonbitstack/moondb', 'moonbit-community/postgres']) {
  const driver = { module, rel: '' };
  checkDependencies(graph(server('database'), driver), 'native');
  checkDependencies(graph(server('identity'), driver, ['whitebox-test']), 'native');
  for (const backend of ['native', 'js']) {
    for (const from of [server('web/client'), mail, { module: 'hackwaly/moonhub', rel: 'database' }]) {
      assert.throws(() => checkDependencies(graph(from, driver, ['whitebox-test', 'source']), backend), /must not import/);
    }
  }
}

// Exercise the actual entry point so disconnected policy checks cannot pass.
if (require.main === module) {
  const childProcess = require('node:child_process');
  const original = childProcess.execFileSync;
  try {
    for (const backend of ['native', 'js']) {
      childProcess.execFileSync = (command, args) => {
        assert.equal(command, 'moon');
        assert.equal(args[0], 'tree');
        return JSON.stringify(args.includes(backend)
          ? graph(server('web/client'), { module: 'moonbitstack/moondb', rel: '' })
          : { status: 'success', version: 3, root: [], nodes: [], edges: [] });
      };
      assert.throws(() => require('./check-package-boundaries.cjs'),
        new RegExp(backend + ': .*web/client must not import moonbitstack/moondb'));
    }
  } finally {
    childProcess.execFileSync = original;
  }
}
