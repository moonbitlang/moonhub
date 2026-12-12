#!/usr/bin/env node
// One existing repository on both services. Only --apply makes changes.
const { spawnSync } = require('node:child_process');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { parseArgs } = require('node:util');
const { setTimeout: sleep } = require('node:timers/promises');

// https://docs.github.com/en/authentication/keeping-your-account-and-data-secure/githubs-ssh-key-fingerprints
const githubPin = 'SHA256:+DiY3wvvV6TuJJhbpZisF/zLDA0zPMSvHdkr4UvCOqU';

function run(command, args) {
  const env = { ...process.env, GH_PROMPT_DISABLED: '1' };
  if (command === 'moonhub') {
    delete env.GH_TOKEN;
    delete env.GITHUB_TOKEN;
  } else {
    delete env.MOONHUB_TOKEN;
    env.GH_HOST = 'github.com';
  }
  const result = spawnSync(command, args, {
    env, encoding: 'utf8', timeout: 60000, maxBuffer: 16 * 1024 * 1024,
    stdio: ['ignore', 'pipe', 'pipe'],
  });
  if (result.status !== 0) {
    // Don't echo credentials or arbitrary subprocess output.
    const operation = [command, ...args.slice(0, 2)].join(' ');
    const reason = result.error?.code || (args[1] === 'verify-host'
      ? 'check the GitHub host fingerprint and mirror version before retrying'
      : 'check login, permissions and repository settings');
    throw new Error(operation + ' failed (' + reason + ')');
  }
  return result.stdout;
}

function githubDestination(url) {
  const match = /^(?:git@github\.com:|ssh:\/\/git@(?:github\.com(?::22)?|ssh\.github\.com:443)\/)([^/]+\/[^/]+)$/i.exec(url);
  return match?.[1].replace(/\.git$/i, '').toLowerCase();
}

function publicKey(key) {
  return key.trim().split(/\s+/).slice(0, 2).join(' ');
}

function checkMirror(mirror, repo, branch) {
  if (githubDestination(mirror.url) !== repo.toLowerCase() || mirror.branch !== branch ||
      mirror.force_push !== false || mirror.prune !== false ||
      !/^[1-9]\d*$/.test(mirror.version) || !/^[1-9]\d*$/.test(mirror.id) ||
      !/^ssh-ed25519 [A-Za-z0-9+/]{68}$/.test(publicKey(mirror.public_key))) {
    throw new Error('Conflicting mirror configuration or missing deploy key');
  }
  if (mirror.fingerprints.length && mirror.host_check && (mirror.host_check.fingerprints.length !== 1 ||
      mirror.host_check.fingerprints[0] !== githubPin)) {
    throw new Error('Pending host fingerprint does not match GitHub. Verify the destination before retrying.');
  }
  if (mirror.fingerprints.length || mirror.active) {
    if (mirror.fingerprints.length !== 1 || mirror.fingerprints[0] !== githubPin) {
      throw new Error('Saved SSH host fingerprint does not match GitHub');
    }
  }
}

async function setup(args, execute = run) {
  const { values } = parseArgs({ args, options: {
    repo: { type: 'string' }, branch: { type: 'string' },
    'dry-run': { type: 'boolean' }, apply: { type: 'boolean' },
  } });
  const { repo, branch, apply } = values;
  if (!/^[a-z\d][a-z\d-]*\/[a-z\d_.][a-z\d_.-]*$/i.test(repo) ||
      ['.', '..'].includes(repo.split('/')[1]) || !branch || branch.startsWith('-') ||
      (apply && values['dry-run'])) {
    throw new Error('Usage: node scripts/setup-github-mirror.cjs --repo OWNER/NAME --branch NAME [--dry-run | --apply]');
  }

  const moon = (...args) => JSON.parse(execute('moonhub', [...args, '--json']));
  const mirrors = (...args) => moon('mirror', ...args, '--repo', repo);
  const github = (suffix, ...flags) => JSON.parse(execute('gh', [
    'api', 'repos/' + repo + suffix, '--hostname', 'github.com', ...flags,
  ]));
  const pages = suffix => github(suffix + '?per_page=100', '--paginate', '--slurp').flat();
  const targetTip = () => pages('/branches').find(item => item.name === branch)?.commit.sha ?? null;
  const log = (ref, page) => moon('repo', 'log', '--repo', repo, '--ref', ref, '--page', String(page));
  const ref = 'refs/heads/' + branch;

  moon('auth', 'status');
  execute('gh', ['auth', 'status', '--hostname', 'github.com']);
  const destination = github('');
  if (destination.full_name.toLowerCase() !== repo.toLowerCase() ||
      destination.archived || destination.permissions?.admin !== true) {
    throw new Error('Expected an unarchived GitHub repository at this path with admin access');
  }
  const { items, can_write } = mirrors('list');
  if (!can_write) throw new Error('A MoonHub account token with write permission is required');
  const existing = items.filter(item => githubDestination(item.url) === repo.toLowerCase());
  if (existing.length > 1) throw new Error('Multiple mirrors target this GitHub repository');
  let mirror = existing[0];
  if (mirror) checkMirror(mirror, repo, branch);
  else if (items.length >= 5) throw new Error('MoonHub mirror limit reached');

  const target = targetTip();
  let history = log(ref, 1);
  const source = history.sha;
  if (!/^[a-f0-9]{40}$/.test(source)) throw new Error('Missing source branch');
  // Bind subsequent pages to the same snapshot even if the branch moves.
  for (let page = 2; target !== null && !history.items.some(commit => commit.sha === target); page++) {
    if (!history.has_more) throw new Error('GitHub history has diverged or is ahead of MoonHub');
    history = log(source, page);
    if (history.sha !== source) throw new Error('MoonHub history changed during preflight');
  }

  const title = 'MoonHub ' + repo + ' (' + branch + ')';
  const keys = pages('/keys');
  const key = mirror && keys.find(entry => publicKey(entry.key) === publicKey(mirror.public_key));
  if ((key && key.read_only !== false) || keys.some(entry => entry.title === title && entry !== key)) {
    throw new Error('Conflicting or read-only GitHub deploy key');
  }
  if (!apply) {
    return { mode: 'dry-run', repo, branch, source, target, mirror: mirror?.id ?? null,
      create: !mirror, verifyHost: !mirror?.fingerprints.length, addKey: !key, enable: !mirror?.active };
  }

  if (!mirror) {
    mirror = mirrors('create', '--url', 'git@github.com:' + repo + '.git', '--branch', branch);
    checkMirror(mirror, repo, branch);
    if (mirror.version !== '1' || mirror.active) throw new Error('Mirror changed during creation');
  }
  const { id, public_key } = mirror;
  function update(action, ...flags) {
    const next = mirrors(action, id, '--version', mirror.version, ...flags);
    checkMirror(next, repo, branch);
    if (next.id !== id || next.public_key !== public_key || next.fingerprints[0] !== githubPin ||
        BigInt(next.version) !== BigInt(mirror.version) + 1n) {
      throw new Error('Mirror changed during setup or host verification failed');
    }
    mirror = next;
  }
  if (!mirror.fingerprints.length) update('verify-host', '--fingerprint', githubPin);
  if (!key) {
    const current = mirrors('view', id);
    checkMirror(current, repo, branch);
    if (current.version !== mirror.version || current.public_key !== public_key) {
      throw new Error('Mirror changed before deploy key registration');
    }
    const directory = fs.mkdtempSync(path.join(os.tmpdir(), 'moonhub-deploy-key-'));
    try {
      const file = path.join(directory, 'mirror.pub');
      fs.writeFileSync(file, publicKey(public_key) + '\n', { mode: 0o600 });
      execute('gh', ['repo', 'deploy-key', 'add', file, '--repo', 'github.com/' + repo, '--allow-write', '--title', title]);
    } finally {
      fs.rmSync(directory, { recursive: true, force: true });
    }
  }
  if (!mirror.active) update('enable');
  else if (mirror.status === 'failed' || (mirror.status === 'succeeded' && source !== target)) update('sync');

  const deadline = Date.now() + 300000;
  for (;;) {
    const current = mirrors('status', id);
    if (current.version !== mirror.version || !current.active) throw new Error('Mirror changed while waiting for sync');
    if (current.status === 'succeeded') {
      const target = targetTip();
      const source = log(ref, 1).sha;
      if (!target || source !== target) throw new Error('Branch tips differ after sync. Check status and retry.');
      return { mode: 'apply', repo, branch, mirror: id, source, target };
    }
    if (current.status === 'failed' || current.error || Date.now() >= deadline) {
      throw new Error('Mirror sync failed or timed out. Check moonhub mirror history ' + id + ' --repo ' + repo);
    }
    await sleep(2000);
  }
}

module.exports = { setup };
if (require.main === module) {
  setup(process.argv.slice(2)).then(result => console.log(JSON.stringify(result, null, 2)))
    .catch(error => { console.error(error.message); process.exitCode = 1; });
}
