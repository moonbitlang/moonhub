const assert = require('node:assert/strict');
const { execFileSync } = require('node:child_process');
const { createHash } = require('node:crypto');
const { appendFileSync, copyFileSync, existsSync, mkdirSync, readFileSync } = require('node:fs');
const { dirname, join, resolve } = require('node:path');
const { moduleVersion } = require('./check-mooncakes-version.cjs');
const { published } = require('./workspace-modules.cjs');

function registryDependencies(manifest) {
  const imports = [...manifest.matchAll(/^\s*import\s*\{([^}]*)\}/gm)];
  assert.ok(imports.length <= 1, 'Expected one module import block');
  const block = (imports[0]?.[1] ?? '').replace(/\/\/[^\n]*/g, '');
  const entries = block.split(',').map(entry => entry.trim()).filter(Boolean);
  const deps = Object.create(null);
  for (const entry of entries) {
    const pin = /^"([\w.-]+\/[\w.-]+)@([\w.+-]+)"$/.exec(entry);
    assert.ok(pin, 'Expected a versioned registry dependency in the packaged moon.mod: ' + entry);
    assert.ok(!Object.hasOwn(deps, pin[1]), 'Duplicate registry dependency: ' + pin[1]);
    deps[pin[1]] = pin[2];
  }
  return deps;
}

function checkPackages(stage, pending) {
  const moonHome = join(stage, 'moon');
  assert.ok(process.env.MOON_HOME && resolve(process.env.MOON_HOME) === moonHome,
    'Use the disposable release Moon home');
  const indexRoot = join(moonHome, 'registry', 'index', 'user');
  assert.ok(existsSync(indexRoot), 'Synchronize the Mooncakes index before checking archives');
  const modules = Object.values(published).filter(({ directory }) => pending.includes(directory));
  assert.equal(modules.length, pending.length, 'Invalid pending Mooncakes modules');
  const archives = modules.map(({ directory, name }) => {
    const { version } = moduleVersion(readFileSync(join(directory, 'moon.mod'), 'utf8'), name);
    execFileSync('moon', ['-C', directory, 'package'], { stdio: 'inherit' });
    return { directory, name, version, archive: resolve('_build/publish', name.replace('/', '-') + '-' + version + '.zip') };
  });
  for (const { directory, name, version, archive } of archives) {
    const extracted = join(stage, 'packages', directory);
    mkdirSync(extracted, { recursive: true });
    execFileSync('unzip', ['-q', archive, '-d', extracted], { stdio: 'inherit' });
    const manifest = readFileSync(join(extracted, 'moon.mod'), 'utf8');
    assert.equal(moduleVersion(manifest, name).version, version);
    console.log('Checking extracted Mooncakes archive ' + name + '@' + version);
    execFileSync('moon', ['-C', extracted, 'check', '--no-mbti', '--target-dir', join(extracted, 'target')], {
      stdio: 'inherit', env: { ...process.env, MOON_WORK: 'off', MOON_IGNORE_PREBUILD: '1' },
    });

    // The pinned Moon resolver reads these paths in its private index and ZIP cache.
    // Make the verified archive available to later packages exactly as after publication.
    const index = join(indexRoot, name + '.index');
    const previous = existsSync(index) ? readFileSync(index, 'utf8') : '';
    const rows = previous.split('\n').filter(Boolean).map(line => JSON.parse(line));
    assert.ok(!rows.some(row => row.version === version), name + '@' + version + ' already exists in the synchronized index');
    const cache = join(moonHome, 'registry', 'cache', name);
    mkdirSync(cache, { recursive: true });
    copyFileSync(archive, join(cache, version + '.zip'));
    const checksum = createHash('sha256').update(readFileSync(archive)).digest('hex');
    mkdirSync(dirname(index), { recursive: true });
    appendFileSync(index, (previous && !previous.endsWith('\n') ? '\n' : '') +
      JSON.stringify({ name, version, deps: registryDependencies(manifest), checksum }) + '\n');
  }
}

if (require.main === module) {
  try {
    const [stage, ...pending] = process.argv.slice(2);
    checkPackages(resolve(stage), pending);
  } catch (error) {
    console.error('Mooncakes archive check failed: ' + error.message);
    process.exitCode = 1;
  }
}

module.exports = { registryDependencies };
