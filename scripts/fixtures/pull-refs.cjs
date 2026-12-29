const assert = require('node:assert/strict');
const { execFileSync } = require('node:child_process');

// Give each ref a distinct commit outside the cloned branch history. Only the
// fixture setup touches the bare repository. All client operations use origin.
async function verifyPullRefs(gitDir, read, deniedPush) {
  const server = (...args) => execFileSync('git', [
    '--git-dir=' + gitDir, '-c', 'user.name=PR fixture', '-c', 'user.email=pr@example.invalid', ...args,
  ], { encoding: 'utf8', timeout: 30000 }).trim();
  const base = server('rev-parse', 'refs/heads/master');
  const tree = server('rev-parse', base + '^{tree}');
  const head = server('commit-tree', tree, '-p', base, '-m', 'PR head');
  const merge = server('commit-tree', tree, '-p', base, '-p', head, '-m', 'Test merge');
  const archived = server('commit-tree', tree, '-p', base, '-m', 'Archived revision');
  const refs = { 'refs/pull/42/head': head, 'refs/pull/42/merge': merge };
  for (const [ref, sha] of Object.entries(refs)) server('update-ref', ref, sha, '');
  server('update-ref', 'refs/moonhub/archive/' + archived, archived, '');

  const listed = await read('ls-remote', 'origin');
  assert.doesNotMatch(listed, /refs\/moonhub\//);
  assert.ok(!listed.includes(archived));
  for (const [ref, sha] of Object.entries(refs)) {
    assert.ok(listed.split('\n').includes(sha + '\t' + ref), 'missing ' + ref);
    await read('fetch', '--no-tags', 'origin', ref);
    assert.equal(await read('rev-parse', 'FETCH_HEAD^{commit}'), sha);
  }

  const before = server('for-each-ref', 'refs/pull/');
  for (const spec of ['HEAD:refs/pull/43/head', '+HEAD:refs/pull/42/head', ':refs/pull/42/merge']) {
    const error = await deniedPush(spec);
    assert.match(error, /remote rejected|remote ref does not exist/, error);
    assert.equal(server('for-each-ref', 'refs/pull/'), before);
  }
}

module.exports = { verifyPullRefs };
