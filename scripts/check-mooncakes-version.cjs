const assert = require('node:assert/strict');
const { execFileSync } = require('node:child_process');
const { createHash } = require('node:crypto');
const { appendFileSync, readFileSync } = require('node:fs');
const moduleName = 'hackwaly/moonhub';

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

function moduleVersion(manifest) {
  assert.equal(manifestField(manifest, 'name'), moduleName, 'Unexpected module name in moon.mod');
  return parseVersion(manifestField(manifest, 'version'));
}

function compareWithProduction(candidate, production) {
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

async function checkMooncakesVersion(manifest, fetchManifest = fetch, { packageChecksum, productionManifest } = {}) {
  const candidate = moduleVersion(manifest);
  if (productionManifest !== undefined) {
    const bump = compareWithProduction(candidate, moduleVersion(productionManifest));
    if (!bump.publish) return bump;
  }

  // Query the public manifest used by `moon view --versions`, including yanked releases.
  const manifestUrl = `https://mooncakes.io/api/v0/manifest/${moduleName}`;
  const response = await fetchManifest(manifestUrl, { signal: AbortSignal.timeout(15_000) });
  assert.ok(response.ok, `Mooncakes manifest request failed with HTTP ${response.status}`);
  const history = await response.json();
  assert.ok(history?.module === moduleName && Array.isArray(history.versions) && history.versions.length > 0,
    `Expected published version history for ${moduleName}`);

  const versions = history.versions.map(release => parseVersion(release?.version));
  if (packageChecksum && versions.some(release => release.version === candidate.version)) {
    // A rerun can find an upload completed by an earlier attempt. Verify its bytes.
    const exact = await fetchManifest(`${manifestUrl}@${candidate.version}`, { signal: AbortSignal.timeout(15_000) });
    assert.ok(exact.ok, `Mooncakes release request failed with HTTP ${exact.status}`);
    const published = await exact.json();
    assert.ok(published?.module === moduleName && published.version === candidate.version,
      `Expected Mooncakes metadata for ${moduleName}@${candidate.version}`);
    const checksum = packageChecksum(moduleName, candidate.version);
    assert.ok(checksum === published.metadata?.checksum,
      `${moduleName}@${candidate.version} is already published with different package contents`);
    return { publish: false, message: `${moduleName}@${candidate.version} is already published with matching package contents` };
  }

  const highest = versions
    .reduce((highest, release) => compareVersions(release, highest) > 0 ? release : highest);
  assert.ok(compareVersions(candidate, highest) > 0,
    `${moduleName}@${candidate.version} must be newer than ${highest.version}, the highest published Mooncakes version`);
  return { publish: true, message: `${moduleName}@${candidate.version} is newer than ${highest.version}, the highest published Mooncakes version` };
}

async function main([mode, baseline]) {
  assert.ok(mode === undefined || ['--prepare-publish', '--check-bump', '--detect-bump'].includes(mode), 'Unknown version check mode');
  const manifest = readFileSync('moon.mod', 'utf8');
  const productionManifest = mode === '--check-bump' || mode === '--detect-bump' ? readFileSync(baseline, 'utf8') : undefined;
  const preparePublish = mode === '--prepare-publish';
  const packageChecksum = preparePublish ? (name, version) => {
    execFileSync('moon', ['package'], { stdio: 'inherit' });
    const zip = `_build/publish/${name.replace('/', '-')}-${version}.zip`;
    return createHash('sha256').update(readFileSync(zip)).digest('hex');
  } : undefined;
  const { publish, message } = mode === '--detect-bump'
    ? compareWithProduction(moduleVersion(manifest), moduleVersion(productionManifest))
    : await checkMooncakesVersion(manifest, fetch, { packageChecksum, productionManifest });
  console.log(message);
  if (preparePublish || mode === '--detect-bump') appendFileSync(process.env.GITHUB_OUTPUT, `publish=${publish}\n`);
}

if (require.main === module) {
  main(process.argv.slice(2)).catch(error => {
    console.error(`Mooncakes version check failed: ${error.message}`);
    process.exitCode = 1;
  });
}

module.exports = { checkMooncakesVersion };
