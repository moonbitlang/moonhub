const assert = require('node:assert/strict');
const os = require('node:os');
const { spawnSync } = require('node:child_process');
const { test } = require('node:test');
const { resolveDependencies } = require('./resolve-dependencies.cjs');

test('dependency resolution checks every workspace module', () => {
  const root = os.tmpdir();
  const commands = [];
  resolveDependencies(root, (command, args, options) => {
    commands.push([command, args, options]);
    return { status: 0 };
  });
  assert.deepEqual(commands.map(([command, args]) => [command, args]), [
    ['moon', ['-C', 'moonhub_server', 'tree', '--package']],
    ['moon', ['-C', 'moonhub', 'tree', '--package']],
    ['moon', ['-C', 'moonhub_shared', 'tree', '--package']],
    ['moon', ['-C', 'moonhub_runner', 'tree', '--package']],
    ['moon', ['-C', 'moonhub_runner_runtime', 'tree', '--package']],
    ['moon', ['-C', 'moonhub_runner_protocol', 'tree', '--package']],
  ]);
  assert.ok(commands.every(([, , options]) => options.cwd === root));
});

test('resolver failures stop without attempting to migrate dependencies', () => {
  let calls = 0;
  assert.throws(() => resolveDependencies(os.tmpdir(), () => {
    calls++;
    return { status: 1, stderr: 'moon.mod.json is no longer supported' };
  }), /resolution failed/);
  assert.equal(calls, 1);
  assert.throws(() => resolveDependencies(os.tmpdir(), () => ({
    status: null, error: new Error('spawn moon ENOENT'),
  })), /spawn moon ENOENT/);
});

test('dependency tree output can exceed the child process capture limit', () => {
  resolveDependencies(os.tmpdir(), (_command, _args, options) => spawnSync(
    process.execPath, ['-e', "process.stdout.write('x'.repeat(2 * 1024 * 1024))"], options,
  ));
});
