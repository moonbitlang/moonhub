const assert = require('node:assert/strict');
const { appendFileSync, readFileSync } = require('node:fs');
const skillName = 'moonhub';
const skillOwner = 'hackwaly';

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

function currentVersion() {
  const version = readFileSync('skills/moonhub.version', 'utf8').trim();
  parseVersion(version);
  const skill = readFileSync('skills/moonhub/SKILL.md', 'utf8');
  assert.match(skill, /^name: moonhub$/m, 'Skill name must match the published coordinate');
  const readme = readFileSync('README.md', 'utf8');
  assert.ok(readme.includes(`${skillOwner}/${skillName}@${version}`),
    `README.md must reference ${skillOwner}/${skillName}@${version}`);
  return parseVersion(version);
}

function checkBump(candidateVersion, baseline) {
  const candidate = parseVersion(candidateVersion);
  if (!baseline) return { publish: true, message: `First ${skillOwner}/${skillName} release ${candidate.version}` };
  const previous = parseVersion(baseline);
  if (candidate.version === previous.version) {
    return {
      publish: false,
      message: `${skillOwner}/${skillName}@${candidate.version} is unchanged from production. Skipping skill publication.`,
    };
  }
  const comparison = compareVersions(candidate, previous);
  assert.ok(comparison > 0,
    `${skillOwner}/${skillName}@${candidate.version} must have higher SemVer precedence than production version ${previous.version}`);
  return {
    publish: true,
    message: `${skillOwner}/${skillName} version increased from ${previous.version} to ${candidate.version}`,
  };
}

function checkRegistry(candidateVersion, registry) {
  const candidate = parseVersion(candidateVersion);
  assert.ok(Array.isArray(registry), 'Expected a JSON array from skills list --json');
  const matches = registry.filter(skill =>
    typeof skill?.owner === 'string' && skill.owner.toLowerCase() === skillOwner && skill.name === skillName);
  assert.ok(matches.length <= 1, `Expected one latest release for ${skillOwner}/${skillName}`);
  if (matches.length === 0) {
    return { publish: true, alreadyPublished: false, message: `No published ${skillOwner}/${skillName} release found` };
  }

  const latest = parseVersion(matches[0].version);
  if (candidate.version === latest.version) {
    return {
      publish: false,
      alreadyPublished: true,
      message: `${skillOwner}/${skillName}@${candidate.version} is already published`,
    };
  }
  const comparison = compareVersions(candidate, latest);
  assert.ok(comparison > 0,
    `${skillOwner}/${skillName}@${candidate.version} must be newer than published version ${latest.version}`);
  return {
    publish: true,
    alreadyPublished: false,
    message: `${skillOwner}/${skillName}@${candidate.version} is newer than published version ${latest.version}`,
  };
}

function writeOutputs(decision) {
  console.log(decision.message);
  if (process.env.GITHUB_OUTPUT) {
    appendFileSync(process.env.GITHUB_OUTPUT,
      `publish=${decision.publish}\nalready_published=${decision.alreadyPublished ?? false}\n`);
  }
}

function main([mode, input]) {
  assert.ok(['--detect-bump', '--check-registry'].includes(mode), 'Unknown skill version check mode');
  const candidate = currentVersion();
  if (mode === '--detect-bump') {
    const baseline = readFileSync(input, 'utf8').trim();
    writeOutputs(checkBump(candidate.version, baseline));
    return;
  }
  const registry = JSON.parse(readFileSync(input, 'utf8'));
  writeOutputs(checkRegistry(candidate.version, registry));
}

if (require.main === module) {
  try {
    main(process.argv.slice(2));
  } catch (error) {
    console.error(`Mooncakes skill version check failed: ${error.message}`);
    process.exitCode = 1;
  }
}

module.exports = { checkBump, checkRegistry, compareVersions, parseVersion };
