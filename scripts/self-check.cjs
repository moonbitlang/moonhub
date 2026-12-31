const assert = require('node:assert/strict');
const crypto = require('node:crypto');
const fs = require('node:fs');
const path = require('node:path');
const { spawn, spawnSync } = require('node:child_process');
const { performance } = require('node:perf_hooks');

// Archive checkouts have no Git index. Track both content and the file set so
// fmt/info cannot silently modify, remove, or introduce generated interfaces.
function snapshotInputs(root) {
  const ignored = new Set(['.git', '.mooncakes', '.moon', '.home', '.tmp', '.agents', '.codex', '_build', 'target', 'node_modules']);
  const inputs = new Map();
  function visit(directory) {
    for (const entry of fs.readdirSync(path.join(root, directory), { withFileTypes: true })) {
      if (ignored.has(entry.name) || (!directory && entry.name === 'assets')) continue;
      const file = path.join(directory, entry.name);
      if (entry.isDirectory()) visit(file);
      else if (entry.isFile() && (/\.mbt(?:i|\.md)?$/.test(entry.name) || /^moon\.(pkg|mod)(\.json)?$/.test(entry.name))) {
        inputs.set(file, crypto.createHash('sha256').update(fs.readFileSync(path.join(root, file))).digest('hex'));
      }
    }
  }
  visit('');
  return inputs;
}

function assertUnchanged(before, after) {
  const changed = [...new Set([...before.keys(), ...after.keys()])]
    .filter(file => before.get(file) !== after.get(file)).sort()
    .map(file => `${!before.has(file) ? 'added' : !after.has(file) ? 'deleted' : 'modified'} ${file}`);
  assert.equal(changed.length, 0, 'moon fmt/info changed inputs:\n' + changed.join('\n'));
}

function runStage(name, command, args, { cwd, timeoutMs, progressMs = 30000, log = console.log, env = process.env }) {
  const started = performance.now();
  const elapsed = () => ((performance.now() - started) / 1000).toFixed(1) + 's';
  log(`[self-check] START ${name} (timeout ${timeoutMs / 1000}s)`);
  return new Promise((resolve, reject) => {
    // The runner uses Linux. A separate group lets a stage deadline stop npm's
    // child processes too, instead of leaving installers behind after failure.
    const child = spawn(command, args, { cwd, env, stdio: 'inherit', detached: true });
    let timedOut = false;
    const progress = setInterval(() => log(`[self-check] RUNNING ${name} (${elapsed()})`), progressMs);
    const timeout = setTimeout(() => {
      timedOut = true;
      if (child.pid) {
        try { process.kill(-child.pid, 'SIGKILL'); } catch (error) {
          if (error.code !== 'ESRCH') child.kill('SIGKILL');
        }
      }
    }, timeoutMs);
    const cleanup = () => { clearInterval(progress); clearTimeout(timeout); };
    child.once('error', error => {
      cleanup();
      log(`[self-check] FAIL ${name} (${elapsed()}): ${error.message}`);
      reject(error);
    });
    child.once('close', (code, signal) => {
      cleanup();
      if (!timedOut && code === 0) {
        log(`[self-check] PASS ${name} (${elapsed()})`);
        resolve();
      } else {
        const error = new Error(`${name}: ${timedOut ? 'timed out' : `exit ${code}, signal ${signal || 'none'}`} after ${elapsed()}`);
        log(`[self-check] FAIL ${error.message}`);
        reject(error);
      }
    });
  });
}

function compilerVersion(root, env) {
  const result = spawnSync('moonc', ['-v'], { cwd: root, env, encoding: 'utf8', timeout: 30000 });
  if (result.error || result.status !== 0) return undefined;
  return result.stdout.trim().match(/^v(\d+\.\d+\.\d+(?:-[a-zA-Z0-9]+(?:[.-][a-zA-Z0-9]+)*)?\+[a-zA-Z0-9]+(?:-[a-zA-Z0-9]+)*)(?:\s|$)/)?.[1];
}

function nativePackageSelectors(root, module, run = spawnSync) {
  const result = run('moon', ['-C', module, 'tree', '--package', '--json', '--target', 'native'], {
    cwd: root, encoding: 'utf8', timeout: 120000, maxBuffer: 20 * 1024 * 1024,
  });
  if (result.status !== 0) throw new Error(result.error?.message || `Could not read native package graph for ${module}`);
  const graph = JSON.parse(result.stdout);
  const moduleName = fs.readFileSync(path.join(root, module, 'moon.mod'), 'utf8')
    .match(/^name\s*=\s*"([^"]+)"/m)?.[1];
  assert.ok(moduleName, `Missing module name in ${module}/moon.mod`);
  return graph.root.map(id => graph.nodes[id])
    .filter(node => node.module === moduleName)
    .filter(node => {
      const manifest = path.join(root, module, node.rel, 'moon.pkg');
      if (!fs.existsSync(manifest)) return true;
      const targets = fs.readFileSync(manifest, 'utf8').match(/^supported_targets\s*=\s*"([^"]+)"/m)?.[1];
      return !targets || targets.split('+').includes('native');
    })
    .map(node => node.rel ? `${moduleName}/${node.rel}` : moduleName);
}

async function toolchainEnvironment(root, { env = process.env, run = runStage } = {}) {
  // Local self-checks use the deployment pin. CI uses the toolchain selected by its workflow.
  // Never install through the image's shared library symlinks.
  const dockerfile = fs.readFileSync(path.join(root, 'deploy/base.Dockerfile'), 'utf8');
  const pins = [...dockerfile.matchAll(/^ARG MOONBIT_VERSION=(\d+\.\d+\.\d+(?:-[a-zA-Z0-9]+(?:[.-][a-zA-Z0-9]+)*)?\+[a-zA-Z0-9]+(?:-[a-zA-Z0-9]+)*)$/gm)];
  assert.equal(pins.length, 1, 'Expected one exact MOONBIT_VERSION pin in deploy/base.Dockerfile');
  const version = pins[0][1];
  if (env.CI === 'true') {
    assert.ok(compilerVersion(root, env), 'CI must select MoonBit before running self-check');
    return env;
  }
  if (compilerVersion(root, env) === version) return env;

  const home = path.join(root, '.tmp', 'self-check-moon', version);
  const selected = { ...env, MOON_HOME: home, PATH: path.join(home, 'bin') + path.delimiter + (env.PATH || '') };
  const receipt = path.join(home, '.moonhub-installed-version');
  const installed = fs.existsSync(receipt) && fs.readFileSync(receipt, 'utf8') === version;
  if (!installed || compilerVersion(root, selected) !== version) {
    fs.mkdirSync(home, { recursive: true });
    fs.rmSync(receipt, { force: true });
    await run('Pinned MoonBit toolchain', 'sh', ['deploy/install-moonbit.sh', version],
      { cwd: root, env: selected, timeoutMs: 300000 });
    assert.equal(compilerVersion(root, selected), version, 'Installed MoonBit compiler does not match the deployment pin');
    fs.writeFileSync(receipt, version);
  }
  return selected;
}

async function checkInputs(root, run) {
  const { directories: modules } = require('./workspace-modules.cjs');
  const before = snapshotInputs(root);
  for (const module of modules) {
    await run(`MoonBit check ${module}`, 'moon', ['-C', module, 'check', '--deny-warn']);
  }
  await run('MoonBit format', 'moon', ['fmt']);
  for (const module of modules) {
    await run(`MoonBit interfaces ${module}`, 'moon', ['-C', module, 'info']);
  }
  assertUnchanged(before, snapshotInputs(root));
  await run('Package boundaries', process.execPath, ['scripts/check-package-boundaries.cjs']);
}

function parseSelfCheckArgs(argv) {
  let inputsOnly = false;
  let shard = null;
  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    if (arg === '--check-inputs') {
      inputsOnly = true;
    } else if (arg === '--shard') {
      if (shard !== null || i + 1 >= argv.length) {
        throw new Error('Usage: node scripts/self-check.cjs [--check-inputs | --shard <index>/<total>]');
      }
      shard = argv[++i];
    } else if (arg.startsWith('--shard=')) {
      if (shard !== null) {
        throw new Error('Usage: node scripts/self-check.cjs [--check-inputs | --shard <index>/<total>]');
      }
      shard = arg.slice('--shard='.length);
    } else {
      throw new Error('Usage: node scripts/self-check.cjs [--check-inputs | --shard <index>/<total>]');
    }
  }
  if (inputsOnly && shard !== null) {
    throw new Error('Cannot combine --check-inputs with --shard');
  }
  let parsedShard = null;
  if (shard !== null) {
    const { parseShardSpec } = require('./test-module.cjs');
    parsedShard = { spec: shard, ...parseShardSpec(shard) };
  }
  return { inputsOnly, shard: parsedShard };
}

async function main() {
  const { inputsOnly, shard } = parseSelfCheckArgs(process.argv.slice(2));
  const root = path.resolve(__dirname, '..');
  const env = { ...(inputsOnly ? process.env : await toolchainEnvironment(root)), MOONHUB_RELEASE_GH: '1' };
  const run = (name, command, args, timeoutMs = 300000) => runStage(name, command, args, { cwd: root, timeoutMs, env });
  const runPrimaryChecks = !shard || shard.index === 1;
  const runIntegrationSmokes = !shard || shard.total === 1 || shard.index === 2;
  if (!inputsOnly) {
    await run('Toolchain versions', 'moon', ['version', '--all'], 30000);
    await run('Mooncakes index', 'moon', ['update']);
    await run('MoonBit dependencies', process.execPath, ['scripts/resolve-dependencies.cjs']);
  }
  if (inputsOnly || runPrimaryChecks) {
    await checkInputs(root, run);
  }
  if (inputsOnly) return;
  if (runPrimaryChecks) {
    await run('Wasm CLI build', 'moon', ['-C', 'moonhub', 'build', '--target', 'wasm', '--strip', '--deny-warn', 'cmd/moonhub']);
    await run('Wasm CLI tests', 'moon', ['-C', 'moonhub', 'test', '--target', 'wasm', '--strip', '--deny-warn', '-p', 'hackwaly/moonhub/cli']);
    for (const target of ['wasm', 'wasm-gc', 'js']) {
      for (const module of ['moonhub_shared_types', 'moonhub_domain', 'moonhub_api', 'moonhub_diff_protocol']) {
        // A trailing slash on moonhub_api also matches native-only server/web/api packages.
        const suffix = { moonhub_shared_types: '/', moonhub_api: '/v1' }[module] ?? '';
        await run(`${module} tests (${target})`, 'moon', ['-C', module, 'test', '--target', target, '--strip', '--deny-warn', '-p', 'hackwaly/' + module + suffix]);
      }
    }
    await run('Wasm client tests', 'moon', ['-C', 'moonhub_io', 'test', '--target', 'wasm', '--strip', '--deny-warn', 'client']);
    await run('Wasm CLI smoke', process.execPath, ['scripts/cli-wasm-smoke.cjs']);
  }
  if (runPrimaryChecks || runIntegrationSmokes) {
    await run('Native CLI build', 'moon', ['-C', 'moonhub', 'build', '--target', 'native', '--strip', '--deny-warn', 'cmd/moonhub']);
  }
  if (runPrimaryChecks) {
    await run('Script tests', process.execPath, ['--test',
      'scripts/self-check-test.cjs', 'scripts/pre-commit-hook-test.cjs', 'scripts/id-types-test.cjs',
      'scripts/resolve-dependencies-test.cjs', 'scripts/github-ci-test.cjs', 'scripts/setup-github-mirror-test.cjs',
      'scripts/development-ci-changes-test.cjs', 'scripts/linux-ci-smoke-test.cjs',
      'scripts/macos-guest-test.mjs', 'scripts/ssh-entrypoint-test.cjs']);
    await run('Production deployment regression', process.execPath, ['--test', 'scripts/production-deploy-test.cjs', 'scripts/github-deploy-test.cjs'], 600000);
  }
  if (runPrimaryChecks || runIntegrationSmokes) {
    await run('Storage SDK dependencies', 'npm', ['ci', '--prefix', 'moonhub_server/storage/s3', '--ignore-scripts', '--no-audit', '--no-fund']);
  }
  if (runPrimaryChecks) {
    await run('Storage SDK tests', process.execPath, ['--test', 'moonhub_server/storage/s3/backend.test.mjs']);
  }
  await run('Action runtime dependencies', 'npm', ['ci', '--prefix', 'moonhub_runner_runtime/runner/actions', '--ignore-scripts', '--no-audit', '--no-fund']);
  if (runPrimaryChecks) {
    await run('Action runtime tests', process.execPath, ['--test', 'moonhub_runner_runtime/runner/actions/runtime.test.mjs', 'moonhub_runner_runtime/runner/actions/containers.test.mjs', 'moonhub_runner_runtime/runner/actions/dependencies.test.mjs']);
  }
  await run('npm dependencies', 'npm', ['ci', '--prefix', 'js', '--no-audit', '--no-fund']);
  await run('Frontend build', 'npm', ['run', 'build', '--prefix', 'js']);
  await run('Diff worker build', 'moon', ['-C', 'moonhub_server', 'build', '--target', 'native', '--strip', '--deny-warn', 'cmd/moonhub-diff-worker']);
  await run('Native server build', 'moon', ['-C', 'moonhub_server', 'build', '--target', 'native', '--strip', '--deny-warn', '.'], 600000);
  for (const module of require('./workspace-modules.cjs').directories) {
    if (module === 'moonhub_server') {
      const args = ['scripts/test-module.cjs', module, ...(shard ? ['--shard', shard.spec] : [])];
      await run(`${module} native tests${shard ? ` (${shard.spec})` : ''}`, process.execPath, args, 2100000);
    } else if (runPrimaryChecks) {
      await run(`${module} native tests`, process.execPath, ['scripts/test-module.cjs', module],
        module === 'moonhub_runner_runtime' ? 1200000 : 600000);
    }
  }
  if (runIntegrationSmokes) {
    await run('Repository CLI integration', process.execPath, ['scripts/cli-smoke.cjs', '--repository-only'], 120000);
    await run('Repository deletion concurrency', process.execPath, ['scripts/repository-deletion-smoke.cjs'], 120000);
    await run('Merge comparison concurrency', process.execPath, ['scripts/mr-write-locks-smoke.cjs'], 120000);
    await run('Pull request history query plans', process.execPath, ['scripts/fixtures/pr-sha-history.cjs']);
    await run('S3 storage integration', process.execPath, ['scripts/storage-s3-smoke.mjs'], 300000);
    await run('Native runner build', 'moon', ['-C', 'moonhub_runner', 'build', '--target', 'native', '--strip', '--deny-warn', 'cmd/moonhub-runner']);
    await run('Disposable Linux VM lifecycle', process.execPath, ['scripts/linux-ci-lifecycle.cjs', '--linux-vm'], 180000);
    await run('Disposable Windows VM lifecycle', process.execPath, ['scripts/linux-ci-lifecycle.cjs', '--windows-vm'], 120000);
  }
  console.log('MOONHUB_SELF_CHECK_OK:' + (process.env.GITHUB_SHA || 'local'));
}

module.exports = { snapshotInputs, assertUnchanged, runStage, toolchainEnvironment, nativePackageSelectors, parseSelfCheckArgs };
if (require.main === module) main().catch(error => { console.error(error.message); process.exitCode = 1; });
