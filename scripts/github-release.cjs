const assert = require('node:assert/strict');
const { execFileSync } = require('node:child_process');
const { appendFileSync } = require('node:fs');

const commitPattern = /^[0-9a-f]{40}$/;
const releasePattern = /^moonhub-release-([0-9a-f]{40})$/;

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
  assert.ok(['baseline', 'begin', 'finish'].includes(mode), 'Unknown release operation');
  const tag = `moonhub-release-${sha}`;
  const repo = `repos/${env.GITHUB_REPOSITORY}`;
  const releases = api(`${repo}/releases`, { paginate: true }).flat()
    .filter(entry => releasePattern.test(entry.tag_name));
  const published = releases.filter(entry => !entry.draft && !entry.prerelease)
    .sort((a, b) => b.published_at.localeCompare(a.published_at));
  const checkTag = expected => {
    const target = api(`${repo}/commits/moonhub-release-${expected}`).sha;
    assert.equal(target, expected, 'The published release tag points to a different commit');
    return target;
  };
  const output = (key, value) => appendFileSync(env.GITHUB_OUTPUT, `${key}=${value}\n`);

  if (mode === 'begin') {
    const production = api(`${repo}/environments/production`);
    assert.ok(production.can_admins_bypass === false && production.protection_rules.some(rule =>
      rule.type === 'required_reviewers' && rule.prevent_self_review === true && rule.reviewers.length > 0),
    'Configure required production reviewers, prevent self-review, and disable administrator bypass');
    if (published.some(entry => entry.tag_name === tag)) {
      checkTag(sha);
      output('completed', true);
      log(`Release ${tag} is already published`);
      return;
    }
  }
  const baseline = published.length ? checkTag(releasePattern.exec(published[0].tag_name)[1]) : env.RELEASE_BASELINE_SHA;
  assert.match(baseline || '', commitPattern, 'Set RELEASE_BASELINE_SHA to the last verified production deployment');
  if (mode === 'baseline') {
    output('sha', baseline);
    if (env.GITHUB_STEP_SUMMARY) appendFileSync(env.GITHUB_STEP_SUMMARY, `Candidate \`${sha}\`\n\nPrevious release \`${baseline}\`\n`);
    log(`Release candidate ${sha} from baseline ${baseline}`);
    return;
  }

  assert.equal(baseline, env.EXPECTED_BASELINE, 'The release baseline changed. Start a new release run.');
  git('git', ['merge-base', '--is-ancestor', baseline, sha], { stdio: 'inherit' });
  const drafts = releases.filter(entry => entry.draft);
  assert.ok(drafts.every(entry => entry.tag_name === tag),
    `Finish the pending release ${drafts.find(entry => entry.tag_name !== tag)?.tag_name} before publishing another commit`);
  const draft = drafts[0];
  if (draft) assert.equal(draft.target_commitish, sha, 'The release draft points to a different commit');

  const refs = api(`${repo}/git/matching-refs/tags/${tag}`);
  const tagExists = refs.some(ref => ref.ref === `refs/tags/${tag}`);
  if (tagExists) checkTag(sha);
  if (mode === 'begin') {
    if (!draft) api(`${repo}/releases`, {
      method: 'POST',
      body: { tag_name: tag, target_commitish: sha, name: `MoonHub ${sha.slice(0, 12)}`, draft: true },
    });
    log(`Reserved ${tag}. Rerun this release to recover incomplete publication.`);
    return;
  }

  assert.ok(draft, 'Missing release draft');
  if (!tagExists) api(`${repo}/git/refs`, { method: 'POST', body: { ref: `refs/tags/${tag}`, sha } });
  checkTag(sha);
  const run = `${env.GITHUB_SERVER_URL}/${env.GITHUB_REPOSITORY}/actions/runs/${env.GITHUB_RUN_ID}`;
  const publishedRelease = api(`${repo}/releases/${draft.id}`, {
    method: 'PATCH',
    body: { draft: false, make_latest: 'true', body: `Production deployment verified for ${sha}.\n\nRelease workflow: ${run}` },
  });
  assert.equal(publishedRelease.draft, false);
  log(publishedRelease.html_url);
  if (env.GITHUB_STEP_SUMMARY) appendFileSync(env.GITHUB_STEP_SUMMARY, `[Published ${tag}](${publishedRelease.html_url})\n`);
}

if (require.main === module) {
  try { release(process.argv[2]); }
  catch (error) { console.error(error.message); process.exitCode = 1; }
}
module.exports = { release };
