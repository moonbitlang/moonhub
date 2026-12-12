const assert = require('node:assert/strict');
const { execFileSync } = require('node:child_process');
const { createHash } = require('node:crypto');
const { appendFileSync, mkdtempSync, readFileSync, rmSync, writeFileSync } = require('node:fs');
const { tmpdir } = require('node:os');
const { join } = require('node:path');
const modules = {
  cli: { name: 'hackwaly/moonhub', directory: 'moonhub' },
  shared: { name: 'hackwaly/moonhub_shared', directory: 'moonhub_shared' },
  runner_protocol: { name: 'hackwaly/moonhub_runner_protocol', directory: 'moonhub_runner_protocol' },
  runner_runtime: { name: 'hackwaly/moonhub_runner_runtime', directory: 'moonhub_runner_runtime' },
  runner: { name: 'hackwaly/moonhub_runner', directory: 'moonhub_runner' },
};

function manifestField(manifest, field) {
  const matches = [...manifest.matchAll(new RegExp(`^[ \\t]*${field}[ \\t]*=[ \\t]*"([^"\\r\\n]+)"[ \\t]*(?://[^\\r\\n]*)?$`, 'gm'))];
  assert.equal(matches.length, 1, `Expected one ${field} field in moon.mod`);
  return matches[0][1];
}

function parseVersion(version) {
  const pattern = /^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)(?:-([\dA-Za-z-]+(?:\.[\dA-Za-z-]+)*))?(?:\+[\dA-Za-z-]+(?:\.[\dA-Za-z-]+)*)?$/;
  const match = typeof version === 'string' && version.match(pattern);
  assert.ok(match, `Invalid SemVer version ${JSON.stringify(version)}`);
  const prerelease = match[4]?.split('.') ?? [];
  assert.ok(!prerelease.some(part => /^0\d+$/.test(part)), `Invalid SemVer version ${version}`);
  return { version, core: match.slice(1, 4).map(BigInt), prerelease };
}

function compareVersions(left, right) {
  for (const [index, part] of left.core.entries()) {
    if (part !== right.core[index]) return part < right.core[index] ? -1 : 1;
  }

  if (!left.prerelease.length || !right.prerelease.length) {
    return Number(!left.prerelease.length) - Number(!right.prerelease.length);
  }
  for (let index = 0; index < Math.min(left.prerelease.length, right.prerelease.length); index++) {
    const a = left.prerelease[index];
    const b = right.prerelease[index];
    if (a === b) continue;

    const aNumeric = /^\d+$/.test(a);
    const bNumeric = /^\d+$/.test(b);
    if (aNumeric && bNumeric) return BigInt(a) < BigInt(b) ? -1 : 1;
    if (aNumeric !== bNumeric) return aNumeric ? -1 : 1;
    return a < b ? -1 : 1;
  }
  return left.prerelease.length - right.prerelease.length;
}

function moduleVersion(manifest, moduleName) {
  assert.equal(manifestField(manifest, 'name'), moduleName, 'Unexpected module name in moon.mod');
  return parseVersion(manifestField(manifest, 'version'));
}

function compareWithProduction(candidate, production, moduleName) {
  const unchanged = candidate.version === production.version;
  assert.ok(unchanged || compareVersions(candidate, production) > 0,
    `${moduleName}@${candidate.version} must have higher SemVer precedence than production version ${production.version}`);
  return {
    publish: !unchanged,
    message: unchanged
      ? `${moduleName}@${candidate.version} is unchanged from production. Skipping Mooncakes publication.`
      : `${moduleName} version increased from ${production.version} to ${candidate.version}`,
  };
}

async function checkMooncakesVersion(manifest, fetchManifest = fetch, {
  publishedPackageMatches, productionManifest, moduleName = modules.cli.name,
} = {}) {
  const candidate = moduleVersion(manifest, moduleName);
  if (productionManifest !== undefined) {
    const bump = compareWithProduction(candidate, moduleVersion(productionManifest, moduleName), moduleName);
    if (!bump.publish) return bump;
  }

  // Query the public manifest used by `moon view --versions`, including yanked releases.
  const manifestUrl = `https://mooncakes.io/api/v0/manifest/${moduleName}`;
  const response = await fetchManifest(manifestUrl, { signal: AbortSignal.timeout(15_000) });
  if (response.status === 404 && moduleName !== modules.cli.name) {
    return { publish: true, message: `${moduleName}@${candidate.version} is the first Mooncakes release` };
  }
  assert.ok(response.ok, `Mooncakes manifest request failed with HTTP ${response.status}`);
  const history = await response.json();
  assert.ok(history?.module === moduleName && Array.isArray(history.versions) && history.versions.length > 0,
    `Expected published version history for ${moduleName}`);

  const versions = history.versions.map(release => parseVersion(release?.version));
  if (publishedPackageMatches && versions.some(release => release.version === candidate.version)) {
    // A rerun can find an upload completed by an earlier attempt. Verify its bytes.
    const exact = await fetchManifest(`${manifestUrl}@${candidate.version}`, { signal: AbortSignal.timeout(15_000) });
    assert.ok(exact.ok, `Mooncakes release request failed with HTTP ${exact.status}`);
    const published = await exact.json();
    assert.ok(published?.module === moduleName && published.version === candidate.version,
      `Expected Mooncakes metadata for ${moduleName}@${candidate.version}`);
    const matches = await publishedPackageMatches(moduleName, candidate.version, published.metadata?.checksum);
    assert.ok(matches,
      `${moduleName}@${candidate.version} is already published with different package contents`);
    return { publish: false, message: `${moduleName}@${candidate.version} is already published with matching package contents` };
  }

  const highest = versions
    .reduce((highest, release) => compareVersions(release, highest) > 0 ? release : highest);
  assert.ok(compareVersions(candidate, highest) > 0,
    `${moduleName}@${candidate.version} must be newer than ${highest.version}, the highest published Mooncakes version`);
  return { publish: true, message: `${moduleName}@${candidate.version} is newer than ${highest.version}, the highest published Mooncakes version` };
}

function archiveContents(archivePath) {
  const names = execFileSync('unzip', ['-Z1', archivePath], { encoding: 'utf8' })
    .split('\n')
    .filter(name => name !== '' && !name.endsWith('/'))
    .sort();
  assert.equal(new Set(names).size, names.length, 'Mooncakes package archive contains duplicate paths');
  const contents = new Map();
  for (const name of names) {
    assert.ok(!name.startsWith('/') && !name.includes('\\') && !name.includes('\0') && !name.split('/').includes('..'),
      'Mooncakes package archive contains an invalid path');
    const entry = execFileSync('unzip', ['-p', archivePath, name], {
      maxBuffer: 256 * 1024 * 1024,
    });
    const stream = createHash('sha256').update(entry).digest();
    contents.set(name, { length: entry.length, digest: stream });
  }
  return contents;
}

function archiveContentsMatch(leftPath, rightPath) {
  const left = archiveContents(leftPath);
  const right = archiveContents(rightPath);
  if (left.size !== right.size) return false;
  for (const [name, entry] of left) {
    const other = right.get(name);
    if (!other || entry.length !== other.length || !entry.digest.equals(other.digest)) return false;
  }
  return true;
}

async function publishedPackageMatches(
  name,
  version,
  registryChecksum,
  localArchivePath,
  fetchPackage = fetch,
) {
  assert.match(registryChecksum ?? '', /^[0-9a-f]{64}$/, 'Published package metadata has no valid checksum');
  const response = await fetchPackage(`https://download.mooncakes.io/user/${name}/${version}.zip`, {
    signal: AbortSignal.timeout(60_000),
  });
  assert.ok(response.ok, `Mooncakes package download failed with HTTP ${response.status}`);
  const archive = Buffer.from(await response.arrayBuffer());
  assert.equal(createHash('sha256').update(archive).digest('hex'), registryChecksum,
    'Downloaded Mooncakes package does not match its registry checksum');

  const directory = mkdtempSync(join(tmpdir(), 'moonhub-mooncakes-package-'));
  const downloadedArchivePath = join(directory, 'published.zip');
  try {
    writeFileSync(downloadedArchivePath, archive);
    return archiveContentsMatch(downloadedArchivePath, localArchivePath);
  } finally {
    rmSync(directory, { recursive: true, force: true });
  }
}

async function main([mode, baseline]) {
  assert.ok(mode === undefined || ['--prepare-publish', '--check-bump', '--detect-bump'].includes(mode), 'Unknown version check mode');
  const selected = process.env.MOONHUB_MODULE || 'cli';
  assert.ok(Object.hasOwn(modules, selected), `Unknown MoonHub module ${selected}`);
  if (mode === '--prepare-publish') execFileSync('moon', ['work', 'sync'], { stdio: 'inherit' });
  const { name: moduleName, directory: moduleDirectory } = modules[selected];
  const manifest = readFileSync(`${moduleDirectory}/moon.mod`, 'utf8');
  const productionManifest = mode === '--check-bump' || mode === '--detect-bump' ? readFileSync(baseline, 'utf8') : undefined;
  const preparePublish = mode === '--prepare-publish';
  const verifyPublishedPackage = preparePublish ? (name, version, registryChecksum) => {
    execFileSync('moon', ['-C', moduleDirectory, 'package'], { stdio: 'inherit' });
    const localArchivePath = `_build/publish/${name.replace('/', '-')}-${version}.zip`;
    return publishedPackageMatches(name, version, registryChecksum, localArchivePath);
  } : undefined;
  const { publish, message } = mode === '--detect-bump'
    ? compareWithProduction(moduleVersion(manifest, moduleName), moduleVersion(productionManifest, moduleName), moduleName)
    : await checkMooncakesVersion(manifest, fetch, {
      publishedPackageMatches: verifyPublishedPackage,
      productionManifest,
      moduleName,
    });
  console.log(message);
  if (preparePublish || mode === '--detect-bump' || mode === '--check-bump') {
    const output = selected === 'cli' ? 'publish' : `publish_${selected}`;
    appendFileSync(process.env.GITHUB_OUTPUT, `${output}=${publish}\n`);
  }
}

if (require.main === module) {
  main(process.argv.slice(2)).catch(error => {
    console.error(`Mooncakes version check failed: ${error.message}`);
    process.exitCode = 1;
  });
}

module.exports = {
  archiveContentsMatch,
  checkMooncakesVersion,
  modules,
  moduleVersion,
  publishedPackageMatches,
};
