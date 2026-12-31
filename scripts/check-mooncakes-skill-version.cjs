const assert = require('node:assert/strict');
const { appendFileSync, readFileSync } = require('node:fs');
const { compareVersions, parseVersion } = require('./check-mooncakes-version.cjs');
const skillName = 'moonhub';
const skillOwner = 'hackwaly';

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
