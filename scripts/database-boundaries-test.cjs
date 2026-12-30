const assert = require('node:assert/strict');
const path = require('node:path');
const { violations, checkInterface, checkDependencies } = require('./database-boundaries.cjs');
const ref = file => ({ path: path.resolve(__dirname, '../moonhub_server', file), range: '2:4-2:11' });
const service = ref('identity/example.mbt');
assert.equal(violations('Database::execute', [service]).length, 1);
assert.equal(violations('DbTransaction::query_one', [service, service]).length, 2);
assert.deepEqual(violations('Row::get_name', [
  ref('database/identity/user.mbt'), ref('database/test_support/mail.mbt'),
  { ...ref('database/schema_wbtest.mbt'), is_test: true },
  { ...ref('database/test_support/setup.mbt'), is_test: true },
]), []);
for (const file of ['identity/example.mbt', 'mail/mail_test.mbt', 'web/context/errors_wbtest.mbt',
  'test_support/fixtures.mbt', 'web/testkit/web.mbt', 'database/mail/mail_test.mbt']) {
  for (const symbol of ['Database::query_one', 'DbTransaction::execute', 'DbReadSnapshot::query_all',
    'Database::batch_execute', 'Row::get_name', 'ToSql', 'Row']) {
    assert.equal(violations(symbol, [{ ...ref(file), is_test: true }]).length, 1);
  }
}
for (const file of ['test_support/fixtures.mbt', 'web/testkit/web.mbt']) {
  assert.equal(violations('Database::execute', [ref(file)]).length, 1);
}
for (const type of ['@client.ToSql', '@client.FromSql', '@client.ClientError', '@pgclient.Row']) {
  assert.equal(checkInterface('pub fn fixture() -> ' + type), false);
}
assert.equal(checkInterface('import { "moonbit-community/postgres/client" }'), false);
assert.equal(checkInterface('pub async fn state(@database.Database) -> String'), true);
assert.equal(violations('ToSql', [ref('test_support/nested/file.mbt')]).length, 1);
assert.deepEqual(violations('DiffExecutor::execute', [ref('gitops/structured_diff.mbt')]), []);
assert.equal(checkInterface('pub fn list() -> Array[@client.Row]'), false);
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
for (const module of ['moonbit-community/postgres']) {
  const driver = { module, rel: '' };
  checkDependencies(graph(server('database'), driver), 'native');
  for (const kind of ['whitebox-test', 'blackbox-test']) {
    for (const from of ['identity', 'web/context', 'test_support', 'web/testkit']) {
      assert.throws(() => checkDependencies(graph(server(from), driver, [kind]), 'native'), /must not import/);
    }
  }
  for (const backend of ['native', 'js']) {
    for (const from of [server('web/client'), mail, { module: 'hackwaly/moonhub', rel: 'database' }]) {
      assert.throws(() => checkDependencies(graph(from, driver, ['whitebox-test', 'source']), backend), /must not import/);
    }
  }
}

const fixtures = server('database/test_support');
for (const from of ['identity', 'database', 'database/mail', 'web/context', 'web/testkit/page', 'web/testkit/browser', 'web/testkit/repository', 'web/testkit/http']) {
  assert.throws(() => checkDependencies(graph(server(from), fixtures), 'native'), /must not import/);
  checkDependencies(graph(server(from), fixtures, ['whitebox-test']), 'native');
  assert.throws(() => checkDependencies(graph(server(from), fixtures, ['source', 'whitebox-test']), 'native'), /must not import/);
}
for (const from of ['test_support', 'web/testkit']) {
  checkDependencies(graph(server(from), fixtures), 'native');
  assert.throws(() => checkDependencies(graph(fixtures, server(from)), 'native'), /must not import/);
}
for (const source of [mail, fixtures]) {
  checkDependencies(graph(source, { module: 'moonbit-community/postgres', rel: 'client' }), 'native');
  assert.throws(() => checkDependencies(graph(source, { module: 'moonbit-community/postgres', rel: 'pgpool' }), 'native'), /must not import/);
}
assert.throws(() => checkDependencies(graph(fixtures, server('identity')), 'native'), /must not import/);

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
          ? graph(server('web/client'), { module: 'moonbit-community/postgres', rel: '' })
          : { status: 'success', version: 3, root: [], nodes: [], edges: [] });
      };
      assert.throws(() => require('./check-package-boundaries.cjs'),
        new RegExp(backend + ': .*web/client must not import moonbit-community/postgres'));
    }
  } finally {
    childProcess.execFileSync = original;
  }
}
