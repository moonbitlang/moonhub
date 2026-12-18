const assert = require('node:assert/strict');
const path = require('node:path');
const { violations, checkInterface, forbiddenDependency } = require('./database-boundaries.cjs');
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
for (const rel of ['identity', 'database/runtime', 'web']) {
  assert.equal(forbiddenDependency('database/mail', { module: 'hackwaly/moonhub_server', rel }), true);
}
assert.equal(forbiddenDependency('web', { module: 'moonbitstack/moondb' }), true);
