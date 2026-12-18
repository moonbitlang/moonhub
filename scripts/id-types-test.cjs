const assert = require('node:assert/strict');
const { spawnSync } = require('node:child_process');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { test } = require('node:test');

test('a run cannot be identified by an attempt ID', t => {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'moonhub-id-types-'));
  t.after(() => fs.rmSync(root, { recursive: true, force: true }));
  const source = path.join(__dirname, '../moonhub_shared_types');
  fs.copyFileSync(path.join(source, 'moon.mod'), path.join(root, 'moon.mod'));
  fs.cpSync(path.join(source, 'ids'), path.join(root, 'ids'), { recursive: true });
  const check = () => spawnSync('moon', ['check', '--deny-warn'], {
    cwd: root, encoding: 'utf8', timeout: 30000,
  });
  const baseline = check();
  assert.equal(baseline.status, 0, baseline.stderr);
  fs.writeFileSync(path.join(root, 'ids', 'invalid_test.mbt'), `///|
test "attempt identifiers cannot identify runs" {
  let attempt : @ids.AttemptId = @ids.AttemptId::new(1L)
  let run : @ids.RunId = attempt
  ignore(run)
}
`);
  const result = check();
  assert.equal(result.status, 1, result.stderr);
  assert.match(result.stderr, /invalid_test\.mbt[\s\S]*AttemptTag[\s\S]*RunTag/);
});
