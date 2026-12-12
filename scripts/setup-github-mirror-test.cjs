const { test } = require('node:test');
const assert = require('node:assert/strict');
const { setup } = require('./setup-github-mirror.cjs');

const args = ['--repo', 'team/demo', '--branch', 'release/main'];
const source = 'a'.repeat(40);
const target = 'b'.repeat(40);

// Only allow reads. Include a second page on both sides and a distinct remote branch.
function preflight({ admin = true, can_write = true, items = [], branches, keys = [] } = {}) {
  return (command, argv) => {
    const [group, action] = argv;
    if (group === 'auth' && action === 'status') return '{}';
    if (command === 'gh' && group === 'api') {
      if (action === 'repos/team/demo') return JSON.stringify({ full_name: 'Team/Demo', permissions: { admin } });
      assert.ok(argv.includes('--paginate') && argv.includes('--slurp'));
      if (action === 'repos/team/demo/keys?per_page=100') return JSON.stringify([[], keys]);
      assert.equal(action, 'repos/team/demo/branches?per_page=100');
      return JSON.stringify([[{ name: 'other' }], branches ?? [{ name: 'release/main', commit: { sha: target } }]]);
    }
    assert.equal(command, 'moonhub');
    if (group === 'mirror' && action === 'list') return JSON.stringify({ can_write, items });
    assert.deepEqual([group, action], ['repo', 'log']);
    const first = argv[argv.indexOf('--page') + 1] === '1';
    assert.equal(argv[argv.indexOf('--ref') + 1], first ? 'refs/heads/release/main' : source);
    return JSON.stringify({ sha: source, items: [{ sha: first ? source : target }], has_more: first });
  };
}

test('default setup and explicit dry run follow paged history without writing', async () => {
  const result = await setup(args, preflight());
  assert.deepEqual(result, { mode: 'dry-run', repo: 'team/demo', branch: 'release/main', source, target,
    mirror: null, create: true, verifyHost: true, addKey: true, enable: true });
  assert.equal((await setup([...args, '--dry-run'], preflight({ branches: [] }))).target, null);
  await assert.rejects(setup([...args, '--dry-run', '--apply'], preflight()), /Usage/);
});

test('setup rejects insufficient rights, conflicting destinations and unsafe history before writes', async () => {
  const apply = options => setup([...args, '--apply'], preflight(options));
  await assert.rejects(apply({ admin: false }), /admin access/);
  await assert.rejects(apply({ can_write: false }), /write permission/);
  await assert.rejects(apply({ items: [{ url: 'ssh://git@github.com:22/Team/Demo.git', branch: null }] }), /Conflicting mirror/);
  await assert.rejects(apply({ keys: [{ title: 'MoonHub team/demo (release/main)' }] }), /deploy key/);
  await assert.rejects(apply({ branches: [{ name: 'release/main', commit: { sha: 'd'.repeat(40) } }] }), /diverged/);
});
