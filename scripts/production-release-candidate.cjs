const assert = require('node:assert/strict');
const { execFileSync } = require('node:child_process');
const { appendFileSync } = require('node:fs');

function resolveReleaseCandidate(productionTree, releaseRuns, { getTree, isOnDevelopment, hasSuccessfulGate }) {
  for (const run of releaseRuns) {
    if (!run.head_branch?.startsWith('codex/release/') || !/^[0-9a-f]{40}$/.test(run.head_sha || '')) continue;
    if (getTree(run.head_sha) !== productionTree) continue;
    if (!isOnDevelopment(run.head_sha)) continue;
    if (!hasSuccessfulGate(run)) continue;
    return run.head_sha;
  }
  throw new Error('No successful release CI candidate from development has the production source tree');
}

function gh(args) {
  return execFileSync('gh', ['api', ...args], { encoding: 'utf8' }).trim();
}

function releaseRuns(repository) {
  const output = gh([
    '--method', 'GET', '--paginate', `repos/${repository}/actions/workflows/ci.yml/runs`,
    '-f', 'event=push', '-f', 'status=success', '-F', 'per_page=100',
    '--jq', '.workflow_runs[] | [.id, .head_sha, .head_branch, .created_at] | @json',
  ]);
  return output ? output.split('\n').map(line => {
    const [id, head_sha, head_branch, created_at] = JSON.parse(line);
    return { id, head_sha, head_branch, created_at };
  }).sort((left, right) => right.created_at.localeCompare(left.created_at)) : [];
}

function main() {
  const repository = process.env.GITHUB_REPOSITORY;
  const productionSha = process.env.GITHUB_SHA;
  assert.ok(repository && productionSha && process.env.GITHUB_OUTPUT,
    'GitHub repository, commit SHA, and output path are required');
  const productionTree = gh([`repos/${repository}/commits/${productionSha}`, '--jq', '.commit.tree.sha']);
  const candidate = resolveReleaseCandidate(productionTree, releaseRuns(repository), {
    getTree: sha => gh([`repos/${repository}/commits/${sha}`, '--jq', '.commit.tree.sha']),
    isOnDevelopment: sha => {
      const status = gh([`repos/${repository}/compare/${sha}...development`, '--jq', '.status']);
      return status === 'ahead' || status === 'identical';
    },
    hasSuccessfulGate: run => Number(gh([
      `repos/${repository}/actions/runs/${run.id}/jobs`,
      '--jq', '[.jobs[] | select(.name == "CI required" and .conclusion == "success")] | length',
    ])) > 0,
  });
  console.log(`Release CI candidate ${candidate} matches production tree ${productionTree}`);
  appendFileSync(process.env.GITHUB_OUTPUT, `release_sha=${candidate}\n`);
}

if (require.main === module) {
  try {
    main();
  } catch (error) {
    console.error(`Production release verification failed: ${error.message}`);
    process.exitCode = 1;
  }
}

module.exports = { resolveReleaseCandidate };
