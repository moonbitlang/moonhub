const assert = require('node:assert/strict');
const { execFileSync } = require('node:child_process');
const { appendFileSync } = require('node:fs');

const commitPattern = /^[0-9a-f]{40}$/;
const releasePattern = /^moonhub-release-([0-9a-f]{40})$/;
const sharedRunnerPaths = [
  /^LICENSE$/,
  /^deploy\/base\.Dockerfile$/,
  /^deploy\/runner_release\.py$/,
  /^deploy\/production_runner_release\.py$/,
  /^deploy\/production-runner-state\.cjs$/,
  /^moon\.work$/,
  /^moonhub_(?:runner|runner_runtime|runner_protocol|shared_types|io)\//,
  /^scripts\/(?:resolve-dependencies|workspace-modules)\.cjs$/,
  /^\.github\/workflows\/ci\.yml$/,
];
const linuxRunnerPaths = [
  /^Dockerfile$/,
  /^deploy\/build-production-images\.sh$/,
  /^deploy\/(?:configure-apt\.sh|install-moonbit\.sh)$/,
  /^deploy\/package-linux-runner-release\.sh$/,
  /^deploy\/(?:package\.json|package-lock\.json)$/,
  /^deploy\/ubuntu\//,
  /^js\/package(?:-lock)?\.json$/,
  /^moonhub_server\/storage\/s3\/package(?:-lock)?\.json$/,
  /^\.dockerignore$/,
,
];
const windowsRunnerPaths = [/^deploy\/windows\//, /^scripts\/build-windows-runner\.ps1$/];
const runnerImageOnlyPaths = [
  /^deploy\/(?:ubuntu|windows)\//,
  /^deploy\/(?:runner_release|production_runner_release|runner_release_cleanup)\.py$/,
  /^deploy\/runner_release\.py$/,
  /^deploy\/production-runner-state\.cjs$/,
  /^deploy\/package-linux-runner-release\.sh$/,
  /^deploy\/package-linux-runner-release\.sh$/,
  /^scripts\/build-windows-runner\.ps1$/,
];

function runnerReleasePlatforms(baseline, candidate, git = execFileSync) {
  const files = git('git', ['diff', '--name-only', '--no-renames', '-z', baseline, candidate], { encoding: 'utf8' })
    .split('\0').filter(Boolean);
  const changed = patterns => files.some(file => patterns.some(pattern => pattern.test(file)));
  const shared = changed(sharedRunnerPaths);
  return { linux: shared || changed(linuxRunnerPaths), windows: shared || changed(windowsRunnerPaths) };
}

function releaseRequiresApplicationDeployment(baseline, candidate, runnerUpdate, git = execFileSync) {
  if (!runnerUpdate) return true;
  const files = git('git', ['diff', '--name-only', '--no-renames', '-z', baseline, candidate], { encoding: 'utf8' })
    .split('\0').filter(Boolean);
  return files.some(file => !runnerImageOnlyPaths.some(pattern => pattern.test(file)));
}

function verifyRecoverableRunnerDraft(draft, candidate, repo, api, git) {
  const draftCommit = releasePattern.exec(draft.tag_name)?.[1];
  assert.ok(draftCommit && draft.target_commitish === draftCommit,
    `Pending release ${draft.tag_name} does not identify its original candidate`);
  assert.equal(draft.assets?.length || 0, 0, `Pending release ${draft.tag_name} already has assets`);
  const runUrl = draft.body?.match(/https:\/\/github\.com\/([^/\s]+\/[^/\s]+)\/actions\/runs\/([1-9][0-9]*)/);
  assert.ok(runUrl && runUrl[1] === 'moonbitlang/moonhub',
    `Pending release ${draft.tag_name} does not identify a MoonHub Release run`);
  const runId = runUrl[2];
  const run = api(`${repo}/actions/runs/${runId}`);
  assert.ok(run.status === 'completed' && run.conclusion === 'failure' && run.event === 'workflow_dispatch' &&
    run.head_branch === 'development' && run.head_sha === draftCommit,
  `Pending release ${draft.tag_name} is not tied to a completed failed development Release run`);
  const jobs = api(`${repo}/actions/runs/${runId}/jobs`, { paginate: true }).flatMap(page => page.jobs);
  const publish = jobs.find(job => job.name === 'Publish to production');
  const stepConclusion = name => publish?.steps.find(step => step.name === name)?.conclusion;
  assert.ok(stepConclusion('Require verified production health') === 'success' &&
    stepConclusion('Build and cold-test runner AMIs') === 'failure',
  `Pending release ${draft.tag_name} did not fail after application health verification during runner AMI cold testing`);
  git('git', ['merge-base', '--is-ancestor', draftCommit, candidate], { stdio: 'inherit' });
  const refs = api(`${repo}/git/matching-refs/tags/${draft.tag_name}`);
  assert.ok(refs.length === 0, `Pending release ${draft.tag_name} already has a Git tag`);
}

function releaseEnvironment(repo, api) {
  const production = api(`${repo}/environments/production`);
  const reviewers = production.protection_rules.filter(rule => rule.type === 'required_reviewers');
  assert.ok(production.can_admins_bypass === false && reviewers.length === 1 &&
    reviewers[0].prevent_self_review === false && reviewers[0].reviewers.length > 0,
  'Configure required production reviewers, disable prevent-self-review, and disable administrator bypass');
  assert.deepEqual(production.deployment_branch_policy,
    { protected_branches: false, custom_branch_policies: true },
    'Configure an explicit production deployment branch policy');
  const policies = api(`${repo}/environments/production/deployment-branch-policies`, { paginate: true });
  assert.deepEqual(policies.flatMap(page => page.branch_policies.map(({ name, type }) => ({ name, type }))),
    [{ name: 'development', type: 'branch' }], 'The production environment must allow only the development branch');
  const workflows = api(`${repo}/actions/workflows`, { paginate: true });
  const legacy = workflows.flatMap(page => page.workflows)
    .find(workflow => workflow.path === '.github/workflows/production-deploy.yml');
  if (legacy) {
    assert.ok(['disabled_manually', 'deleted'].includes(legacy.state),
      'Disable the former Production deployment workflow before releasing');
    const runs = api(`${repo}/actions/workflows/${legacy.id}/runs`, { paginate: true });
    const active = runs.flatMap(page => page.workflow_runs).find(run => run.status !== 'completed');
    assert.ok(!active, `Wait for the former Production deployment run ${active?.id} (${active?.status}) before releasing`);
  }
  return production.id;
}

function githubApi(endpoint, { method = 'GET', body, paginate = false } = {}) {
  const args = ['api', '--method', method, endpoint];
  if (body) args.push('--input', '-');
  if (paginate) args.push('--paginate', '--slurp');
  return JSON.parse(execFileSync('gh', args, {
    encoding: 'utf8', input: body && JSON.stringify(body), stdio: ['pipe', 'pipe', 'inherit'],
  }));
}

function release(mode, { env = process.env, api = githubApi, git = execFileSync, log = console.log } = {}) {
  const sha = env.GITHUB_SHA;
  assert.match(sha || '', commitPattern, 'Expected the full workflow commit SHA');
  assert.equal(env.GITHUB_REPOSITORY, 'moonbitlang/moonhub');
  assert.equal(env.GITHUB_REF, 'refs/heads/development');
  assert.equal(env.GITHUB_EVENT_NAME, 'workflow_dispatch');
  assert.ok(['baseline', 'check', 'begin', 'finish'].includes(mode), 'Unknown release operation');
  const tag = `moonhub-release-${sha}`;
  const repo = `repos/${env.GITHUB_REPOSITORY}`;
  const releases = api(`${repo}/releases`, { paginate: true }).flat()
    .filter(entry => releasePattern.test(entry.tag_name));
  const published = releases.filter(entry => !entry.draft && !entry.prerelease)
    .sort((a, b) => b.published_at.localeCompare(a.published_at) || b.id - a.id);
  const requireImmutable = entry => assert.equal(entry.immutable, true,
    `Release ${entry.tag_name} is mutable. Enable immutable Releases and repair the release record.`);
  const checkTag = expected => {
    const target = api(`${repo}/git/ref/tags/moonhub-release-${expected}`).object;
    assert.equal(target.type, 'commit', 'Expected a lightweight release tag');
    assert.equal(target.sha, expected, 'The release tag points to a different commit');
    return target.sha;
  };
  const output = (key, value) => appendFileSync(env.GITHUB_OUTPUT, `${key}=${value}\n`);
  const refreshRunnerImages = env.REFRESH_RUNNER_IMAGES || 'false';
  assert.ok(['true', 'false'].includes(refreshRunnerImages), 'Invalid runner image refresh input');
  const skipRunnerImages = env.SKIP_RUNNER_IMAGES || 'false';
  assert.ok(['true', 'false'].includes(skipRunnerImages), 'Invalid runner image skip input');
  assert.ok(skipRunnerImages !== 'true' || refreshRunnerImages !== 'true', 'Choose either skip or refresh VM runners');
  const requiresApproval = mode === 'check' || mode === 'begin';
  if (mode !== 'finish') {
    const environmentId = releaseEnvironment(repo, api);
    if (requiresApproval) {
      assert.match(env.GITHUB_RUN_ID || '', /^[1-9][0-9]*$/, 'Expected a GitHub Actions run ID');
      const reviews = api(`${repo}/actions/runs/${env.GITHUB_RUN_ID}/approvals`);
      assert.ok(reviews.some(review => review.state === 'approved' &&
        review.environments.some(environment => environment.id === environmentId)),
      'This run needs a recorded approval for the production environment');
    }
  }
  const completed = published.find(entry => entry.tag_name === tag);
  if (completed) {
    requireImmutable(completed);
    if (requiresApproval && refreshRunnerImages === 'false') {
      assert.equal(mode, 'check', 'This release was published after eligibility was checked');
      checkTag(sha);
      output('completed', true);
      log(`Release ${tag} is already published`);
      return;
    }
  }
  if (published.length) requireImmutable(published[0]);
  const baseline = published.length ? checkTag(releasePattern.exec(published[0].tag_name)[1]) : env.RELEASE_BASELINE_SHA;
  assert.match(baseline || '', commitPattern, 'Set RELEASE_BASELINE_SHA to the last verified production deployment');
  if (mode === 'baseline') {
    output('sha', baseline);
    const platforms = refreshRunnerImages === 'true' ? { linux: true, windows: true } : runnerReleasePlatforms(baseline, sha, git);
    const selected = Object.keys(platforms).filter(platform => skipRunnerImages !== 'true' && platforms[platform]);
    const updateRunners = selected.length > 0;
    output('update-runners', updateRunners);
    output('runner-platforms', selected.join(','));
    output('runner-only', updateRunners && !releaseRequiresApplicationDeployment(baseline, sha, true, git));
    if (env.GITHUB_STEP_SUMMARY) {
      appendFileSync(env.GITHUB_STEP_SUMMARY,
        `Candidate \`${sha}\`\n\nPrevious release \`${baseline}\`\n\nRunner AMI builds: ${selected.join(', ') || (skipRunnerImages === 'true' ? 'skipped by dispatch input' : 'none, keep current AMIs pinned')}\n`);
    }
    log(`Release candidate ${sha} from baseline ${baseline}; runner update ${updateRunners ? 'required' : 'not required'}`);
    return;
  }

  assert.equal(baseline, env.EXPECTED_BASELINE, 'The release baseline changed. Start a new release run.');
  git('git', ['merge-base', '--is-ancestor', baseline, sha], { stdio: 'inherit' });
  const drafts = releases.filter(entry => entry.draft);
  assert.ok(drafts.length <= 1, 'Resolve multiple pending release drafts before publishing');
  let draft = drafts[0];
  if (draft && draft.tag_name !== tag) {
    verifyRecoverableRunnerDraft(draft, sha, repo, api, git);
    if (mode === 'check') {
      log(`Pending release ${draft.tag_name} can be resumed for ${tag} after runner AMI cold-test failure`);
      return;
    }
    assert.equal(mode, 'begin', `Resume the pending release before ${mode}`);
    const candidateRefs = api(`${repo}/git/matching-refs/tags/${tag}`);
    if (candidateRefs.some(ref => ref.ref === `refs/tags/${tag}`)) checkTag(sha);
    const run = `${env.GITHUB_SERVER_URL}/${env.GITHUB_REPOSITORY}/actions/runs/${env.GITHUB_RUN_ID}`;
    draft = api(`${repo}/releases/${draft.id}`, {
      method: 'PATCH',
      body: { tag_name: tag, target_commitish: sha, name: `MoonHub ${sha.slice(0, 12)}`,
        body: `Production release pending for ${sha}.\n\nResumed after runner AMI cold-test failure for ${draft.tag_name}.\n\nRelease workflow: ${run}` },
    });
    assert.equal(draft.tag_name, tag, 'GitHub did not retarget the pending release draft');
    assert.equal(draft.target_commitish, sha, 'GitHub did not update the pending release candidate');
  }
  if (draft) assert.equal(draft.target_commitish, sha, 'The release draft points to a different commit');

  const refs = api(`${repo}/git/matching-refs/tags/${tag}`);
  const tagExists = refs.some(ref => ref.ref === `refs/tags/${tag}`);
  if (tagExists) checkTag(sha);
  if (completed && requiresApproval) {
    assert.equal(env.UPDATE_RUNNERS, 'true', 'A completed release refresh must run runner release CI');
    assert.equal(published[0]?.tag_name, tag, 'Only the latest published release can be refreshed');
    if (mode === 'check') {
      output('refresh-only', true);
      log(`Refreshing VM runners for completed release ${tag}`);
    }
    return;
  }
  if (mode === 'check') return;

  const run = `${env.GITHUB_SERVER_URL}/${env.GITHUB_REPOSITORY}/actions/runs/${env.GITHUB_RUN_ID}`;
  if (mode === 'begin') {
    if (!draft) api(`${repo}/releases`, {
      method: 'POST',
      body: { tag_name: tag, target_commitish: sha, name: `MoonHub ${sha.slice(0, 12)}`, draft: true,
        body: `Production release pending for ${sha}.\n\nRelease workflow: ${run}` },
    });
    log(`Reserved ${tag}. Rerun this release to recover incomplete publication.`);
    return;
  }

  assert.ok(draft, 'Missing release draft');
  if (!tagExists) api(`${repo}/git/refs`, { method: 'POST', body: { ref: `refs/tags/${tag}`, sha } });
  checkTag(sha);
  const publishedRelease = api(`${repo}/releases/${draft.id}`, {
    method: 'PATCH',
    body: { draft: false, make_latest: 'true', body: `Production deployment verified for ${sha}.\n\nRelease workflow: ${run}` },
  });
  assert.equal(publishedRelease.draft, false);
  assert.equal(publishedRelease.tag_name, tag, 'GitHub published an unexpected release tag');
  requireImmutable(publishedRelease);
  checkTag(sha);
  log(publishedRelease.html_url);
  if (env.GITHUB_STEP_SUMMARY) appendFileSync(env.GITHUB_STEP_SUMMARY, `[Published ${tag}](${publishedRelease.html_url})\n`);
}

if (require.main === module) {
  try { release(process.argv[2]); }
  catch (error) { console.error(error.message); process.exitCode = 1; }
}
module.exports = { release, runnerReleasePlatforms, releaseRequiresApplicationDeployment };
