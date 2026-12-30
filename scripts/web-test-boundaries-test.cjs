const assert = require('node:assert/strict');
const { modules } = require('./workspace-modules.cjs');
const { webTestViolations } = require('./web-test-boundaries.cjs');

function violations(names, kinds) {
  return webTestViolations({
    root: [0],
    nodes: names.map(rel => ({ module: modules.server.name, rel })),
    edges: kinds.map((kind, from) => ({ from, to: from + 1, kinds: [kind] })),
  });
}

for (const target of ['web/testkit', 'web/testkit/http', 'web/testkit/page']) {
  assert.equal(violations(['web/views/auth', target], ['source']).length, 1);
  assert.deepEqual(violations(['web/views/auth', target], ['whitebox-test']), []);
}
for (const start of ['web/views/auth', 'web/api/native', 'web/testkit/page']) {
  assert.equal(violations([start, 'web'], ['whitebox-test']).length, 1);
  assert.equal(violations([start, 'web/testkit', 'web'], ['whitebox-test', 'source']).length, 1);
  assert.deepEqual(violations([start, 'web/context', 'web'], ['source', 'whitebox-test']), []);
}
for (const [start, end] of [
  ['web/views/account', 'web/views/auth'],
  ['web/api/native', 'web/api/github'],
  ['web/testkit/browser', 'web/views/repositories'],
]) {
  assert.equal(violations([start, 'web/testkit', end], ['whitebox-test', 'source']).length, 1);
}
assert.deepEqual(violations(['web', 'web/views/auth'], ['source']), []);
