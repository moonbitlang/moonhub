import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import { execFileSync, spawnSync } from 'node:child_process';
import { ActionRuntime, decodeNodePhase, execute, metadata, resolveJobOutputs } from './runtime.mjs';
import { evaluate, interpolate, evaluateAsync, interpolateAsync } from './expression.mjs';
import { parseFileCommands, LogCommands } from './commands.mjs';
import { reference, extractArchive } from './download.mjs';

async function fixture(t) {
  const root = await fs.realpath(await fs.mkdtemp(path.join(os.tmpdir(), 'moonhub-actions-test-')));
  t.after(() => fs.rm(root, { recursive: true, force: true }));
  const workspace = path.join(root, 'workspace'), temp = path.join(root, 'tmp');
  await fs.mkdir(workspace); await fs.mkdir(temp);
  const config = { workspace, temp, repository: 'alice/demo', sha: 'a'.repeat(40), server: 'https://moonhub.example', node20: process.execPath };
  return { root, config, runtime: new ActionRuntime(config) };
}
async function action(config, name, yaml, scripts = {}) {
  const dir = path.join(config.workspace, name); await fs.mkdir(dir, { recursive: true });
  await fs.writeFile(path.join(dir, 'action.yml'), yaml);
  for (const [filename, text] of Object.entries(scripts)) await fs.writeFile(path.join(dir, filename), text);
  return './' + name;
}
function captureStdout(t) {
  const chunks = [];
  t.mock.method(process.stdout, 'write', (chunk, encoding, callback) => {
    chunks.push(typeof chunk === 'string' ? chunk : Buffer.from(chunk).toString('utf8'));
    if (typeof encoding === 'function') encoding();
    else if (typeof callback === 'function') callback();
    return true;
  });
  return () => chunks.join('');
}

test('setup-dotnet defaults to job-writable storage on Linux', { skip: process.platform !== 'linux' }, async t => {
  const { config, runtime } = await fixture(t);
  delete runtime.baseEnv.DOTNET_INSTALL_DIR;
  const dotnet = { repository: 'actions/setup-dotnet', directory: config.temp };
  const value = { runs: { using: 'node24', main: 'setup.cjs' } };
  await fs.writeFile(path.join(config.temp, 'setup.cjs'), '');
  for (const directory of [undefined, '', '/custom/dotnet']) {
    runtime.process = async (_, __, env) => {
      assert.equal(env.DOTNET_INSTALL_DIR, directory || path.join(config.temp, 'dotnet'));
      return 0;
    };
    const supplied = directory === undefined ? {} : { DOTNET_INSTALL_DIR: directory };
    assert.equal((await runtime.javascript(dotnet, value, {}, supplied, runtime.context(), {}, 'main')).code, 0);
  }
});

test('expressions parse without JavaScript evaluation and interpolate once', () => {
  const context = { inputs: { name: "x'$(touch escaped)" }, steps: { build: { outputs: { version: '1.2.3' } } } };
  assert.equal(evaluate("inputs.name != '' && !failure()", context), true);
  assert.equal(evaluate("false && fromJSON('invalid') || 'fallback'", context), 'fallback');
  assert.equal(interpolate('v${{ steps.build.outputs.version }}-${{ inputs.name }}', context), "v1.2.3-x'$(touch escaped)");
  assert.equal(interpolate('${{ inputs.x }}', { inputs: { x: '${{ inputs.secret }}' } }), '${{ inputs.secret }}');
  for (const expression of ['process.exit()', 'inputs.constructor', 'inputs[true]', 'true;process.exit()', 'unknown()']) assert.throws(() => evaluate(expression, context));
});

test('Docker action manifests validate and pass interpolated runs.env values', async t => {
  const { config } = await fixture(t);
  const directory = path.join(config.workspace, 'docker-env');
  await fs.mkdir(directory);
  await fs.writeFile(path.join(directory, 'Dockerfile'), 'FROM scratch\n');
  await fs.writeFile(path.join(directory, 'action.yml'), `runs:
  using: docker
  image: Dockerfile
  env:
    REVIEWDOG: \${{ inputs.reviewdog }}
`);
  const value = await metadata(directory);
  assert.deepEqual(value.runs.env, { REVIEWDOG: '${{ inputs.reviewdog }}' });
  const runtime = new ActionRuntime({
    ...config,
    container_isolation: true,
    container_id: 'a'.repeat(32),
    container_plan: { job: { image: 'debian:bookworm', env: {}, ports: [], options: [] }, services: {} },
  }, {}, { docker: async () => {}, wait: async () => {} });
  runtime.containerSession.ensure = async () => {};
  runtime.containerSession.build = async () => 'fixture/image';
  let containerEnvironment;
  runtime.containerSession.action = async (_image, _args, _entrypoint, env) => {
    containerEnvironment = env;
    return 0;
  };
  const result = await runtime.action('./docker-env', { reviewdog: 'true' });
  assert.equal(result.code, 0);
  assert.equal(containerEnvironment.REVIEWDOG, 'true');
  const invalid = path.join(config.workspace, 'invalid-docker-env');
  await fs.mkdir(invalid);
  await fs.writeFile(path.join(invalid, 'action.yml'), `runs: {using: docker, image: Dockerfile, env: {REVIEWDOG: [true]}}\n`);
  await assert.rejects(
    metadata(invalid),
    /action\.runs\.env\.REVIEWDOG must be a scalar/,
  );
});

test('object filters project job results through wildcard context fields', () => {
  const context = {
    needs: {
      check: { result: 'success', outputs: { value: 'checked' } },
      stages: { result: 'failure', outputs: {} },
      package: { result: 'success', outputs: {} },
    },
  };
  assert.deepEqual(evaluate('needs.*.result', context), ['success', 'failure', 'success']);
  assert.equal(evaluate("contains(needs.*.result, 'failure')", context), true);
  assert.equal(evaluate('toJSON(needs.*.result)', context), '["success","failure","success"]');
  assert.deepEqual(evaluate('needs.*.outputs.value', context), ['checked', '', '']);
  assert.deepEqual(evaluate('needs.*.outputs.missing', context), ['', '', '']);
  assert.equal(evaluate('needs.*.result[0]', context), 'success');
  assert.equal(evaluate('needs.*.outputs.value[0]', context), 'checked');
  assert.deepEqual(evaluate('needs.*.outputs.value', { needs: {} }), []);
});
test('scheduler and runner share literal index fixtures', async () => {
  const fixture = JSON.parse(await fs.readFile(new URL('../../../moonhub_server/pipeline/workflow/fixtures/expression-indexes.json', import.meta.url), 'utf8'));
  for (const [expression, expected] of fixture.valid) {
    assert.equal(interpolate('${{ ' + expression + ' }}', fixture.context), expected, expression);
  }
  for (const expression of fixture.invalid) assert.throws(() => evaluate(expression, fixture.context), undefined, expression);
});

test('job outputs evaluate join and comparisons with real step results', async t => {
  const { config } = await fixture(t);
  config.matrix = { node: { flags: ['strict', 'legacy'] } };
  config.job_outputs = { flags: "${{ join(matrix.node.flags, ' | ') }}", ready: '${{ steps.count.outputs.value >= 2 }}' };
  config.step = { id: 'count', run: 'echo value=3 >> "$GITHUB_OUTPUT"' };
  const step = await execute(config);
  assert.equal(step.code, 0);
  const result = await execute({ ...config, phase: 'post' }, step.state);
  assert.deepEqual({ ...result.outputs }, { flags: 'strict | legacy', ready: 'true' });
});

test('step conditions skip incompatible shells before selection', { skip: process.platform === 'win32' }, async t => {
  const { config, runtime } = await fixture(t);
  for (const shell of ['pwsh', 'cmd']) {
    const skipped = await execute({ ...config, step: { id: shell, shell, run: 'exit 99', templates: { if: "runner.os == 'Windows'" } } });
    assert.equal(skipped.conclusion, 'skipped');
    await assert.rejects(runtime.script('exit 99', shell), /requires a Windows runner/);
  }
  const uses = await action(config, 'conditional-shells', `runs:
  using: composite
  steps:
    - if: runner.os == 'Windows'
      shell: pwsh
      run: exit 99
    - if: runner.os == 'Windows'
      shell: cmd
      run: exit /b 99
    - shell: bash
      run: echo unix
`);
  assert.equal((await runtime.action(uses)).code, 0);
});

test('relational expressions use Actions coercion and precedence', () => {
  const context = { matrix: { node: { labels: [] }, other: [] } };
  const cases = [
    ['-1.5e2 < 0', true],
    ['2 <= 2 && 5 > 2 && 5 >= 5', true],
    ['2 > 5 || 3 >= 4', false],
    ["'a' < 'B' && 'B' >= 'b' && 'a' < '_'", true],
    ["'10' < '2'", true],
    ["'ß' <= 'ss'", false],
    ["'ᾀ' <= 'ᾈ' && 'ᾀ' >= 'ᾈ' && 'ᾳ' >= 'ᾼ'", true],
    ["'ı' > 'I' && 'ſ' > 'S'", true],
    ["'\u{10428}' <= '\u{10400}' && '\u{10428}' >= '\u{10400}' && '\u{10428}' > '\uE000'", true],
    ["'1.5' > true && null <= '0' && '' <= false", true],
    ["' +.25e+1 ' > 2 && '-2.' <= -2 && '1E2' >= 100", true],
    ["'\u00851' >= 1 && '2\0' > 1", true],
    ["'\uFEFF1' >= 1", false],
    ["'+Infinity' > 1 && '-infinity' < -1", true],
    ["'0b10' > 1", false],
    ["'0x7fffffff' >= 2147483647 && '0x80000000' <= -2147483648 && '0xffffffff' < 0", true],
    ["'0o17777777777' >= 2147483647 && '0o20000000000' <= -2147483648 && '0o37777777777' < 0", true],
    ["'0x100000000' >= 0 || '0x100000000' <= 0 || '0o40000000000' >= 0 || '0o40000000000' <= 0", false],
    ["'0X10' > 1 || '0O10' > 1 || '+0x10' > 1 || '0o8' > 1", false],
    ["'invalid' >= 0 || 'invalid' <= 0", false],
    ["fromJSON('[]') <= 0 || fromJSON('{}') > 0", false],
    ['matrix.node <= matrix.node && matrix.node.labels >= matrix.node.labels', true],
    ['matrix.node < matrix.node || matrix.node.labels > matrix.node.labels || matrix.node.labels <= matrix.other', false],
    ["2 < 3 == true && !0 < 2 || fromJSON('invalid')", true],
    ["false && fromJSON('invalid') < 0 || 3 > 2", true],
    ['2 < 1 < 1', true],
  ];
  for (const [expression, expected] of cases) assert.equal(evaluate(expression, context), expected, expression);
});

test('missing matrix fields stay null until interpolation', () => {
  const context = { matrix: { node: { labels: ['self-hosted', 'linux'] } }, vars: {}, env: {} };
  assert.equal(evaluate("matrix.node.minimum < '-1'", context), false);
  assert.equal(evaluate("matrix.node.labels['1']", context), 'linux');
  for (const expression of [
    'matrix.node.minimum', 'matrix.unknown.child', "matrix.node.labels['2']", "matrix.node.labels['01']",
  ]) assert.equal(evaluate(expression, context), null, expression);
  assert.equal(interpolate('x${{ matrix.node.minimum }}y', context), 'xy');
  assert.equal(evaluate('vars.missing', context), '');
  assert.equal(evaluate('env.MISSING', context), '');
});

test('string functions convert missing matrix fields and null to empty strings', () => {
  const context = { matrix: { channel: 'stable' } };
  for (const argument of ['matrix.release', 'null']) {
    const cases = [
      [`contains('stable', ${argument})`, true],
      [`contains(${argument}, 'null')`, false],
      [`startsWith('stable', ${argument})`, true],
      [`startsWith(${argument}, 'null')`, false],
      [`endsWith('stable', ${argument})`, true],
      [`endsWith(${argument}, 'null')`, false],
      [`format(${argument})`, ''],
      [`format('x{0}y', ${argument})`, 'xy'],
      [`contains(fromJSON('["stable"]'), ${argument})`, false],
      [`contains(fromJSON('[null]'), ${argument})`, true],
    ];
    for (const [expression, expected] of cases) assert.equal(evaluate(expression, context), expected, expression);
  }
});

test('join handles default and custom separators and Actions string conversion', () => {
  const cases = [
    [`join(fromJSON('["a","b"]'))`, 'a,b'],
    [`JOIN(fromJSON('["a","b"]'), ' | ')`, 'a | b'],
    ["join(fromJSON('[]'))", ''],
    ["join('abc', '|')", 'abc'],
    ["join('abc', fromJSON('invalid'))", 'abc'],
    ["join(fromJSON('[1]'), fromJSON('invalid'))", '1'],
    [`join(fromJSON('["a",2,true,null,[],{}]'), '|')`, 'a|2|true||Array|Object'],
    [`join(fromJSON('["a","b"]'), '')`, 'ab'],
    [`join(fromJSON('["a","b"]'), fromJSON('[]'))`, 'a,b'],
  ];
  for (const [expression, expected] of cases) assert.equal(evaluate(expression), expected, expression);
  assert.throws(() => evaluate('join()'), /Unsupported Actions function/);
  assert.throws(() => evaluate("join('a', ',', 'b')"), /Unsupported Actions function/);
  assert.throws(() => evaluate('join(inputs.items, inputs.separator)', {
    inputs: { items: Array(1500).fill(''), separator: '字'.repeat(256) },
  }), /join\(\) output exceeds 1 MiB/);
});

test('join formats numbers with 15 significant digits and rounds exact midpoints to even', () => {
  const cases = [
    ['join(1e16)', '1E+16'],
    ["join(fromJSON('[1e16,2]'))", '1E+16,2'],
    [`join(fromJSON('["a","b"]'), 1e-5)`, 'a1E-05b'],
    ["join(fromJSON('[1e-4,1e14,1e15,1e-100,5e-324,1.7976931348623157e308]'))",
      '0.0001,100000000000000,1E+15,1E-100,4.94065645841247E-324,1.79769313486232E+308'],
    ["join(fromJSON('[100000000000000.5,100000000000001.5,-100000000000000.5]'))",
      '100000000000000,100000000000002,-100000000000000'],
    ["join(fromJSON('[1.000030517578125,1234567890123445,999999999999999.5]'))",
      '1.00003051757812,1.23456789012344E+15,1E+15'],
    ["join(fromJSON('[100000000000000.51,1.2345678901234567,-0,1e400,-1e400]'))",
      '100000000000001,1.23456789012346,-0,Infinity,-Infinity'],
  ];
  for (const [expression, expected] of cases) assert.equal(evaluate(expression), expected, expression);
});

test('file commands retain multiline/CRLF values and reject malformed input', () => {
  assert.deepEqual({ ...parseFileCommands('ONE=first=second\r\nMULTI<<END\r\na\r\nb\r\nEND\r\n') }, { ONE: 'first=second', MULTI: 'a\nb' });
  for (const text of ['X<<END\nvalue', 'X<<\n', '=bad', 'bare', 'X=\0']) assert.throws(() => parseFileCommands(text));
});

test('log commands mask split UTF-8 and overlapping masks before output', () => {
  const state = { masks: [] }, output = [], result = { outputs: {}, state: {} };
  const log = new LogCommands(state, text => output.push(text), result);
  const bytes = Buffer.from('::add-mask::密钥token\n::add-mask::token-extra\n密钥token-extra\n::set-output name=answer::yes\n');
  for (const byte of bytes) log.write(Buffer.from([byte]));
  log.end();
  assert.equal(output.join(''), '***\n'); assert.equal(result.outputs.answer, 'yes');
});

test('JavaScript actions receive inputs, environment, state, outputs and LIFO posts', async t => {
  const { config, runtime } = await fixture(t);
  const uses = await action(config, 'javascript', `name: Test
inputs:
  who:
    default: world
runs:
  using: node24
  pre: pre.cjs
  main: main.cjs
  post: post.cjs
`, {
    'pre.cjs': `require('fs').appendFileSync(process.env.GITHUB_STATE, 'from_pre=ready\\n');`,
    'main.cjs': `const fs=require('fs'); if(process.env.STATE_from_pre!=='ready')process.exit(2); fs.appendFileSync(process.env.GITHUB_ENV,'EXPORTED=value\\n'); fs.appendFileSync(process.env.GITHUB_PATH,process.env.GITHUB_WORKSPACE+'/bin\\n'); fs.appendFileSync(process.env.GITHUB_OUTPUT,'greeting=hello '+process.env.INPUT_WHO+'\\n'); fs.appendFileSync(process.env.GITHUB_STATE,'from_main='+process.env.INPUT_WHO+'\\n');`,
    'post.cjs': `require('fs').appendFileSync(process.env.GITHUB_WORKSPACE+'/posts', process.env.STATE_from_main+'\\n');`,
  });
  const first = await runtime.action(uses, { who: 'one' });
  assert.equal(first.code, 0); assert.equal(first.outputs.greeting, 'hello one');
  const second = await runtime.action(uses, { who: 'two' }); assert.equal(second.code, 0);
  assert.equal(runtime.state.env.EXPORTED, 'value');
  const script = await runtime.script('test "$EXPORTED" = value; test "${PATH%%:*}" = "$GITHUB_WORKSPACE/bin"; test -z "${INPUT_WHO:-}"', 'bash');
  assert.equal(script.code, 0); assert.equal(await runtime.posts(), 0);
  assert.equal(await fs.readFile(path.join(config.workspace, 'posts'), 'utf8'), 'two\none\n');
  assert.equal(await runtime.posts(), 0);
});

test('nested composite actions expose inputs and outputs and preserve file commands', async t => {
  const { config, runtime } = await fixture(t);
  const nested = await action(config, 'nested', `name: Nested
inputs:
  message:
    default: hello
outputs:
  message:
    value: \${{ steps.echo.outputs.message }}
runs:
  using: composite
  steps:
    - id: echo
      shell: bash
      env:
        MESSAGE: \${{ inputs.message }}
      run: echo "message=$MESSAGE" >> "$GITHUB_OUTPUT"
`);
  const outer = await action(config, 'outer', `name: Outer
outputs:
  result:
    value: \${{ steps.child.outputs.message }}
runs:
  using: composite
  steps:
    - id: child
      uses: ${nested}
      with:
        message: nested-value
    - if: steps.child.outputs.message == 'nested-value'
      shell: sh
      run: echo OUTER=ready >> "$GITHUB_ENV"
`);
  const result = await runtime.action(outer);
  assert.equal(result.code, 0); assert.equal(result.outputs.result, 'nested-value'); assert.equal(runtime.state.env.OUTER, 'ready');
});

test('metadata defaults see current job status in main and post while explicit inputs stay fixed', async t => {
  const { config } = await fixture(t);
  const script = `require('node:fs').appendFileSync(process.env.GITHUB_WORKSPACE + '/job-status.log', process.env['INPUT_JOB-STATUS'] + '\\n');`;
  const uses = await action(config, 'job-status', [
    'inputs:',
    '  job-status:',
    '    default: ${{ job.status }}',
    'runs: {using: node24, main: main.cjs, post: post.cjs}',
  ].join('\n'), { 'main.cjs': script, 'post.cjs': script });
  const file = path.join(config.workspace, 'job-status.log');
  for (const [status, terminal] of [
    ['success', {}],
    ['failure', { failure: true }],
    ['cancelled', { failure: true, cancelled: true }],
  ]) {
    const main = await execute({ ...config, step: { id: 'setup', remote: true, uses } });
    assert.equal(main.code, 0);
    const post = await execute({ ...config, phase: 'post', ...terminal }, main.state);
    assert.equal(post.code, 0);
    assert.equal(await fs.readFile(file, 'utf8'), `success\n${status}\n`);
    await fs.unlink(file);
  }
  const main = await execute({ ...config, step: { id: 'setup', remote: true, uses, inputs: { 'JOB-STATUS': 'explicit' } } });
  assert.equal(main.code, 0);
  assert.equal((await execute({ ...config, phase: 'post', failure: true }, main.state)).code, 0);
  assert.equal(await fs.readFile(file, 'utf8'), 'explicit\nexplicit\n');
});

test('failed main still registers cleanup and post-if sees job failure', async t => {
  const { config, runtime } = await fixture(t);
  const uses = await action(config, 'failure', `runs:
  using: node20
  main: main.cjs
  post: post.cjs
  post-if: failure()
`, { 'main.cjs': 'process.exit(7);', 'post.cjs': `require('fs').writeFileSync(process.env.GITHUB_WORKSPACE+'/cleaned','yes');` });
  assert.equal((await runtime.action(uses)).code, 7); runtime.failure = true; assert.equal(await runtime.posts(), 0);
  assert.equal(await fs.readFile(path.join(config.workspace, 'cleaned'), 'utf8'), 'yes');
});

test('unsafe metadata, runtime and file command paths fail explicitly', async t => {
  const { config, runtime } = await fixture(t);
  for (const [name, yaml] of Object.entries({ docker: 'runs: {using: docker, image: Dockerfile, privileged: true}', duplicate: 'runs: {using: node24, main: main.cjs, main: other.cjs}', alias: 'runs: &a {using: node24, main: main.cjs}', unknown: 'runs: {using: node24, main: main.cjs, unknown: yes}', deep: 'extra: ' + '['.repeat(1000) + '0' + ']'.repeat(1000) + '\nruns: {using: node24, main: main.cjs}' })) {
    const uses = await action(config, name, yaml); await assert.rejects(runtime.action(uses));
  }
  const unsafe = await action(config, 'unsafe', 'runs: {using: node24, main: main.cjs}', { 'main.cjs': `require('fs').appendFileSync(process.env.GITHUB_ENV,'NODE_OPTIONS=--require=evil\\n');` });
  await assert.rejects(runtime.action(unsafe), /unsafe action environment/);
  const escaping = await action(config, 'escaping', 'runs: {using: node24, main: ../outside.cjs}');
  await assert.rejects(runtime.action(escaping), /escapes/);
});

test('remote action references reject URL, path, ref and shell injection', () => {
  assert.deepEqual(reference('actions/cache/restore@v4'), { repository: 'actions/cache', path: 'restore', ref: 'v4' });
  for (const value of ['https://github.com/actions/cache@v4', 'a/b/../evil@v1', 'a/b@--upload-pack=evil', 'a/b@x;echo', 'a/b@foo..bar', 'a/b@', 'a/b@x@evil', 'a/b//nested@v1']) assert.throws(() => reference(value), value);
});

test('real tar archives copy safe file links and reject unsafe links', async t => {
  const { root } = await fixture(t);
  const source = path.join(root, 'archive-root'); await fs.mkdir(source); await fs.writeFile(path.join(source, 'action.yml'), 'runs: {using: node24, main: main.cjs}');
  const bytes = execFileSync('tar', ['--format=ustar', '--no-xattrs', '-cf', '-', '-C', root, 'archive-root'], { env: { ...process.env, COPYFILE_DISABLE: '1' } });
  await extractArchive(bytes, path.join(root, 'extracted'));
  assert.match(await fs.readFile(path.join(root, 'extracted/action.yml'), 'utf8'), /node24/);
  await fs.mkdir(path.join(source, 'bin'));
  await fs.symlink('../action.yml', path.join(source, 'bin', 'safe'));
  const pack = () => execFileSync('tar', ['--format=ustar', '--no-xattrs', '-cf', '-', '-C', root, 'archive-root'], { env: { ...process.env, COPYFILE_DISABLE: '1' } });
  await extractArchive(pack(), path.join(root, 'safe-extracted'));
  assert.match(await fs.readFile(path.join(root, 'safe-extracted/bin/safe'), 'utf8'), /node24/);
  assert.ok((await fs.lstat(path.join(root, 'safe-extracted/bin/safe'))).isFile());
  await fs.symlink('bin/safe', path.join(source, 'chain'));
  await assert.rejects(extractArchive(pack(), path.join(root, 'chain-extracted')), /target a regular file/);
  await fs.unlink(path.join(source, 'chain'));
  await fs.symlink('/etc/passwd', path.join(source, 'unsafe'));
  await assert.rejects(extractArchive(pack(), path.join(root, 'unsafe-extracted')), /Unsafe action archive link/);
  await fs.unlink(path.join(source, 'unsafe'));
  await fs.symlink('../../outside', path.join(source, 'unsafe'));
  await assert.rejects(extractArchive(pack(), path.join(root, 'escape-extracted')), /Unsafe action archive link/);
});

test('top-level steps pass outputs through with/env/run, skip after failures and retain outcome', async t => {
  const { config } = await fixture(t);
  const make = (id, run = '', templates = {}, other = {}) => ({ ...config, step: { id, run, shell: 'bash', working_directory: '.', env: {}, inputs: {}, secret_env: {}, templates, ...other } });
  let state = (await execute(make('first', `echo 'value=ready' >> "$GITHUB_OUTPUT"`))).state;
  const uses = await action(config, 'consumer', `inputs: {message: {}}
runs: {using: node24, main: main.cjs}`, { 'main.cjs': `const fs=require('fs'); if(process.env.INPUT_MESSAGE!=='ready')process.exit(3); fs.appendFileSync(process.env.GITHUB_OUTPUT, 'consumed=yes\\n');` });
  let result = await execute(make('consumer', '', {'with:message': '${{ steps.first.outputs.value }}'}, {remote: true, uses, inputs: {message: ''}}), state);
  assert.equal(result.code, 0); state = result.state;
  result = await execute(make('script', 'test "$VALUE" = yes; test "${{ steps.first.outputs.value }}" = ready', {'env:VALUE': '${{ steps.consumer.outputs.consumed }}'}), state);
  assert.equal(result.code, 0);
  result = await execute(make('allowed', 'exit 7', {'continue-on-error': 'true'}), state);
  assert.equal(result.code, 0); assert.equal(state.steps.allowed.outcome, 'failure'); assert.equal(state.failure, false);
  result = await execute(make('fail', 'exit 7'), state); assert.equal(result.code, 7);
  result = await execute(make('skip', 'exit 99'), state); assert.equal(result.code, 0); assert.equal(result.conclusion, 'skipped');
  result = await execute(make('implicit', 'exit 99', {if: "steps.first.outputs.value == 'ready'"}), state); assert.equal(result.conclusion, 'skipped');
  result = await execute(make('always', 'echo done > finished', {if: 'always()'}), state); assert.equal(result.code, 0); assert.equal(state.failure, true);
  assert.equal(await fs.readFile(path.join(config.workspace, 'finished'), 'utf8'), 'done\n');
  assert.equal(evaluate("'always()' == 'always()'", { failure: true }, true), false);
});

test('runtime state is authenticated, encrypted and the private key does not reach actions', async t => {
  const { root, config } = await fixture(t);
  const { encodeState, decodeState } = await import('./state.mjs');
  const key = 'a'.repeat(64), state = { env: {TOKEN: 'sensitive-value'}, posts: [] };
  const encoded = encodeState(state, key);
  assert.ok(!encoded.includes('sensitive-value')); assert.deepEqual(decodeState(encoded, key), state);
  assert.throws(() => decodeState(encoded, 'b'.repeat(64)));
  const plan = path.join(root, 'plan.json'), stateFile = path.join(root, 'state');
  await fs.writeFile(plan, JSON.stringify({...config, phase: ['Run', {id:'verify'}, {run: 'test -z "${MOONHUB_ACTION_STATE_KEY:-}"; echo MARK=value >> "$GITHUB_ENV"', shell:'bash', env:{}, working_directory:'.' }]}));
  execFileSync(process.execPath, [new URL('./runtime.mjs', import.meta.url).pathname, plan, stateFile], {env:{...process.env, MOONHUB_ACTION_STATE_KEY:key}});
  assert.equal(decodeState(await fs.readFile(stateFile, 'utf8'), key).env.MARK, 'value');
  assert.equal((await fs.stat(stateFile)).mode & 0o777, 0o600);
});

test('pre failure preserves registered cleanup and literal false does not tolerate composite failure', async t => {
  const { config, runtime } = await fixture(t);
  const uses = await action(config, 'pre-failure', 'runs: {using: node24, pre: pre.cjs, main: main.cjs, post: post.cjs}', {
    'pre.cjs': `require('fs').appendFileSync(process.env.GITHUB_STATE,'saved=pre\\n'); process.exit(3)`,
    'main.cjs': 'process.exit(99)',
    'post.cjs': `require('fs').writeFileSync(process.env.GITHUB_WORKSPACE+'/pre-cleaned',process.env.STATE_saved)`,
  });
  assert.equal((await runtime.action(uses)).code, 3); assert.equal(await runtime.posts(), 0);
  assert.equal(await fs.readFile(path.join(config.workspace, 'pre-cleaned'), 'utf8'), 'pre');
  const composite = await action(config, 'composite-failure', `runs:
  using: composite
  steps:
    - run: exit 3
      shell: sh
      continue-on-error: 'false'
    - if: failure()
      run: echo cleanup > composite-cleaned
      shell: sh`);
  assert.equal((await runtime.action(composite)).code, 3);
  assert.equal(await fs.readFile(path.join(config.workspace, 'composite-cleaned'), 'utf8'), 'cleanup\n');
});

test('error annotations do not change exit status and failed posts affect later post conditions', async t => {
  const { config, runtime } = await fixture(t);
  const output = captureStdout(t);
  assert.equal((await runtime.script("printf '::error::annotation only\\n'", 'sh')).code, 0);
  assert.equal(output(), '::error::annotation only\n');
  const first = await action(config, 'cleanup-if-failed', 'runs: {using: node24, main: main.cjs, post: post.cjs, post-if: failure()}', {
    'main.cjs':'', 'post.cjs':`require('fs').writeFileSync(process.env.GITHUB_WORKSPACE+'/post-failure-cleanup','yes')`,
  });
  const second = await action(config, 'failing-cleanup', 'runs: {using: node24, main: main.cjs, post: post.cjs}', {'main.cjs':'', 'post.cjs':'process.exit(8)'});
  assert.equal((await runtime.action(first)).code, 0); assert.equal((await runtime.action(second)).code, 0);
  assert.equal(await runtime.posts(), 8);
  assert.equal(await fs.readFile(path.join(config.workspace, 'post-failure-cleanup'), 'utf8'), 'yes');
});

test('dynamic step env resolves before action inputs and input delivery is case insensitive', async t => {
  const { config } = await fixture(t);
  const uses = await action(config, 'env-inputs', `inputs:
  message:
    default: default
runs: {using: node24, main: main.cjs}`, {'main.cjs': `if(process.env.INPUT_MESSAGE!=='ready')process.exit(3)`});
  const state = { steps: {first: {outputs:{value:'ready'}}} };
  const result = await execute({...config, step:{id:'consume', remote:true, uses, env:{}, inputs:{Message:''}, templates:{'with:Message':'${{ env.RESOLVED }}','env:RESOLVED':'${{ steps.first.outputs.value }}'}}}, state);
  assert.equal(result.code, 0);
  const skip = await execute({...config, step:{id:'skip', run:'exit 99', env:{ENABLED:'no'}, templates:{if:"env.ENABLED == 'yes'"}}});
  assert.equal(skip.conclusion, 'skipped');
});

test('ref resolution handles qualified refs and peeled annotated tags without executing a shell', async () => {
  const {resolveCommit} = await import('./download.mjs');
  const sha = 'a'.repeat(40), tag = 'b'.repeat(40);
  for (const ref of ['main', 'refs/heads/main']) {
    const actual = await resolveCommit('owner/action', ref, {}, async (program, args) => {
      assert.equal(program, 'git'); assert.ok(args.includes('refs/heads/main')); assert.ok(!args.includes('refs/heads/refs/heads/main'));
      return {stdout: sha + '\trefs/heads/main\n'};
    });
    assert.equal(actual, sha);
  }
  assert.equal(await resolveCommit('owner/action', 'v1', {}, async () => ({stdout: `${tag}\trefs/tags/v1\n${sha}\trefs/tags/v1^{}\n`})), sha);
});

test('composite scripts receive action paths and per-step environment contexts', async t => {
  const { config, runtime } = await fixture(t);
  const nested = await action(config, 'path-child', [
    'runs:', '  using: composite', '  steps:', '    - shell: bash',
    '      run: test "$GITHUB_ACTION_PATH" = "$GITHUB_WORKSPACE/path-child"; test "${{ github.action_path }}" = "$GITHUB_ACTION_PATH"',
  ].join('\n'));
  const uses = await action(config, 'path-parent', [
    'runs:', '  using: composite', '  steps:', `    - uses: ${nested}`,
    '    - shell: bash', '      env:', '        CHILD_MESSAGE: ready',
    '      run: test "$GITHUB_ACTION_PATH" = "$GITHUB_WORKSPACE/path-parent"; test "${{ env.CHILD_MESSAGE }}" = ready',
  ].join('\n'));
  assert.equal((await runtime.action(uses)).code, 0);
});

test('composite preparation failures retain step status and run conditional cleanup', async t => {
  const { config, runtime } = await fixture(t);
  const uses = await action(config, 'prepare-failure', [
    'runs:', '  using: composite', '  steps:', '    - id: missing',
    '      uses: ./does-not-exist',
    "    - if: failure() && steps.missing.outcome == 'failure'",
    '      shell: sh', '      run: touch composite-preparation-cleanup',
  ].join('\n'));
  assert.equal((await runtime.action(uses)).code, 1);
  assert.equal(await fs.readFile(path.join(config.workspace, 'composite-preparation-cleanup'), 'utf8'), '');
});

test('Actions contexts and functions ignore case while Linux environment keys preserve it', () => {
  const context = { env: { Message: 'ready' }, steps: { build: { outputs: { Result: 'done' } } } };
  assert.equal(evaluate('ENV.Message', context), 'ready');
  assert.equal(evaluate('env.message', context), '');
  assert.equal(evaluate('STEPS.BUILD.OUTPUTS.result', context), 'done');
  assert.equal(evaluate("STARTSWITH('READY', 'read') && SUCCESS()", context), true);
});

test('exported environment overrides inherited env but explicit step env wins', async t => {
  const {config} = await fixture(t);
  const step = (id, run, overrides = []) => ({...config, step:{id, run, shell:'bash', working_directory:'.', env:{VALUE:'initial'}, env_overrides:overrides}});
  const first = await execute(step('export', 'echo VALUE=exported >> "$GITHUB_ENV"'));
  assert.equal(first.code, 0);
  const inherited = await execute(step('inherit', 'test "$VALUE" = exported'), first.state);
  assert.equal(inherited.code, 0);
  const explicit = await execute(step('explicit', 'test "$VALUE" = initial', ['VALUE']), first.state);
  assert.equal(explicit.code, 0);
});

test('top-level preparation failures record outcome for subsequent failure cleanup', async t => {
  const {config} = await fixture(t);
  const result = await execute({...config, step:{id:'bad',run:'exit 99',env:{},templates:{'env:VALUE':"${{ fromJSON('invalid') }}"}}});
  assert.equal(result.code, 1);
  assert.equal(result.state.steps.bad.outcome, 'failure');
  const cleanup = await execute({...config,step:{id:'clean',run:'touch evaluation-cleanup',shell:'sh',working_directory:'.',templates:{if:"failure() && steps.bad.outcome == 'failure'"}}},result.state);
  assert.equal(cleanup.code, 0);
  assert.equal(await fs.readFile(path.join(config.workspace,'evaluation-cleanup'),'utf8'),'');
});

test('typed matrix values reach scripts inputs and conditions without recursive interpolation', async t => {
  const {config}=await fixture(t);
  const matrix={target:'native', enabled:true, literal:'${{ secrets.NEVER }}'};
  const result=await execute({...config,matrix,step:{id:'matrix',run:'test "$TARGET" = native; test "$LITERAL" = \'$\'\'{{ secrets.NEVER }}\'',shell:'sh',working_directory:'.',templates:{'env:TARGET':'${{ matrix.target }}','env:LITERAL':'${{ matrix.literal }}',if:'matrix.enabled == true'},env:{}}});
  assert.equal(result.code,0);
  assert.equal(result.state.steps.matrix.conclusion,'success');
});

test('a step runs when contains searches for a missing matrix field', async t => {
  const { config } = await fixture(t);
  const result = await execute({
    ...config,
    matrix: { channel: 'stable' },
    step: {
      id: 'release',
      run: 'echo selected=yes >> "$GITHUB_OUTPUT"',
      shell: 'sh',
      working_directory: '.',
      templates: { if: "contains('stable', matrix.release)" },
    },
  });
  assert.equal(result.code, 0);
  assert.equal(result.conclusion, 'success');
  assert.equal(result.state.steps.release.outputs.selected, 'yes');
});

test('Artifact bridge keeps runtime credentials private and canonicalizes upstream output URLs', async t => {
  const { config } = await fixture(t);
  config.run_id = '73';
  const token = 'opaque-artifact-runtime';
  const previous = { token: process.env.MOONHUB_ACTION_ARTIFACT_TOKEN, url: process.env.MOONHUB_ACTION_ARTIFACT_URL };
  process.env.MOONHUB_ACTION_ARTIFACT_TOKEN = token;
  process.env.MOONHUB_ACTION_ARTIFACT_URL = config.server;
  const runtime = new ActionRuntime(config);
  if (previous.token === undefined) delete process.env.MOONHUB_ACTION_ARTIFACT_TOKEN;
  else process.env.MOONHUB_ACTION_ARTIFACT_TOKEN = previous.token;
  if (previous.url === undefined) delete process.env.MOONHUB_ACTION_ARTIFACT_URL;
  else process.env.MOONHUB_ACTION_ARTIFACT_URL = previous.url;
  const uses = await action(config, 'artifact-fixture', 'runs: {using: node20, main: main.cjs}', {
    'main.cjs': `const assert=require('node:assert/strict'),fs=require('node:fs');
      assert.equal(process.env.ACTIONS_RUNTIME_TOKEN,${JSON.stringify(token)});
      assert.equal(process.env.ACTIONS_RESULTS_URL,${JSON.stringify(config.server)});
      assert.equal(process.env.GITHUB_SERVER_URL,'http://moonhub.localhost');
      assert.equal(process.env.MOONHUB_ACTION_ARTIFACT_TOKEN,undefined);
      assert.equal(process.env.MOONHUB_ACTION_ARTIFACT_URL,undefined);
      fs.appendFileSync(process.env.GITHUB_OUTPUT,'artifact-id=42\\nartifact-url=http://moonhub.localhost/fake\\n');`,
  });
  const directory = path.join(config.workspace, uses.slice(2));
  runtime.resolve = async () => ({ directory, repository: 'actions/upload-artifact', ref: 'v4' });
  const result = await runtime.action('actions/upload-artifact@v4');
  assert.equal(result.code, 0);
  assert.equal(result.outputs['artifact-url'], 'https://moonhub.example/alice/demo/actions/runs/73/artifacts/42');
  assert.equal(runtime.context().github.server_url, config.server);
  assert.equal(runtime.context().github.api_url, config.server + "/api/v3");
  assert.equal(runtime.environment().GITHUB_API_URL, config.server + "/api/v3");
  assert.equal(runtime.baseEnv.MOONHUB_ACTION_ARTIFACT_TOKEN, undefined);
  assert.ok(runtime.state.masks.includes(token));
  await assert.rejects(runtime.action('actions/download-artifact@v4', { 'github-token': 'external-token' }), /Cross-run/);
});

test('Actions file commands cannot replace service credentials', async t => {
  const { config, runtime } = await fixture(t);
  for (const name of ['ACTIONS_RUNTIME_TOKEN', 'ACTIONS_RESULTS_URL', 'ACTIONS_RUNTIME_URL', 'ACTIONS_CACHE_URL', 'ACTIONS_CACHE_SERVICE_V2', 'ACTIONS_CACHE_MODE']) {
    const uses = await action(config, name, 'runs: {using: node24, main: main.cjs}', {
      'main.cjs': `require('fs').appendFileSync(process.env.GITHUB_ENV,${JSON.stringify(name + '=attacker\n')});`,
    });
    await assert.rejects(runtime.action(uses), /Reserved or unsafe/);
  }
});

test('hashFiles hashes content digests, exclusions and lazy expressions within the workspace', async t => {
  const { config } = await fixture(t);
  const { createHash } = await import('node:crypto');
  const sum = (...values) => createHash('sha256').update(Buffer.concat(values.map(v => createHash('sha256').update(v).digest()))).digest('hex');
  const context = { github: { workspace: config.workspace } };
  await fs.mkdir(path.join(config.workspace, 'nested'));
  await fs.writeFile(path.join(config.workspace, 'moon.mod'), 'root');
  await fs.writeFile(path.join(config.workspace, 'nested/moon.mod'), 'nested');
  await fs.writeFile(path.join(config.workspace, '.hidden'), 'hidden');
  assert.equal(await evaluateAsync("hashFiles('**/moon.mod')", context), sum('root', 'nested'));
  assert.equal(await evaluateAsync("hashFiles('**/moon.mod', '!nested/**')", context), sum('root'));
  assert.equal(await evaluateAsync("hashFiles('**/moon.mod', '!nested/**', 'nested/moon.mod')", context), sum('root', 'nested'));
  assert.equal(await evaluateAsync("hashFiles('.hidden')", context), sum('hidden'));
  assert.equal(await evaluateAsync("hashFiles('missing')", context), '');
  assert.equal(await evaluateAsync("false && hashFiles('**')", {}), false);
  assert.equal(await interpolateAsync("cache-${{ hashFiles('moon.mod') }}", context), 'cache-' + sum('root'));
  await fs.writeFile(path.join(config.workspace, 'moon.mod'), 'changed');
  assert.equal(await evaluateAsync("HASHFILES('moon.mod')", context), sum('changed'));
  await fs.writeFile(path.join(config.temp, 'outside'), 'private');
  await fs.symlink(config.temp, path.join(config.workspace, 'outside'));
  await fs.symlink(config.workspace, path.join(config.workspace, 'loop'));
  assert.equal(await evaluateAsync("hashFiles('outside/**', '../tmp/outside')", context), '');
  await assert.rejects(evaluateAsync('hashFiles(42)', context), /string patterns/);
});

test('hashFiles matches toolkit glob semantics and resolves top-level action inputs', async t => {
  const { config } = await fixture(t);
  captureStdout(t);
  const { hashFiles } = await import('./hash-files.mjs');
  const { hashFiles: toolkitHash } = await import('@actions/glob');
  const root = await fs.realpath(config.workspace);
  await fs.mkdir(path.join(root, 'folder'));
  for (const [name, value] of Object.entries({ 'folder/moon.mod':'mod', 'folder/a.txt':'a', 'folder/b.txt':'b', '[literal].txt':'brackets', '.hidden':'hidden' })) await fs.writeFile(path.join(root,name),value);
  for (const patterns of [['**/*.txt'],['folder/'],['folder/moon.mod/'],['**', '!folder/**', 'folder/b.txt'],['folder/b.txt', 'folder/a.txt'],['[[]literal].txt']]) {
    const absolute = patterns.map(x => (x.startsWith('!') ? '!' : '') + root + '/' + x.replace(/^!/, '')).join('\n');
    assert.equal(await hashFiles(root, patterns), await toolkitHash(absolute, root));
  }
  const uses = await action(config, 'hash-input', 'inputs: {key: {}}\nruns: {using: node24, main: main.cjs}', {
    'main.cjs': "require('fs').appendFileSync(process.env.GITHUB_OUTPUT,'key='+process.env.INPUT_KEY+'\\n');",
  });
  const state = {};
  const result = await execute({...config, step:{id:'hash',remote:true,uses,env:{},inputs:{key:''},templates:{'with:key':"cache-" + '$' + "{{ hashFiles('folder/moon.mod') }}"}}}, state);
  assert.equal(result.code,0);
  assert.equal(state.steps.hash.outputs.key, 'cache-' + await hashFiles(root,['folder/moon.mod']));
  const alias = path.join(config.temp,'workspace-alias');
  await fs.symlink(root,alias,'dir');
  assert.equal(await hashFiles(alias,[path.join(alias,'folder/moon.mod')]),await hashFiles(root,['folder/moon.mod']));
  const aliasState = {};
  const aliasResult = await execute({...config,workspace:alias,step:{id:'hash',remote:true,uses,env:{},inputs:{key:''},templates:{'with:key':"cache-" + '$' + "{{ hashFiles(format('{0}/folder/moon.mod', github.workspace)) }}"}}},aliasState);
  assert.equal(aliasResult.code,0);
  assert.equal(aliasState.steps.hash.outputs.key,'cache-' + await hashFiles(root,['folder/moon.mod']));
  assert.throws(() => evaluate("hashFiles('**')"), /asynchronous/);
});

test('downloaded subdirectory Actions resolve entry points within their repository including posts', async t => {
  const { config, runtime } = await fixture(t);
  const uses = await action(config, 'subdir', 'runs: {using: node24, main: main.cjs}', {});
  const root = path.join(config.workspace,uses.slice(2));
  await fs.mkdir(path.join(root,'restore'));
  await fs.mkdir(path.join(root,'dist'));
  await fs.writeFile(path.join(root,'restore/action.yml'),'runs: {using: node24, main: ../dist/main.cjs, post: ../dist/post.cjs}');
  await fs.writeFile(path.join(root,'dist/main.cjs'),'');
  await fs.writeFile(path.join(root,'dist/post.cjs'),"require('fs').writeFileSync(process.env.GITHUB_WORKSPACE+'/post-done','done')");
  runtime.resolve = async () => ({root,directory:path.join(root,'restore'),repository:'example/cache',ref:'sha'});
  assert.equal((await runtime.action('example/cache/restore@sha')).code,0);
  assert.equal(await runtime.posts(),0);
  assert.equal(await fs.readFile(path.join(config.workspace,'post-done'),'utf8'),'done');
  await fs.writeFile(path.join(root,'restore/action.yml'),'runs: {using: node24, main: ../../outside.cjs}');
  await assert.rejects(runtime.action('example/cache/restore@sha'),/escapes/);
});

test('job outputs resolve once after post handlers, carry needs and suppress masked values', async t => {
  const { config } = await fixture(t);
  config.needs = { prepare: { result: 'success', outputs: { version: '1.2.3' } } };
  config.job_outputs = {
    version: '${{ steps.build.outputs.version }}',
    forwarded: '${{ needs.prepare.outputs.version }}',
    unsafe: '${{ steps.build.outputs.secret }}',
    literal: '${{ steps.build.outputs.literal }}',
    missing: '${{ steps.absent.outputs.missing }}',
  };
  const local = await action(config, 'local', 'runs: {using: node24, main: main.cjs, post: post.cjs}', {
    'main.cjs': "require('fs').appendFileSync(process.env.GITHUB_OUTPUT,'version=1.2.3\\nsecret=private-value\\nliteral=${{ needs.other.outputs.x }}\\n');",
    'post.cjs': "console.log('::add-mask::private-value'); require('fs').writeFileSync(process.env.GITHUB_WORKSPACE+'/post-finished','yes');",
  });
  const step = { id:'build', remote:true, uses:local, run:'', env:{}, inputs:{}, templates:{'with:unused': '${{ needs.prepare.outputs.version }}'} };
  const executed = await execute({...config, step});
  const result = await execute({...config, phase:'post'}, executed.state);
  assert.equal(result.code, 0);
  assert.deepEqual({...result.outputs}, {version:'1.2.3', forwarded:'1.2.3', literal:'${{ needs.other.outputs.x }}'});
  assert.equal(await fs.readFile(path.join(config.workspace, 'post-finished'), 'utf8'), 'yes');
});
test('job output limits measure UTF-8 and JSON bytes and reject reserved names and NUL', async () => {
  const resolve = value => resolveJobOutputs({value}, {});
  assert.equal((await resolve('x'.repeat(16384))).value.length, 16384);
  for (const value of ['x'.repeat(16385), '密'.repeat(5462), 'a\0b']) await assert.rejects(resolve(value));
  await assert.rejects(resolveJobOutputs({a:'"'.repeat(16384)}, {}));
  await assert.rejects(resolveJobOutputs({constructor:'bad'}, {}));
  await assert.rejects(resolveJobOutputs(Object.fromEntries(Array.from({length:101}, (_,n) => ['k'+n,''])), {}));
  await assert.rejects(resolveJobOutputs({a:'x'.repeat(16380), b:'x'.repeat(16380), c:'x'}, {}));
});

test('workflow dispatch keeps typed inputs and string event inputs through step templates', async t => {
  const { config } = await fixture(t);
  config.dispatch_context = true;
  config.dispatch_inputs = { enabled: true, attempts: 3.5, name: 'nightly', literal: '\${{ inputs.name }}' };
  config.event = { inputs: { enabled: 'true', attempts: '3.5', name: 'nightly', literal: '\${{ inputs.name }}' }, ref: 'refs/heads/main' };
  const make = (id, templates, other = {}) => ({ ...config, step: { id, shell: 'bash', run: '', env: {}, inputs: {}, templates, ...other } });
  let result = await execute(make('typed', {
    if: 'inputs.enabled && inputs.attempts == 3.5',
    'env:ENABLED': '\${{ toJSON(inputs.enabled) }}',
    'env:ATTEMPTS': '\${{ inputs.attempts }}',
    'env:EVENT_ENABLED': '\${{ github.event.inputs.enabled }}',
    'env:EVENT_PATH': '\${{ github.event_path }}',
  }, {run: `test "$ENABLED" = true; test "$ATTEMPTS" = 3.5; test "$EVENT_ENABLED" = true; test "$EVENT_PATH" = "$GITHUB_EVENT_PATH"; test -f "$GITHUB_EVENT_PATH"; echo typed=yes >> "$GITHUB_OUTPUT"`,
  }));
  assert.equal(result.code, 0);
  assert.equal(result.state.steps.typed.outputs.typed, 'yes');
  const uses = await action(config, 'dispatch-consumer', 'inputs: {flag: {}, count: {}, literal: {}}\nruns: {using: node24, main: main.cjs}', {
    'main.cjs': `const fs=require('fs'), assert=require('assert/strict'); assert.equal(process.env.INPUT_FLAG,'true'); assert.equal(process.env.INPUT_COUNT,'3.5'); assert.equal(process.env.INPUT_LITERAL,'\${{ inputs.name }}'); const event=JSON.parse(fs.readFileSync(process.env.GITHUB_EVENT_PATH,'utf8')); assert.deepEqual(event.inputs,{enabled:'true',attempts:'3.5',name:'nightly',literal:'\${{ inputs.name }}'}); fs.appendFileSync(process.env.GITHUB_OUTPUT,'received=yes\\n');`,
  });
  result = await execute(make('consumer', {
    'with:flag': '\${{ inputs.enabled }}', 'with:count': '\${{ inputs.attempts }}', 'with:literal': '\${{ inputs.literal }}',
  }, { remote: true, uses }), result.state);
  assert.equal(result.code, 0);
  assert.equal(result.state.steps.consumer.outputs.received, 'yes');
  const runtime = new ActionRuntime(config);
  assert.equal(typeof runtime.context().inputs.enabled, 'boolean');
  assert.equal(typeof runtime.context().inputs.attempts, 'number');
  assert.equal(typeof runtime.context().github.event.inputs.enabled, 'string');
});

test('composite action inputs shadow workflow inputs while event inputs remain isolated', async t => {
  const { config } = await fixture(t);
  config.dispatch_context = true;
  config.dispatch_inputs = { message: 'workflow-value', enabled: false };
  config.event = { inputs: { message: 'workflow-value', enabled: 'false' } };
  const child = await action(config, 'dispatch-child', `inputs: {message: {}}
outputs: {message: {value: '\${{ steps.read.outputs.message }}'}}
runs:
  using: composite
  steps:
    - id: read
      shell: bash
      env:
        MESSAGE: \${{ inputs.message }}
        WORKFLOW_MESSAGE: \${{ github.event.inputs.message }}
      run: test "$MESSAGE" = child-value; test "$WORKFLOW_MESSAGE" = workflow-value; echo "message=$MESSAGE" >> "$GITHUB_OUTPUT"
`);
  const outer = await action(config, 'dispatch-outer', `inputs: {message: {}}
outputs: {message: {value: '\${{ steps.parent.outputs.message }}'}}
runs:
  using: composite
  steps:
    - uses: ${child}
      with: {message: child-value}
    - id: parent
      shell: bash
      env:
        MESSAGE: \${{ inputs.message }}
        WORKFLOW_MESSAGE: \${{ github.event.inputs.message }}
      run: test "$MESSAGE" = action-value; test "$WORKFLOW_MESSAGE" = workflow-value; echo "message=$MESSAGE" >> "$GITHUB_OUTPUT"
`);
  const runtime = new ActionRuntime(config);
  const result = await runtime.action(outer, { message: 'action-value' });
  assert.equal(result.code, 0);
  assert.equal(result.outputs.message, 'action-value');
  assert.deepEqual(runtime.context().inputs, config.dispatch_inputs);
  assert.equal(runtime.context().github.event.inputs.message, 'workflow-value');
});

test('pre/main/post and later steps receive fresh captured event files', async t => {
  const { config } = await fixture(t);
  config.dispatch_context = true;
  config.dispatch_inputs = { enabled: true };
  config.event = { inputs: { enabled: 'true' }, ref: 'refs/heads/main' };
  const verify = `const fs=require('fs'), assert=require('assert/strict'), filename=process.env.GITHUB_EVENT_PATH; assert.ok(filename); const event=JSON.parse(fs.readFileSync(filename,'utf8')); assert.equal(event.inputs.enabled,'true'); assert.equal(event.ref,'refs/heads/main'); fs.appendFileSync(process.env.GITHUB_WORKSPACE+'/event-phases',PHASE+'\\n'); fs.writeFileSync(filename,'{"inputs":{"enabled":"tampered"}}');`;
  const uses = await action(config, 'dispatch-events', 'runs: {using: node24, pre: pre.cjs, main: main.cjs, post: post.cjs}', {
    'pre.cjs': "const PHASE='pre';" + verify,
    'main.cjs': "const PHASE='main';" + verify,
    'post.cjs': "const PHASE='post';" + verify,
  });
  const runtime = new ActionRuntime(config);
  config.event.inputs.enabled = 'modified-after-construction';
  assert.equal((await runtime.action(uses)).code, 0);
  assert.equal(await runtime.posts(), 0);
  assert.equal(runtime.context().github.event.inputs.enabled, 'true');
  assert.equal(await fs.readFile(path.join(config.workspace, 'event-phases'), 'utf8'), 'pre\nmain\npost\n');
  await assert.rejects(fs.stat(runtime.context().github.event_path), { code: 'ENOENT' });
  const later = await execute({ ...config, event: { inputs: { enabled: 'true' }, ref: 'refs/heads/main' }, step: { id: 'later', remote: true, uses, env: {}, inputs: {} } }, runtime.state);
  assert.equal(later.code, 0);
  assert.equal((await execute({ ...config, event: { inputs: { enabled: 'true' }, ref: 'refs/heads/main' }, phase: 'post' }, later.state)).code, 0);
});

test('legacy action runtimes preserve missing dispatch and event contexts', async t => {
  const { config, runtime } = await fixture(t);
  assert.equal(Object.hasOwn(runtime.context(), 'inputs'), false);
  assert.equal(Object.hasOwn(runtime.context().github, 'event'), false);
  assert.equal(Object.hasOwn(runtime.context().github, 'event_path'), false);
  assert.equal(evaluate('!github.event', runtime.context()), true);
  assert.equal(evaluate("github.event.ref == ''", runtime.context()), true);
  assert.equal(evaluate("github.event_path == ''", runtime.context()), true);
  assert.throws(() => evaluate('inputs', runtime.context()));
  assert.throws(() => new ActionRuntime({ ...config, dispatch_inputs: { enabled: true } }));
  assert.throws(() => new ActionRuntime({ ...config, event: { ref: 'refs/heads/main' } }));
  const inheritedEventPath = process.env.GITHUB_EVENT_PATH;
  assert.equal(runtime.environment().GITHUB_EVENT_PATH, inheritedEventPath);
  const uses = await action(config, 'legacy-event', 'runs: {using: node24, main: main.cjs}', {
    'main.cjs': `const fs=require('fs'), assert=require('assert/strict'); assert.equal(process.env.GITHUB_EVENT_PATH,${JSON.stringify(inheritedEventPath)}); assert.deepEqual(fs.readdirSync(process.env.RUNNER_TEMP).filter(name=>name.startsWith('_event-')),[]); fs.appendFileSync(process.env.GITHUB_OUTPUT,'legacy=yes\\n');`,
  });
  const result = await execute({ ...config, step: { id: 'legacy', remote: true, uses, env: {}, inputs: {}, templates: { if: '!github.event' } } });
  assert.equal(result.code, 0);
  assert.equal(result.state.steps.legacy.outputs.legacy, 'yes');
});

test('dispatch runtime defaults new contexts and rejects malformed or oversized payloads', async t => {
  const { config } = await fixture(t);
  config.dispatch_context = true;
  const runtime = new ActionRuntime(config);
  assert.deepEqual(runtime.context().inputs, {});
  assert.deepEqual(runtime.context().github.event, {});
  const uses = await action(config, 'empty-event', 'runs: {using: node24, main: main.cjs}', {
    'main.cjs': `const fs=require('fs'), assert=require('assert/strict'); assert.deepEqual(JSON.parse(fs.readFileSync(process.env.GITHUB_EVENT_PATH,'utf8')),{});`,
  });
  assert.equal((await runtime.action(uses)).code, 0);
  for (const dispatch_inputs of [[], 'bad', { nested: {} }, { nullable: null }, { invalid: NaN }, { invalid: Infinity }, { nul: 'a\0b' }, { constructor: 'bad' }, { Name: 'one', name: 'two' }, { 'bad.name': 'bad' }, Object.fromEntries(Array.from({ length: 26 }, (_, n) => ['x' + n, ''])), { large: '密'.repeat(22000) }]) {
    assert.throws(() => new ActionRuntime({ ...config, dispatch_inputs }));
  }
  for (const event of [[], 'bad', { large: '密'.repeat(66000) }]) assert.throws(() => new ActionRuntime({ ...config, event }));
});

test('merge group dispatch exposes its captured event file to steps', async t => {
  const { config } = await fixture(t);
  config.dispatch_context = true;
  config.context = { event_name: 'merge_group', ref: 'refs/heads/gh-readonly-queue/master/pr-1-abc' };
  config.event = {
    action: 'checks_requested',
    ref: config.context.ref,
    merge_group: {
      base_sha: 'base-sha',
      base_ref: 'refs/heads/master',
      head_sha: 'candidate-sha',
      head_ref: config.context.ref,
    },
  };
  const runtime = new ActionRuntime(config);
  const uses = await action(config, 'merge-group-event', 'runs: {using: node24, main: main.cjs}', {
    'main.cjs': `const fs=require('fs'), assert=require('assert/strict'); const filename=process.env.GITHUB_EVENT_PATH; assert.ok(filename); assert.equal(process.env.GITHUB_EVENT_NAME,'merge_group'); assert.equal(process.env.GITHUB_REF,${JSON.stringify(config.context.ref)}); assert.deepEqual(JSON.parse(fs.readFileSync(filename,'utf8')),${JSON.stringify(config.event)}); fs.appendFileSync(process.env.GITHUB_OUTPUT,'event_path='+filename+'\\n');`,
  });
  const result = await runtime.action(uses);
  assert.equal(result.code, 0);
  assert.ok(result.outputs.event_path.startsWith(config.temp));
  await assert.rejects(fs.stat(result.outputs.event_path), { code: 'ENOENT' });
});

test('repository variables snapshot preserves strings, missing values and nonrecursive delivery', async t => {
  const { config } = await fixture(t);
  config.variables_context = true;
  config.dispatch_context = true;
  config.variables = { OPENSEEK_S3_REGION: 'ap-east-1', SWITCH: 'false', COUNT: '2.5', EMPTY: '', LITERAL: '${{ vars.SWITCH }}' };
  const runtime = new ActionRuntime(config);
  config.variables.OPENSEEK_S3_REGION = 'changed-after-construction';
  assert.equal(evaluate('VaRs.openseek_s3_region', runtime.context()), 'ap-east-1');
  assert.equal(evaluate('vars.MISSING', runtime.context()), '');
  assert.equal(evaluate('toJSON(vars.SWITCH)', runtime.context()), '"false"');
  assert.equal(evaluate('toJSON(vars.COUNT)', runtime.context()), '"2.5"');
  assert.equal(runtime.environment().OPENSEEK_S3_REGION, process.env.OPENSEEK_S3_REGION);
  assert.deepEqual(runtime.state.masks, []);
  const step = { id: 'vars', shell: 'bash', run: `test "$REGION" = ap-east-1; test "$LITERAL" = '$''{{ vars.SWITCH }}'; echo vars=ok >> "$GITHUB_OUTPUT"`, env: {}, inputs: {}, templates: {
    if: "vars.SWITCH == 'false' && vars.MISSING == ''",
    'env:REGION': '${{ vars.OPENSEEK_S3_REGION }}',
    'env:LITERAL': '${{ vars.LITERAL }}',
  } };
  const result = await execute({ ...config, variables: runtime.variables, step });
  assert.equal(result.code, 0);
  assert.equal(result.state.steps.vars.outputs.vars, 'ok');
  const outputs = await resolveJobOutputs({ region: '${{ vars.OPENSEEK_S3_REGION }}', missing: '${{ vars.MISSING }}', literal: '${{ vars.LITERAL }}' }, runtime.context());
  assert.deepEqual({ ...outputs }, { region: 'ap-east-1', literal: '${{ vars.SWITCH }}' });
});

test('repository variables stay visible through composites and JavaScript pre main post', async t => {
  const { config } = await fixture(t);
  config.variables_context = true;
  config.dispatch_context = true;
  config.variables = { REGION: 'eu-west-1', RUN: 'yes' };
  const verify = `const fs=require('fs'), assert=require('assert/strict'); assert.equal(process.env.INPUT_REGION,'eu-west-1'); fs.appendFileSync(process.env.GITHUB_WORKSPACE+'/vars-phases',PHASE+'\\n');`;
  const uses = await action(config, 'vars-js', "inputs: {region: {}}\nruns: {using: node24, pre: pre.cjs, pre-if: \"vars.RUN == 'yes'\", main: main.cjs, post: post.cjs, post-if: \"vars.RUN == 'yes'\"}", {
    'pre.cjs': "const PHASE='pre';" + verify,
    'main.cjs': "const PHASE='main';" + verify,
    'post.cjs': "const PHASE='post';" + verify,
  });
  const composite = await action(config, 'vars-composite', `inputs: {region: {}}
outputs: {region: {value: '\${{ steps.read.outputs.region }}'}}
runs:
  using: composite
  steps:
    - uses: ${uses}
      with: {region: '\${{ vars.REGION }}'}
    - id: read
      shell: bash
      env:
        REGION: \${{ vars.REGION }}
        LOCAL: \${{ inputs.region }}
      run: test "$REGION" = eu-west-1; test "$LOCAL" = local-value; echo region=$REGION >> "$GITHUB_OUTPUT"
`);
  const runtime = new ActionRuntime(config);
  const result = await runtime.action(composite, { region: 'local-value' });
  assert.equal(result.code, 0);
  assert.equal(result.outputs.region, 'eu-west-1');
  assert.equal(await runtime.posts(), 0);
  assert.equal(await fs.readFile(path.join(config.workspace, 'vars-phases'), 'utf8'), 'pre\nmain\npost\n');
  assert.equal(runtime.context().vars.REGION, 'eu-west-1');
});

test('repository variables enforce wire bounds and explicit version capability', async t => {
  const { config, runtime } = await fixture(t);
  assert.equal(Object.hasOwn(runtime.context(), 'vars'), false);
  assert.throws(() => evaluate('vars.MISSING', runtime.context()));
  assert.throws(() => new ActionRuntime({ ...config, variables: { REGION: 'region' } }));
  const modern = { ...config, variables_context: true };
  assert.deepEqual(new ActionRuntime(modern).context().vars, {});
  assert.equal(evaluate('vars.MISSING', new ActionRuntime(modern).context()), '');
  assert.equal(new ActionRuntime({ ...modern, variables: { TEXT: 'x'.repeat(49152) } }).context().vars.TEXT.length, 49152);
  assert.equal(Object.keys(new ActionRuntime({ ...modern, variables: Object.fromEntries(Array.from({ length: 500 }, (_, n) => ['V' + n, ''])) }).context().vars).length, 500);
  for (const variables of [[], 'bad', { NUM: 1 }, { FLAG: true }, { NESTED: {} }, { NIL: null }, { NULL: 'a\0b' }, { lower: 'case' }, { 'WITH-DASH': '' }, { '1START': '' }, { CONSTRUCTOR: 'bad' }, { GITHUB_TOKEN: 'bad' }, { RUNNER_NAME: 'bad' }, { MOONHUB_NAME: 'bad' }, { TEXT: '密'.repeat(16385) }, Object.fromEntries(Array.from({ length: 501 }, (_, n) => ['V' + n, ''])), Object.fromEntries(Array.from({ length: 6 }, (_, n) => ['V' + n, 'x'.repeat(49152)]))]) {
    assert.throws(() => new ActionRuntime({ ...modern, variables }));
  }
});

test('OIDC credentials reach scripts, composites and pre/main/post while reserved values cannot replace them', async t => {
  const {config} = await fixture(t);
  const oldToken = process.env.MOONHUB_ACTION_OIDC_TOKEN, oldURL = process.env.MOONHUB_ACTION_OIDC_URL;
  process.env.MOONHUB_ACTION_OIDC_TOKEN = 'oidc-request-token';
  process.env.MOONHUB_ACTION_OIDC_URL = 'https://issuer.example/token?attempt_id=1';
  let runtime;
  try { runtime = new ActionRuntime(config); }
  finally {
    if (oldToken === undefined) delete process.env.MOONHUB_ACTION_OIDC_TOKEN; else process.env.MOONHUB_ACTION_OIDC_TOKEN = oldToken;
    if (oldURL === undefined) delete process.env.MOONHUB_ACTION_OIDC_URL; else process.env.MOONHUB_ACTION_OIDC_URL = oldURL;
  }
  const uses = await action(config, 'oidc', 'runs: {using: node24, pre: main.cjs, main: main.cjs, post: main.cjs}', {
    'main.cjs': `if(process.env.ACTIONS_ID_TOKEN_REQUEST_TOKEN!=='oidc-request-token'||process.env.ACTIONS_ID_TOKEN_REQUEST_URL!=='https://issuer.example/token?attempt_id=1'||process.env.MOONHUB_ACTION_OIDC_TOKEN)process.exit(3);`,
  });
  assert.equal((await runtime.action(uses)).code, 0);
  assert.equal(await runtime.posts(), 0);
  assert.equal(runtime.environment({ACTIONS_ID_TOKEN_REQUEST_TOKEN:'spoof'}).ACTIONS_ID_TOKEN_REQUEST_TOKEN, 'oidc-request-token');
  assert.ok(runtime.state.masks.includes('oidc-request-token'));
  const unprivileged = new ActionRuntime(config);
  assert.equal(unprivileged.environment({ACTIONS_ID_TOKEN_REQUEST_TOKEN:'spoof', ACTIONS_ID_TOKEN_REQUEST_URL:'https://evil.example'}).ACTIONS_ID_TOKEN_REQUEST_TOKEN, undefined);
  assert.equal(unprivileged.environment().ACTIONS_ID_TOKEN_REQUEST_URL, undefined);
  for (const name of ['ACTIONS_ID_TOKEN_REQUEST_URL', 'ACTIONS_ID_TOKEN_REQUEST_TOKEN']) {
    await assert.rejects(runtime.script(`echo '${name}=spoof' >> "$GITHUB_ENV"`, 'bash'), /Reserved or unsafe/);
    assert.equal(runtime.state.env[name], undefined);
  }
});

test('environment commands persist the disabled Gradle graph flag and protect GitHub context', async t => {
  const {config} = await fixture(t);
  const runtime = new ActionRuntime(config);
  const uses = await action(config, 'gradle-graph-flag', 'runs: {using: node24, main: main.cjs}', {
    'main.cjs': `require('node:fs').appendFileSync(process.env.GITHUB_ENV, 'GITHUB_DEPENDENCY_GRAPH_ENABLED=false\\n');`,
  });
  assert.equal((await runtime.action(uses)).code, 0);
  const later = new ActionRuntime(config, runtime.state);
  assert.equal(later.environment().GITHUB_DEPENDENCY_GRAPH_ENABLED, 'false');
  for (const command of ['GITHUB_DEPENDENCY_GRAPH_ENABLED=true', 'GITHUB_TOKEN=spoof', 'GITHUB_WORKSPACE=spoof']) {
    await assert.rejects(later.script(`echo '${command}' >> "$GITHUB_ENV"`, 'bash'), /Reserved or unsafe/);
  }
});

test('job API credential is host-bound, masked, scoped to one invocation and usable as github.token', async t => {
  const {config}=await fixture(t);
  const old=process.env.MOONHUB_ACTION_API_TOKEN;
  const token='d'.repeat(64);process.env.MOONHUB_ACTION_API_TOKEN=token;
  t.after(()=>{if(old===undefined)delete process.env.MOONHUB_ACTION_API_TOKEN;else process.env.MOONHUB_ACTION_API_TOKEN=old});
  const runtime=new ActionRuntime(config);
  assert.equal(runtime.context().github.token,token);
  assert.ok(runtime.state.masks.includes(token));
  let directory;
  runtime.process=async(program,args,env)=>{
    directory=env.GH_CONFIG_DIR;
    assert.equal(env.GH_HOST,'moonhub.example');
    assert.equal(env.GH_TOKEN,undefined);
    assert.equal(env.MOONHUB_ACTION_API_TOKEN,undefined);
    const hosts=JSON.parse(await fs.readFile(path.join(directory,'hosts.yml'),'utf8'));
    assert.deepEqual(Object.keys(hosts),['moonhub.example']);
    assert.equal(hosts['moonhub.example'].oauth_token,token);
    assert.equal((await fs.stat(path.join(directory,'hosts.yml'))).mode&0o777,0o600);
    return 0;
  };
  assert.equal((await runtime.script('true','bash','.',{GH_TOKEN:token})).code,0);
  assert.equal(await fs.stat(directory).then(()=>true,()=>false),false);
});

test('public run identity, workflow run number and attempts reach expressions and child environment', async t => {
  const { config } = await fixture(t);
  for (const attempt of ['1', '2', '3']) {
    const runtime = new ActionRuntime({ ...config, run_id: String(100 + Number(attempt)), context: { run_id: '100', run_number: '4', run_attempt: attempt } });
    assert.equal(evaluate('github.run_id', runtime.context()), '100');
    assert.equal(evaluate('github.run_number', runtime.context()), '4');
    assert.equal(evaluate('github.run_attempt', runtime.context()), attempt);
    assert.equal(runtime.environment().GITHUB_RUN_ID, '100');
    assert.equal(runtime.environment().GITHUB_RUN_NUMBER, '4');
    assert.equal(runtime.environment().GITHUB_RUN_ATTEMPT, attempt);
  }
});

test('scheduler and runner share extended scheduling expression cases', async () => {
  const fixture = JSON.parse(await fs.readFile(new URL('../../../moonhub_server/pipeline/workflow/fixtures/expression-scheduling.json', import.meta.url), 'utf8'));
  for (const [expression, expected] of fixture.valid) assert.deepEqual(JSON.parse(JSON.stringify(evaluate(expression, fixture.context))), expected, expression);
  for (const expression of fixture.invalid) assert.throws(() => evaluate(expression, fixture.context), undefined, expression);
});

test('step reports combine summaries and mask structured annotations without changing exit status', async t => {
  const { config } = await fixture(t);
  const output = captureStdout(t);
  config.reports_enabled = true;
  const first = await execute({ ...config, step: { id: 'one', run: `printf '::add-mask::report-secret\n'; printf '## First report-secret\n' >> "$GITHUB_STEP_SUMMARY"; printf '::error file=src/main.mbt,line=12,endLine=14,col=2,endColumn=5,title=Unsafe %%3Ctag%%3E::bad report-secret\n'` } });
  assert.equal(first.code, 0);
  const second = await execute({ ...config, step: { id: 'two', run: `printf '## Second\n<script>unsafe</script>\n' >> "$GITHUB_STEP_SUMMARY"; printf '::warning::later warning\n'` } }, first.state);
  const { reportSnapshot } = await import('./reports.mjs');
  const report = reportSnapshot(second.state);
  assert.equal(report.revision, 1);
  assert.deepEqual(report.entries.map(e => e.step_id), ['one', 'two']);
  assert.equal(report.entries[0].summary, '## First ***\n');
  assert.deepEqual(report.entries[0].annotations[0], { severity: 'error', message: 'bad ***', title: 'Unsafe %3Ctag%3E', file: 'src/main.mbt', line: 12, end_line: 14, column: 2, end_column: 5 });
  assert.match(report.entries[1].summary, /<script>/); // Server applies the shared safe Markdown renderer.
  assert.equal(report.entries[1].annotations[0].severity, 'warning');
  assert.equal(reportSnapshot(second.state).revision, 2);
  assert.ok(!output().includes('report-secret'));
  assert.match(output(), /::error file=src\/main\.mbt,line=12,endLine=14,col=2,endColumn=5,title=Unsafe %3Ctag%3E::bad \*\*\*\n::warning::later warning\n/);
});

test('pre main and post reports retain the originating workflow step', async t => {
  const { config } = await fixture(t);
  const output = captureStdout(t);
  config.reports_enabled = true;
  const uses = await action(config, 'reporting', 'runs:\n  using: node20\n  pre: pre.cjs\n  main: main.cjs\n  post: post.cjs\n', Object.fromEntries(['pre', 'main', 'post'].map(phase => [phase + '.cjs', `require('node:fs').appendFileSync(process.env.GITHUB_STEP_SUMMARY, '${phase}\\n'); console.log('::notice::${phase}');`])));
  const main = await execute({ ...config, step: { id: 'report-action', remote: true, uses, inputs: {}, env: {} } });
  const post = await execute({ ...config, phase: 'post' }, main.state);
  const { reportSnapshot } = await import('./reports.mjs');
  const report = reportSnapshot(post.state);
  assert.equal(post.code, 0);
  assert.equal(report.entries.length, 1);
  assert.equal(report.entries[0].step_id, 'report-action');
  assert.equal(report.entries[0].summary, 'pre\nmain\npost\n');
  assert.deepEqual(report.entries[0].annotations.map(a => a.message), ['pre', 'main', 'post']);
  assert.equal(output(), '::notice::pre\n::notice::main\n::notice::post\n');
});

test('reports enforce aggregate byte count annotation count and source position bounds', async () => {
  const { captureReport, reportSnapshot, annotation } = await import('./reports.mjs');
  const state = { masks: [] };
  captureReport(state, 'first', 'a'.repeat(1048575), []);
  captureReport(state, 'second', '界'.repeat(20), Array.from({length:201}, () => annotation('notice', 'hello', {line:'1',col:'999999999999'})));
  const report = reportSnapshot(state);
  assert.equal(report.truncated, true);
  assert.ok(report.entries.reduce((n,e) => n + Buffer.byteLength(e.summary), 0) <= 1048576);
  assert.equal(report.entries.flatMap(e => e.annotations).length, 200);
  assert.equal(report.entries[1].annotations[0].column, 0);
  assert.equal(annotation('error', 'x', {line:'-4',col:'2'}).column, 0);
  assert.equal(annotation('notice', 'x', {line:'1',endLine:'2',col:'10',endColumn:'2'}).end_column, 2);
});

test('report limits apply after masking and after later masks expand existing reports', async () => {
  const { captureReport, reportSnapshot, annotation, summaryLimit } = await import('./reports.mjs');
  const masks = { masks: ['x'] };
  const original = annotation('notice', 'x' + 'm'.repeat(16383), {
    title: 'x' + '界'.repeat(66) + '.', file: 'x' + 'f'.repeat(1023),
  });
  captureReport(masks, 'first', '', [original]);
  const first = reportSnapshot(masks);
  assert.equal(first.truncated, true);
  const masked = first.entries[0].annotations[0];
  assert.ok(Buffer.byteLength(masked.message) <= 16384);
  assert.ok(Buffer.byteLength(masked.title) <= 200);
  assert.ok(Buffer.byteLength(masked.file) <= 1024);
  assert.ok(!masked.title.includes('\uFFFD'));
  assert.ok(masked.title.startsWith('***'));

  const later = { masks: [] };
  captureReport(later, 'first', 'x' + '.'.repeat(summaryLimit - 1), [original]);
  const before = reportSnapshot(later);
  assert.equal(before.truncated, false);
  later.masks.push('x');
  const after = reportSnapshot(later);
  assert.equal(after.revision, before.revision + 1);
  assert.equal(after.truncated, true);
  assert.equal(Buffer.byteLength(after.entries[0].summary), summaryLimit);
  assert.ok(after.entries[0].summary.startsWith('***'));
  assert.ok(Buffer.byteLength(after.entries[0].annotations[0].title) <= 200);
  assert.equal(before.entries[0].summary[0], 'x');
});

test('later masks keep aggregate annotation bytes within the wire limit', async () => {
  const { captureReport, reportSnapshot, annotation } = await import('./reports.mjs');
  const state = { masks: [] };
  const blank = annotation('notice', '', {});
  const overhead = Buffer.byteLength(JSON.stringify(blank));
  const value = { ...blank, message: 'x ' + 'm'.repeat(16384 - overhead - 2) };
  captureReport(state, 'first', '', Array.from({ length: 16 }, () => value));
  assert.equal(state.report_truncated, undefined);
  state.masks.push('x');
  const report = reportSnapshot(state);
  const annotations = report.entries.flatMap(e => e.annotations);
  assert.ok(annotations.reduce((n, a) => n + Buffer.byteLength(JSON.stringify(a)), 0) <= 262144);
  assert.equal(annotations.length, 15);
  assert.equal(report.truncated, true);
});

test('built-in MoonBit problem matcher extracts compiler boxes and test failures with workspace-relative paths', () => {
  const state = { masks: ['super-secret-token'] };
  const result = {};
  const out = [];
  const commands = new LogCommands(state, text => out.push(text), result, { workspace: '/work/repo' });
  const sample = [
    '\x1b[31mError: [4021]\x1b[0m',
    '     ╭─[ /work/repo/src/parser.mbt:42:7 ]',
    '     │',
    '  42 │   missing_fn(super-secret-token)',
    '     │   ────┬─────',
    '     │       ╰────── The value identifier missing_fn is unbound (super-secret-token).',
    '─────╯',
    'Warning: [0002]',
    '    ╭─[ ./src/util.mbt:10:3-10:12 ]',
    '    │',
    '    ╰─── Unused variable x',
    '────╯',
    '[acme/demo] test src/parser_wbtest.mbt:12 ("parses input") failed: src/parser_wbtest.mbt:18:5-18:30@acme/demo FAILED: `1 != 2`',
    '::stop-commands::end-stop',
    'Error: [9999]',
    '    ╭─[ /work/repo/src/ignored.mbt:1:1 ]',
    '    ╰─── Should be ignored while commands are stopped',
    '────╯',
    '::end-stop::',
  ].join('\n') + '\n';
  commands.write(Buffer.from(sample));
  commands.end();
  assert.equal(result.annotations.length, 3);
  assert.deepEqual(result.annotations[0], {
    severity: 'error',
    title: 'MoonBit Error [4021]',
    message: 'The value identifier missing_fn is unbound (***).',
    file: 'src/parser.mbt',
    line: 42,
    end_line: 42,
    column: 7,
    end_column: 7,
  });
  assert.deepEqual(result.annotations[1], {
    severity: 'warning',
    title: 'MoonBit Warning [0002]',
    message: 'Unused variable x',
    file: 'src/util.mbt',
    line: 10,
    end_line: 10,
    column: 3,
    end_column: 12,
  });
  assert.deepEqual(result.annotations[2], {
    severity: 'error',
    title: 'Test failed: parses input',
    message: 'FAILED: `1 != 2`',
    file: 'src/parser_wbtest.mbt',
    line: 18,
    end_line: 18,
    column: 5,
    end_column: 30,
  });
  assert.ok(!out.join('').includes('super-secret-token'));
});


test('report commands mask complete secrets before field normalization and truncation', async () => {
  const { captureReport, reportSnapshot } = await import('./reports.mjs');
  const secret = 'synthetic-report-credential';
  for (const mask of [secret, secret + '\nsynthetic-other-line', secret + '\r\r\nsynthetic-other-line', JSON.stringify({ tokens: [secret] })]) for (const [key, limit] of [['message', 16384], ['title', 200], ['file', 1024]]) {
    const state = { masks: [mask] }, result = {};
    const commands = new LogCommands(state, () => {}, result);
    const text = '.'.repeat(limit - secret.length + 1) + secret;
    commands.write(Buffer.from(key === 'message' ? `::notice::${text}\n` : `::notice ${key}=${text}::ok\n`));
    commands.end();
    captureReport(state, 'first', '', result.annotations);
    const report = reportSnapshot(state);
    assert.ok(report.entries[0].annotations[0][key].endsWith('***'));
    assert.ok(!JSON.stringify(report).includes(secret.slice(0, -1)));
    assert.equal(report.truncated, false);
  }
  const state = { masks: ['synthetic\x01credential'] }, result = {};
  const commands = new LogCommands(state, () => {}, result);
  commands.write(Buffer.from('::notice::synthetic\x01credential\n'));
  commands.end();
  captureReport(state, 'first', '', result.annotations);
  assert.equal(reportSnapshot(state).entries[0].annotations[0].message, '***');
});

test('reports flag field truncation and mask summary secrets before aggregate truncation', async () => {
  const { captureReport, reportSnapshot, summaryLimit } = await import('./reports.mjs');
  const secret = 'synthetic-summary-credential';
  const state = { masks: [JSON.stringify({ token: secret })] }, result = {};
  const commands = new LogCommands(state, () => {}, result);
  commands.write(Buffer.from('::notice title=' + '界'.repeat(80) + '::' + 'm'.repeat(16385) + '\n'));
  commands.end();
  assert.equal(state.report_truncated, true);
  captureReport(state, 'first', '.'.repeat(summaryLimit - 5), result.annotations);
  captureReport(state, 'second', secret + ' tail', []);
  const report = reportSnapshot(state);
  assert.equal(report.truncated, true);
  assert.equal(report.entries[1].summary, '*** t');
  assert.ok(!report.entries[0].annotations[0].title.includes('\uFFFD'));
  assert.ok(Buffer.byteLength(report.entries[0].annotations[0].title) <= 200);
});

test('oversized summary command files are rejected without publishing a truncated secret', async t => {
  const { config } = await fixture(t);
  const { readBounded } = await import('./runtime.mjs');
  const secret = 'synthetic-summary-file-credential';
  const filename = path.join(config.temp, 'summary-overflow');
  await fs.writeFile(filename, '.'.repeat(1048576 - secret.length + 1) + secret);
  await assert.rejects(readBounded(filename), /file exceeds limits/);
});

test('post writes a conclusion matching its process exit status', async t => {
  const { encodeState } = await import('./state.mjs');
  const { fileURLToPath } = await import('node:url');
  const key = 'a'.repeat(64);
  for (const status of [0, 8]) {
    const { config, runtime, root } = await fixture(t);
    const cleanup = await action(config, 'cleanup', 'runs: {using: node24, main: main.cjs, post: post.cjs}', {
      'main.cjs': '', 'post.cjs': 'process.exit(' + status + ')',
    });
    assert.equal((await runtime.action(cleanup)).code, 0);
    const plan = path.join(root, 'plan.json'), state = path.join(root, 'state');
    const result_file = path.join(root, 'result.json');
    await fs.writeFile(plan, JSON.stringify({ ...config, phase: 'Post', result_file }));
    await fs.writeFile(state, encodeState(runtime.state, key));
    const child = spawnSync(process.execPath, [fileURLToPath(new URL('./runtime.mjs', import.meta.url)), plan, state], {
      env: { ...process.env, MOONHUB_ACTION_STATE_KEY: key }, encoding: 'utf8',
    });
    assert.equal(child.status, status, child.stderr);
    assert.deepEqual(JSON.parse(await fs.readFile(result_file, 'utf8')), {
      conclusion: status === 0 ? 'success' : 'failure', outputs: {},
    });
  }
});

test('Node phases discriminate script, action and post without a synthetic step', () => {
  const common = { id: 'build' };
  const script = { run: 'true', shell: 'bash', working_directory: '.' };
  const action = { reference: {kind:'github', repository:'org/repo', path:'sub', revision:'v1'}, inputs:{} };
  assert.throws(() => decodeNodePhase(['Run', {...common,templates:{run:'exit 1'}}, script]));
  assert.throws(() => decodeNodePhase(['Action', common, {...action,inputs:{token:['Secret','TOKEN']}}]));
  const typed = decodeNodePhase(['Action', common, {...action,inputs:{empty:['Literal',''],value:['Template','${{ github.sha }}']}}]);
  assert.equal(typed.step.inputs.empty, '');
  assert.equal(typed.step.templates['with:value'], '${{ github.sha }}');
  assert.deepEqual(decodeNodePhase('Post'), {phase:'post'});
  assert.equal(decodeNodePhase(['Run', common, script]).step.run, 'true');
  assert.equal(decodeNodePhase(['Action', common, action]).step.uses, 'org/repo/sub@v1');
  for (const bad of [null, 'post', ['Post',common,script], ['Action',common,script], ['Run',common,action], ['Unknown', common, action], ['Run',{...common,uses:'other'},script]]) {
    assert.throws(() => decodeNodePhase(bad));
  }
});

test('multiline and JSON secret values are expanded across stdout logs, errors and job outputs', async t => {
  const { resolveJobOutputs } = await import('./runtime.mjs');
  const pemLine = 'MIIE-synthetic-private-key-line';
  const pemSecret = `-----BEGIN KEY-----\r\n${pemLine}\r\n-----END KEY-----`;
  const jsonLeaf = 'nested-json-secret-value';
  const jsonSecret = JSON.stringify({ auth: { token: jsonLeaf } });
  const state = { masks: [pemSecret, jsonSecret] };

  let logged = '';
  const commands = new LogCommands(state, chunk => { logged += chunk; }, {});
  commands.write(Buffer.from(`key=${pemLine} token=${jsonLeaf}\n`));
  commands.end();
  assert.equal(logged, 'key=*** token=***\n');

  const jsonMaskedState = { masks: [] };
  let addMaskLogged = '';
  const addMaskCommands = new LogCommands(jsonMaskedState, chunk => { addMaskLogged += chunk; }, {});
  addMaskCommands.write(Buffer.from(`::add-mask::${jsonSecret}\nleak=${jsonLeaf}\n`));
  addMaskCommands.end();
  assert.equal(addMaskLogged, 'leak=***\n');

  const outputs = await resolveJobOutputs(
    {
      leaked_line: '${{ steps.s.outputs.line }}',
      leaked_json: '${{ steps.s.outputs.json }}',
      clean: '${{ steps.s.outputs.clean }}',
    },
    { steps: { s: { outputs: { line: `x-${pemLine}-y`, json: `z-${jsonLeaf}`, clean: 'safe' } } } },
    [pemSecret, jsonSecret],
  );
  assert.deepEqual({ ...outputs }, { clean: 'safe' });

  const { runtime } = await fixture(t);
  runtime.state.masks.push(pemSecret, jsonSecret);
  let stderr = '';
  const origWrite = process.stderr.write;
  process.stderr.write = chunk => { stderr += String(chunk); return true; };
  try {
    runtime.error(new Error(`failed with ${pemLine} and ${jsonLeaf}`));
  } finally {
    process.stderr.write = origWrite;
  }
  assert.equal(stderr, 'runner: failed with *** and ***\n');
});

test('server and runner share secret expansion and masking fixtures', async () => {
  const { expandMasks, maskText } = await import('./masking.mjs');
  const fixture = JSON.parse(await fs.readFile(new URL('../../../moonhub_server/pipeline/workflow/fixtures/secret-masks.json', import.meta.url), 'utf8'));
  for (const item of fixture.cases) {
    assert.equal(maskText(item.input, expandMasks(item.secrets)), item.expected, item.name);
  }
});

test('runner env and report protocol rules stay in sync with moonhub_runner_protocol', async () => {
  const envMbt = await fs.readFile(new URL('../../../moonhub_runner_protocol/pipeline/protocol/env.mbt', import.meta.url), 'utf8');
  const reportsMbt = await fs.readFile(new URL('../../../moonhub_runner_protocol/pipeline/protocol/reports.mbt', import.meta.url), 'utf8');
  const { validEnvName } = await import('./commands.mjs');
  const { summaryLimit } = await import('./reports.mjs');
  const listFor = name => [...envMbt.match(new RegExp(`pub let ${name}[\\s\\S]*?=\\s*\\[([\\s\\S]*?)\\]`))[1].matchAll(/"([^"]+)"/g)].map(m => m[1]);
  for (const prefix of listFor('reserved_env_prefixes')) {
    assert.equal(validEnvName(`${prefix}TEST`), false, prefix);
    assert.equal(validEnvName(`${prefix.toLowerCase()}test`), false, prefix);
  }
  for (const name of listFor('reserved_env_names')) {
    assert.equal(validEnvName(name), false, name);
    assert.equal(validEnvName(name.toLowerCase()), false, name);
  }
  assert.equal(validEnvName('NORMAL_VAR_1'), true);
  const mbtSummaryLimit = Number(reportsMbt.match(/pub let report_summary_limit\s*:\s*Int32\s*=\s*(\d+)/)[1]);
  assert.equal(summaryLimit, mbtSummaryLimit);
});
