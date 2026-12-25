import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import { ActionRuntime, execute } from './runtime.mjs';
import { validRelative, environment } from './platform.mjs';

const windows = process.platform === 'win32';
async function fixture(run) {
  const root = await fs.mkdtemp(path.join(os.tmpdir(), 'moonhub Windows actions '));
  const workspace = path.join(root, 'workspace'), temp = path.join(root, 'temp');
  await fs.mkdir(workspace); await fs.mkdir(temp);
  const runtime = new ActionRuntime({ workspace, temp, repository: 'test/probe', sha: 'a'.repeat(40), server: 'https://moonhub.example',
    node20: path.resolve('.tmp/windows-runner/bin/node20.exe'), node24: process.execPath });
  try { await run(runtime, root); }
  finally { await fs.rm(root, { recursive: true, force: true }); }
}

test('Windows PowerShell defaults, exit codes and case-insensitive PATH exports', { skip: !windows }, async () => {
  await fixture(async runtime => {
    assert.equal(runtime.context().runner.os, 'Windows');
    assert.equal((await runtime.script("'answer=42' | Out-File -FilePath $env:GITHUB_OUTPUT -Append -Encoding utf8")).outputs.answer, '42');
    assert.equal((await runtime.script("Write-Error 'expected failure'")).code, 1);
    assert.equal((await runtime.script('cmd /c exit 7')).code, 7);
    for (const code of [256, 259, -256, -2146233082, -1073741819, -2147483648, 2147483647]) {
      assert.equal((await runtime.script('exit ' + code, 'pwsh')).code, code);
    }
    const result = await runtime.script("'Path=custom' | Out-File -FilePath $env:GITHUB_ENV -Append -Encoding utf8");
    assert.equal(result.code, 0);
    assert.equal(runtime.state.env.PATH, 'custom');
    assert.deepEqual(Object.keys(environment({Path:'a'}, {PATH:'b'})), ['PATH']);
    assert.equal(environment({Path:'a'}, {PATH:'b'}).PATH, 'b');
    for (const name of ['NUL', 'con.txt', 'file:stream', 'trailing.', 'trailing ', 'a/../b']) assert.equal(validRelative(name), false, name);
    assert.equal(validRelative('.'), true);
  });
});

test('Windows steps honor GITHUB_ENV when the workflow environment preserves its original case', { skip: !windows }, async () => {
  await fixture(async runtime => {
    const step = (id, run, env = {}, env_overrides = []) => ({
      ...runtime.config, step: { id, run, env, env_overrides, working_directory: '.' },
    });
    const exported = await execute(step('export', "'Greeting=exported' | Out-File -FilePath $env:GITHUB_ENV -Append -Encoding utf8"));
    assert.equal(exported.code, 0);
    assert.equal(exported.state.env.GREETING, 'exported');

    const inherited = await execute(step('inherit', "if ($env:GREETING -ne 'exported') { exit 5 }", { Greeting: 'workflow' }), exported.state);
    assert.equal(inherited.code, 0);
    const explicit = await execute(step('override', "if ($env:GREETING -ne 'step') { exit 6 }", { Greeting: 'step' }, ['Greeting']), inherited.state);
    assert.equal(explicit.code, 0);
  });
});

test('Windows cmd preserves spaced paths, batch syntax, command files and exit codes', { skip: !windows }, async () => {
  await fixture(async runtime => {
    const result = await runtime.script('set "VALUE=batch value"\necho answer=%VALUE%>> "%GITHUB_OUTPUT%"\necho EXPORTED=ready>> "%GITHUB_ENV%"\nif not exist "%GITHUB_WORKSPACE%" exit /b 9', 'cmd');
    assert.equal(result.code, 0);
    assert.equal(result.outputs.answer, 'batch value');
    assert.equal(runtime.state.env.EXPORTED, 'ready');
    assert.equal((await runtime.script('exit /b 7', 'cmd')).code, 7);
    const directory = path.join(runtime.workspace, 'batch-action');
    await fs.mkdir(directory);
    await fs.writeFile(path.join(directory, 'action.yml'), `outputs:
  answer: {value: '\${{ steps.batch.outputs.answer }}'}
runs:
  using: composite
  steps:
    - id: batch
      shell: cmd
      run: echo answer=composite>> "%GITHUB_OUTPUT%"
`);
    const composite = await runtime.action('./batch-action');
    assert.equal(composite.code, 0);
    assert.equal(composite.outputs.answer, 'composite');
  });
});

test('Windows composite actions execute PowerShell and Git Bash with command files', { skip: !windows }, async () => {
  await fixture(async runtime => {
    const directory = path.join(runtime.workspace, 'action');
    await fs.mkdir(directory);
    await fs.writeFile(path.join(directory, 'action.yml'), `name: Windows composite
outputs:
  answer:
    value: \${{ steps.ps.outputs.answer }}
runs:
  using: composite
  steps:
    - id: ps
      shell: pwsh
      run: '"answer=42" | Out-File -FilePath $env:GITHUB_OUTPUT -Append -Encoding utf8'
    - shell: bash
      run: 'test "$RUNNER_OS" = Windows'
`);
    const result = await runtime.action('./action');
    assert.equal(result.code, 0);
    assert.equal(result.outputs.answer, '42');
  });
});

test('Windows JavaScript actions use the requested Node major and run post handlers', { skip: !windows }, async () => {
  await fixture(async runtime => {
    const directory = path.join(runtime.workspace, 'action');
    await fs.mkdir(directory);
    await fs.writeFile(path.join(directory, 'action.yml'), 'name: JS\nruns:\n  using: node20\n  main: main.cjs\n  post: post.cjs\n');
    await fs.writeFile(path.join(directory, 'main.cjs'), `require('node:assert/strict').equal(process.versions.node.split('.')[0], '20'); require('node:fs').appendFileSync(process.env.GITHUB_OUTPUT, 'os=' + process.env.RUNNER_OS + '\\n');`);
    await fs.writeFile(path.join(directory, 'post.cjs'), `require('node:fs').writeFileSync('post-ran', 'yes');`);
    const result = await runtime.action('./action');
    assert.equal(result.code, 0);
    assert.equal(result.outputs.os, 'Windows');
    assert.equal(await runtime.posts(), 0);
    assert.equal(await fs.readFile(path.join(runtime.workspace, 'post-ran'), 'utf8'), 'yes');
  });
});

test('Windows working directories cannot escape through a junction', { skip: !windows }, async () => {
  await fixture(async (runtime, root) => {
    const outside = path.join(root, 'outside'); await fs.mkdir(outside);
    await fs.symlink(outside, path.join(runtime.workspace, 'escape'), 'junction');
    await assert.rejects(runtime.script('Write-Output bad', '', 'escape'), /escapes/);
  });
});

test('Windows hashFiles is case insensitive and hashes literal brackets', { skip: !windows }, async () => {
  await fixture(async runtime => {
    const { hashFiles } = await import('./hash-files.mjs');
    const { createHash } = await import('node:crypto');
    await fs.writeFile(path.join(runtime.workspace,'Moon.Mod'),'windows');
    const sum = value => createHash('sha256').update(createHash('sha256').update(value).digest()).digest('hex');
    assert.equal(await hashFiles(runtime.workspace,['**/moon.mod']),sum('windows'));
    assert.equal(await hashFiles(runtime.workspace,['Moon.Mod/']),'');
    await fs.mkdir(path.join(runtime.workspace,'folder'));
    await fs.writeFile(path.join(runtime.workspace,'folder','lock'),'folder');
    assert.equal(await hashFiles(runtime.workspace,['folder/']),sum('folder'));
    const alias = path.join(runtime.temp,'workspace-alias');
    await fs.symlink(runtime.workspace,alias,'junction');
    assert.equal(await hashFiles(alias,[path.join(alias,'Moon.Mod')]),sum('windows'));
    await fs.writeFile(path.join(runtime.workspace,'[lock].json'),'lock');
    assert.equal(await hashFiles(runtime.workspace,['[[]lock].json']),sum('lock'));
  });
});

test('Windows repository variables reach PowerShell and JavaScript without automatic environment exports', { skip: !windows }, async () => {
  await fixture(async (legacy, root) => {
    const runtime = new ActionRuntime({ ...legacy.config, variables_context: true, dispatch_context: true,
      variables: { REGION: 'eu-west-1', FLAG: 'false', LITERAL: '${{ vars.REGION }}' } });
    assert.equal(runtime.context().vars.REGION, 'eu-west-1');
    assert.equal(runtime.environment().REGION, process.env.REGION);
    const directory = path.join(runtime.workspace, 'vars');
    await fs.mkdir(directory);
    await fs.writeFile(path.join(directory, 'action.yml'), `inputs: {region: {}}
runs:
  using: composite
  steps:
    - shell: pwsh
      env:
        VAR_REGION: \${{ vars.region }}
        LOCAL: \${{ inputs.region }}
      run: if ($env:VAR_REGION -ne 'eu-west-1' -or $env:LOCAL -ne 'local') { exit 5 }
    - uses: ./vars-js
      with: {region: '\${{ vars.REGION }}'}
`);
    const jsDirectory = path.join(runtime.workspace, 'vars-js');
    await fs.mkdir(jsDirectory);
    await fs.writeFile(path.join(jsDirectory, 'action.yml'), 'inputs: {region: {}}\nruns: {using: node24, main: main.cjs}\n');
    await fs.writeFile(path.join(jsDirectory, 'main.cjs'), `require('node:assert/strict').equal(process.env.INPUT_REGION, 'eu-west-1');`);
    const result = await runtime.action('./vars', { region: 'local' });
    assert.equal(result.code, 0);
  });
});
