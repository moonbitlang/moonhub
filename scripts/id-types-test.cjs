const assert = require('node:assert/strict');
const { spawnSync } = require('node:child_process');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { test } = require('node:test');

test('resource IDs, repository numbers and edit revisions cannot be interchanged', t => {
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
  for (const [source, target, sourceTag, targetTag] of [
    ['AttemptId', 'RunId', 'AttemptTag', 'RunTag'],
    ['IssueNumber', 'RunNumber', 'IssueNumberTag', 'RunNumberTag'],
    ['RunId', 'RunNumber', 'RunTag', 'RunNumberTag'],
    ['PublicRunId', 'RunId', 'PublicRunTag', 'RunTag'],
    ['RunId', 'JobId', 'RunTag', 'JobTag'],
    ['UserId', 'IssueId', 'UserTag', 'IssueTag'],
    ['IssueEditVersion', 'MergeEditVersion', 'IssueEditTag', 'MergeEditTag'],
  ]) {
    fs.writeFileSync(path.join(root, 'ids', 'invalid_test.mbt'), `///|
test "wrong resource type" {
  let input : @ids.${source} = @ids.${source}::new(1L)
  let result : @ids.${target} = input
  ignore(result)
}
`);
    const result = check();
    assert.equal(result.status, 1, result.stderr);
    assert.match(result.stderr, /invalid_test\.mbt/);
    assert.ok(result.stderr.includes(sourceTag) && result.stderr.includes(targetTag), result.stderr);
  }
});
