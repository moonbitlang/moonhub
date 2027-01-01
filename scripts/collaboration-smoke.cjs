const { fillMarkdown } = require('./markdown-browser-helpers.cjs');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { randomBytes } = require('node:crypto');
const { spawnSync, execFileSync } = require('node:child_process');
const { chromium } = require('playwright');

const root = path.resolve(__dirname, '..');
const temporary = fs.mkdtempSync(path.join(os.tmpdir(), 'moonhub-collaboration-'));
const output = path.join(root, '_build/collaboration-browser');
fs.mkdirSync(output, { recursive: true });
fs.mkdirSync(path.join(temporary, 'imports'));
const secret = path.join(temporary, 'password');
const password = randomBytes(24).toString('hex');
fs.writeFileSync(secret, password, { mode: 0o600 });
const project = `moonhub-collaboration-${Date.now()}`;
const composeArgs = ['compose', '--env-file', '/dev/null', '-p', project,
  '-f', path.join(root, 'compose.yaml'), '-f', path.join(root, 'deploy/compose.smoke.yaml'),
  '-f', path.join(root, 'deploy/compose.collaboration-smoke.yaml')];
const env = { ...process.env, MOONHUB_SMOKE_SECRET: secret, MOONHUB_SSH_IMPORT_DIR: path.join(temporary, 'imports') };
env.MOONHUB_POSTGRES_CONFIG_DIR = require('./fixtures/docker-postgres.cjs').postgresDirectory(temporary);
delete env.MOONHUB_DATA_VOLUME;
delete env.MOONHUB_SSH_KEYS_VOLUME;
let browser;

function compose(args, options = {}) {
  return execFileSync('docker', [...composeArgs, ...args], { cwd: root, env, encoding: 'utf8', maxBuffer: 10 * 1024 * 1024, ...options }).trim();
}

async function capture(page, name) {
  for (const width of [1280, 390, 320]) {
    await page.setViewportSize({ width, height: 900 });
    const layout = await page.evaluate(() => {
      const width = document.documentElement.clientWidth;
      const elements = [...document.querySelectorAll('a,button,input:not([type=hidden]),select,textarea,summary')].filter(e => e.checkVisibility());
      const outside = elements.filter(e => { const r = e.getBoundingClientRect(); return r.left < -1 || r.right > width + 1; }).map(e => e.name || e.textContent);
      const overlap = [];
      for (let i = 0; i < elements.length; i++) for (let j = i + 1; j < elements.length; j++) {
        if (elements[i].contains(elements[j]) || elements[j].contains(elements[i])) continue;
        const a = elements[i].getBoundingClientRect(), b = elements[j].getBoundingClientRect();
        if (Math.min(a.right, b.right) - Math.max(a.left, b.left) > 1 && Math.min(a.bottom, b.bottom) - Math.max(a.top, b.top) > 1) overlap.push([elements[i].name || elements[i].textContent, elements[j].name || elements[j].textContent]);
      }
      return { overflow: document.documentElement.scrollWidth > width, outside, overlap };
    });
    assert.deepEqual(layout, { overflow: false, outside: [], overlap: [] }, `${name} at ${width}px`);
    await page.screenshot({ path: path.join(output, `${name}-${width}.png`), fullPage: true });
  }
}

async function activate(page, base, username, initial, replacement) {
  await page.goto(base + '/-/login');
  await page.locator('[name=name_key]').fill(username);
  await page.locator('[name=password]').fill(initial);
  await page.getByRole('button', { name: 'Sign in', exact: true }).click();
  await page.waitForURL(base + '/-/change-password');
  await page.locator('[name=new_password]').fill(replacement);
  await page.locator('[name=confirm_password]').fill(replacement);
  await page.getByRole('button', { name: 'Set password', exact: true }).click();
  await page.waitForURL(base + '/');
}

async function main() {
  compose(['up', '-d', '--wait', '--wait-timeout', '180', 'postgres']);
  compose(['run', '--rm', '--no-deps', '--pull', 'never', '-T', 'web', 'moonhub', 'migrate']);
  compose(['up', '-d', '--no-build', '--wait', '--wait-timeout', '180']);
  const base = 'http://' + compose(['port', 'web', '8080']);
  const sshPort = compose(['port', 'ssh', '2222']).split(':').at(-1);
  browser = await chromium.launch({ headless: true, executablePath: process.env.PLAYWRIGHT_CHROMIUM_EXECUTABLE_PATH });
  const owner = await browser.newPage();
  const errors = [];
  owner.on('pageerror', error => errors.push(error.message));
  await activate(owner, base, 'root', password, password);
  await owner.goto(base + '/-/orgs');
  await owner.getByRole('link', { name: 'New organization', exact: true }).click();
  await owner.locator('[name=name_key]').fill('engineering');
  await owner.locator('[name=display_name]').fill('Engineering');
  await owner.getByRole('button', { name: 'Create organization', exact: true }).click();
  await owner.waitForURL(base + '/engineering');
  await owner.goto(base + '/-/admin/settings/registration-codes');
  await owner.getByRole('link', { name: 'Generate codes', exact: true }).click();
  await owner.getByLabel('Number of codes').fill('1');
  await owner.getByRole('button', { name: 'Generate codes', exact: true }).click();
  const code = await owner.locator('.registration-code-row code').first().textContent();
  const reviewer = await browser.newPage();
  reviewer.on('pageerror', error => errors.push(error.message));
  await reviewer.goto(base + '/-/register');
  await reviewer.getByLabel('Invitation code', { exact: true }).fill(code);
  await reviewer.getByLabel('Email', { exact: true }).fill('reviewer@example.com');
  await reviewer.getByRole('button', { name: 'Send verification email', exact: true }).click();
  await reviewer.waitForURL(base + '/-/register/verify');
  const mailPath = '/data/mail_outbox';
  let verificationCode;
  for (let i = 0; i < 50 && !verificationCode; i++) {
    const files = compose(['exec', '-T', 'web', 'ls', mailPath]).split('\n').filter(Boolean);
    for (const file of files) {
      const mail = compose(['exec', '-T', 'web', 'cat', `${mailPath}/${file}`]);
      verificationCode = mail.match(/code is ([a-f0-9]{32})/)?.[1];
      if (verificationCode) break;
    }
    if (!verificationCode) await new Promise(resolve => setTimeout(resolve, 200));
  }
  assert(verificationCode, 'registration verification email missing');
  await reviewer.getByLabel('Email verification code', { exact: true }).fill(verificationCode);
  await reviewer.getByLabel('Username', { exact: true }).fill('reviewer');
  await reviewer.getByLabel('Display name', { exact: true }).fill('Reviewer');
  await reviewer.getByLabel('Password', { exact: true }).fill(password);
  await reviewer.getByRole('button', { name: 'Create account', exact: true }).click();
  await reviewer.waitForURL(base + '/-/orgs');

  await owner.goto(base + '/engineering?tab=invitations&invite=1');
  await owner.getByLabel('Email or username', { exact: true }).fill('reviewer');
  await owner.getByRole('button', { name: 'Send invite', exact: true }).click();
  await owner.getByText('Invitation created.', { exact: true }).waitFor();
  await reviewer.reload();
  await reviewer.getByRole('button', { name: 'Accept invitation', exact: true }).click();
  await reviewer.waitForURL(base + '/engineering?tab=members');

  const key = path.join(temporary, 'key');
  execFileSync('ssh-keygen', ['-q', '-t', 'ed25519', '-N', '', '-f', key]);
  compose(['exec', '-T', '--user', 'git', 'web', 'moonhub', 'ssh-key-add', 'root', '--title', 'Smoke'], { input: fs.readFileSync(key + '.pub') });
  const hostKey = compose(['exec', '-T', 'ssh', 'cat', '/var/lib/moonhub/ssh/ssh_host_ed25519_key.pub']).split(/\s+/).slice(0, 2).join(' ');
  const known = path.join(temporary, 'known_hosts');
  fs.writeFileSync(known, `[127.0.0.1]:${sshPort} ${hostKey}\n`, { mode: 0o600 });
  const gitEnv = { ...process.env, GIT_TERMINAL_PROMPT: '0', GIT_SSH_COMMAND: `ssh -F /dev/null -i '${key}' -o IdentityAgent=none -o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=yes -o UserKnownHostsFile='${known}'` };
  const checkout = path.join(temporary, 'checkout');
  fs.mkdirSync(checkout);
  const git = args => execFileSync('git', ['-C', checkout, ...args], { env: gitEnv, encoding: 'utf8' }).trim();
  git(['init', '-b', 'main']);
  git(['config', 'user.name', 'Collaboration Test']);
  git(['config', 'user.email', 'test@example.com']);
  fs.writeFileSync(path.join(checkout, 'README.md'), '# Collaboration test\n');
  git(['add', '.']);
  git(['commit', '-m', 'Initial repository']);
  compose(['exec', '-T', '--user', 'git', 'web', 'moonhub', 'repo-create', 'engineering/service']);
  git(['remote', 'add', 'origin', `ssh://git@127.0.0.1:${sshPort}/engineering/service.git`]);
  git(['push', '-u', 'origin', 'main']);
  const initial = git(['rev-parse', 'HEAD']);
  git(['checkout', '-b', 'feature/retry']);
  fs.writeFileSync(path.join(checkout, 'retry.mbt'), 'fn retry_count() -> Int { 3 }\n');
  git(['add', '.']);
  git(['commit', '-m', 'Add bounded retry']);
  git(['push', '-u', 'origin', 'feature/retry']);

  await owner.goto(base + '/engineering/service/issues/new');
  await owner.getByLabel('Title', { exact: true }).fill('Retry failed imports without losing work');
  await fillMarkdown(owner.locator('textarea[name=description]'), 'Track recoverable import failures and verify bounded retries.');
  await owner.getByLabel('Assignee', { exact: true }).selectOption({ label: 'Reviewer (@reviewer)' });
  await capture(owner, 'issue-new');
  await owner.getByRole('button', { name: 'Create issue', exact: true }).click();
  await owner.waitForURL(base + '/engineering/service/issues/1');
  await fillMarkdown(owner.locator('textarea[name=body]'), 'This change needs a reviewed merge request.');
  await owner.getByRole('button', { name: 'Add comment', exact: true }).click();
  await capture(owner, 'issue-detail');
  await owner.getByRole('link', { name: 'Create pull request', exact: true }).click();
  assert.equal(await owner.getByLabel('Related issue number (optional)', { exact: true }).inputValue(), '1');
  await owner.getByLabel('Title', { exact: true }).fill('Add bounded retries for repository imports');
  await fillMarkdown(owner.locator('textarea[name=description]'), 'Implements the retry behavior tracked in the linked issue.');
  await owner.getByLabel('Compare branch', { exact: true }).selectOption('feature/retry');
  await owner.getByLabel('Base branch', { exact: true }).selectOption('main');
  await capture(owner, 'mr-new');
  await owner.getByRole('button', { name: 'Create pull request', exact: true }).click();
  await owner.waitForURL(base + '/engineering/service/merge-requests/1');
  await owner.goto(base + '/engineering/service/settings/branches');
  await owner.getByLabel('Branch name', { exact: true }).fill('main');
  await owner.getByRole('button', { name: 'Protect branch', exact: true }).click();
  await capture(owner, 'branch-protection');
  const rejected = spawnSync('git', ['-C', checkout, 'push', 'origin', 'HEAD:main'], { env: gitEnv, encoding: 'utf8' });
  assert.notEqual(rejected.status, 0, 'protected branch accepted direct push');
  assert.match(rejected.stderr, /protected/);
  const internal = spawnSync('git', ['-C', checkout, 'push', 'origin', 'HEAD:refs/moonhub/merges/999'], { env: gitEnv, encoding: 'utf8' });
  assert.notEqual(internal.status, 0, 'internal ref accepted client update');

  const mrUrl = base + '/engineering/service/merge-requests/1';
  await reviewer.goto(mrUrl);
  await reviewer.getByLabel('Review', { exact: true }).selectOption('approved');
  await fillMarkdown(reviewer.locator('textarea[name=body]'), 'Approved version one.');
  await reviewer.getByRole('button', { name: 'Submit review', exact: true }).click();
  fs.writeFileSync(path.join(checkout, 'retry.mbt'), 'fn retry_count() -> Int { 4 }\n');
  git(['add', '.']);
  git(['commit', '-m', 'Adjust retry policy']);
  git(['push']);
  const source = git(['rev-parse', 'HEAD']);
  await owner.goto(mrUrl);
  await owner.getByText('Outdated', { exact: true }).waitFor();
  assert.equal(await owner.getByRole('button', { name: 'Merge pull request', exact: true }).count(), 0);
  await reviewer.goto(mrUrl + '?tab=changes');
  await reviewer.locator('moonhub-commit-diff').waitFor();
  await reviewer.waitForFunction(() => document.querySelector('moonhub-commit-diff pre[data-patch]')?.hidden);
  await capture(reviewer, 'mr-changes');
  await reviewer.goto(mrUrl);
  await reviewer.getByLabel('Review', { exact: true }).selectOption('approved');
  await fillMarkdown(reviewer.locator('textarea[name=body]'), 'Reviewed the updated commit.');
  await reviewer.getByRole('button', { name: 'Submit review', exact: true }).click();
  await owner.goto(mrUrl);
  await capture(owner, 'mr-reviewed');
  await owner.getByRole('button', { name: 'Merge pull request', exact: true }).click();
  for (let i = 0; i < 40; i++) {
    await owner.goto(mrUrl);
    if (await owner.getByText('Merged as', { exact: false }).count()) break;
    await new Promise(resolve => setTimeout(resolve, 500));
  }
  await owner.getByText('Merged as', { exact: false }).waitFor();
  await capture(owner, 'mr-merged');
  git(['fetch', 'origin']);
  assert.equal(git(['show', '-s', '--format=%P', 'origin/main']), `${initial} ${source}`);
  assert(!git(['ls-remote', 'origin']).includes('refs/moonhub/'));
  await owner.goto(base + '/engineering/service/issues/1');
  await owner.getByRole('heading', { name: 'Related pull requests', exact: true }).waitFor();
  await owner.getByRole('button', { name: 'Close issue', exact: true }).click();
  await owner.getByRole('button', { name: 'Reopen issue', exact: true }).waitFor();
  await capture(owner, 'issue-closed');
  await owner.getByRole('button', { name: 'Reopen issue', exact: true }).click();
  await owner.getByRole('button', { name: 'Close issue', exact: true }).waitFor();
  assert.deepEqual(errors, []);
  console.log('Collaboration smoke passed: issue assignment/discussion/transitions, MR linking, stale approvals, two-user review, protected/internal SSH refs, merge commit, desktop/mobile layouts.');
}

main().catch(error => {
  console.error(error);
  try { console.error(compose(['logs', '--tail', '100', '--no-color'])); } catch {}
  process.exitCode = 1;
}).finally(async () => {
  if (browser) await browser.close();
  try { compose(['down', '--volumes', '--remove-orphans']); } finally { fs.rmSync(temporary, { recursive: true, force: true }); }
});
