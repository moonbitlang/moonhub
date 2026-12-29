import { test, expect, type Page, type Route } from '@playwright/test';
import { join } from 'node:path';
import { commitLink } from './commit-link';

test.use({ timezoneId: 'America/Los_Angeles', viewport: { width: 1440, height: 1000 } });

async function login(page: Page) {
  await page.goto('/-/login');
  await page.locator('[name=name_key]').fill('alice');
  await page.locator('[name=password]').fill('browser-test-password');
  await page.getByRole('button', { name: 'Sign in', exact: true }).click();
  await expect(page).toHaveURL(/\/$/, { timeout: 15000 });
}

async function createPR(page: Page, branch = 'pr-ux-feature', base = 'pr-ux-base') {
  await login(page);
  await page.goto('/alice/demo/merge-requests/new');
  await page.getByLabel('Base branch', { exact: true }).selectOption(base);
  await page.getByLabel('Compare branch', { exact: true }).selectOption(branch);
  await page.getByLabel('Title', { exact: true }).fill('Make pull request reviews easier to follow');
  await page.getByRole('button', { name: 'Create pull request', exact: true }).click();
  await expect(page).toHaveURL(/\/merge-requests\/\d+$/);
  return page.url();
}
async function write(page: Page, value: string) {
  const textarea = page.locator('#mr-review-form textarea[name=body]');
  await textarea.evaluate(element => element.dispatchEvent(new Event('markdown-focus', { cancelable: true })));
  await expect(textarea).toHaveAttribute('data-markdown-source', 'easymde');
  await textarea.evaluate((element, value) => (element.closest('.markdown-editor')!.querySelector('.CodeMirror') as any).CodeMirror.setValue(value), value);
}
async function capture(page: Page, name: string) {
  if (process.env.MOONHUB_SCREENSHOT_DIR) await page.screenshot({ path: join(process.env.MOONHUB_SCREENSHOT_DIR, name), fullPage: false });
}
async function noOverflow(page: Page) {
  expect(await page.evaluate(() => document.documentElement.scrollWidth)).toBeLessThanOrEqual(page.viewportSize()!.width);
}

test('pull request header links to exact branches and copies their names', async ({ page }) => {
  await page.context().grantPermissions(['clipboard-read', 'clipboard-write']);
  await page.setViewportSize({ width: 390, height: 844 });
  await login(page);
  await page.goto('/alice/public/merge-requests/2');
  const summary = page.locator('.mr-branch-summary');
  const source = summary.getByRole('link', { name: 'feature/context', exact: true });
  const target = summary.getByRole('link', { name: 'master', exact: true });
  await expect(source).toHaveAttribute('href', '/alice/public?rev=refs/heads/feature/context');
  await expect(target).toHaveAttribute('href', '/alice/public?rev=refs/heads/master');
  for (const branch of ['feature/context', 'master']) {
    await summary.getByRole('button', { name: 'Copy branch ' + branch, exact: true }).click();
    await expect.poll(() => page.evaluate(() => navigator.clipboard.readText())).toBe(branch);
  }
  await noOverflow(page);
  await source.click();
  await expect(page.locator('.branch-picker > summary')).toHaveText('Branch: feature/context');
  await page.goBack();
  await target.click();
  await expect(page.locator('.branch-picker > summary')).toHaveText('Branch: master');
});

test('Shift-click across diff hunks preserves the original inline range', async ({ page }) => {
  await createPR(page, 'settings-merge', 'settings-base');
  await page.getByRole('link', { name: /^Files changed/ }).click();
  await page.getByRole('button', { name: 'Line', exact: true }).click();
  const file = page.locator('.structured-file').filter({ has: page.locator('.workspace-file-path', { hasText: 'settings.txt' }) });
  const line = (number: number) => file.getByRole('button', { name: 'new line ' + number, exact: true });
  const form = page.locator('[data-inline-form]');
  await line(12).click();
  await line(13).click({ modifiers: ['Shift'] });
  const hunk = await form.locator('[name=hunk_id]').inputValue();
  expect(await line(89).locator('xpath=ancestor::*[@data-hunk][1]').getAttribute('data-hunk')).not.toBe(hunk);
  await line(89).click({ modifiers: ['Shift'] });
  await expect(form.locator('[name=hunk_id]')).toHaveValue(hunk);
  await expect(form.locator('[name=start_line]')).toHaveValue('12');
  await expect(form.locator('[name=end_line]')).toHaveValue('13');
  await expect(file.locator('[data-source-side=new][aria-pressed=true]')).toHaveText(['12', '13']);
  await expect(file.locator('.structured-inline-composer')).toContainText('A comment range must stay within one diff hunk.');

  const documentId = await form.locator('[name=document_id]').inputValue();
  const token = page.getByRole('button', { name: 'Token', exact: true });
  await token.click();
  await expect(token).toHaveAttribute('aria-pressed', 'true');
  await expect(file.locator('.structured-file-body')).toHaveAttribute('data-document-id', documentId);
  await line(89).click({ modifiers: ['Shift'] });
  await expect(form.locator('[name=start_line]')).toHaveValue('12');
  await expect(form.locator('[name=end_line]')).toHaveValue('13');

  await page.getByRole('button', { name: 'Line', exact: true }).click();
  const other = page.locator('.structured-file').filter({ has: page.locator('.workspace-file-path', { hasText: 'api_test.mbt' }) });
  await other.getByRole('button', { name: 'new line 2', exact: true }).click({ modifiers: ['Shift'] });
  await expect(form.locator('[name=path]')).toHaveValue('settings.txt');
  await expect(form.locator('[name=start_line]')).toHaveValue('12');
  await expect(form.locator('[name=end_line]')).toHaveValue('13');

  await file.getByRole('button', { name: 'Collapse settings.txt', exact: true }).click();
  await other.getByRole('button', { name: 'new line 2', exact: true }).click({ modifiers: ['Shift'] });
  await expect(form.locator('[name=path]')).toHaveValue('settings.txt');
  await expect(form.locator('[name=start_line]')).toHaveValue('12');
  await expect(form.locator('[name=end_line]')).toHaveValue('13');
  await file.getByRole('button', { name: 'Expand settings.txt', exact: true }).click();

  await line(89).click();
  await expect(form.locator('[name=start_line]')).toHaveValue('89');
  await expect(form.locator('[name=end_line]')).toHaveValue('89');
});

test('Shift-click can extend a selection after context expansion renumbers its hunk', async ({ page }) => {
  const pr = await createPR(page, 'review-expanded-context', 'moondiff-scroll-base');
  await page.goto(pr + '?tab=changes&mode=line&context_lines=3');
  const file = page.locator('.structured-file').filter({ has: page.locator('.workspace-file-path', { hasText: 'groups.txt' }) });
  const line = (number: number) => file.getByRole('button', { name: 'new line ' + number, exact: true });
  const form = page.locator('[data-inline-form]');
  await line(27).click();
  const originalHunk = await form.locator('[name=hunk_id]').inputValue();
  await file.getByRole('button', { name: 'Expand file from line 6 to line 23', exact: true }).click();
  const expandedHunk = line(26).locator('xpath=ancestor::*[@data-hunk][1]');
  await expect(expandedHunk).not.toHaveAttribute('data-hunk', originalHunk);
  await line(26).click({ modifiers: ['Shift'] });
  await expect(form.locator('[name=hunk_id]')).toHaveValue((await expandedHunk.getAttribute('data-hunk'))!);
  await expect(form.locator('[name=start_line]')).toHaveValue('26');
  await expect(form.locator('[name=end_line]')).toHaveValue('27');

  const grouped = page.locator('.structured-file').filter({ has: page.locator('.workspace-file-path', { hasText: 'grouped.mbt' }) });
  await page.getByRole('button', { name: 'Token', exact: true }).click();
  await expect(grouped.locator('.structured-file-body')).toHaveAttribute('data-mode', 'lexical');
  await grouped.getByRole('button', { name: 'new line 32', exact: true }).click();
  await page.getByRole('button', { name: 'Line', exact: true }).click();
  await expect(grouped.locator('.structured-file-body')).toHaveAttribute('data-mode', 'line');
  await grouped.getByRole('button', { name: 'new line 33', exact: true }).click({ modifiers: ['Shift'] });
  await expect(form.locator('[name=start_line]')).toHaveValue('33');
  await expect(form.locator('[name=end_line]')).toHaveValue('33');

  await page.getByRole('button', { name: 'Token', exact: true }).click();
  await expect(grouped.locator('.structured-file-body')).toHaveAttribute('data-mode', 'lexical');
  await line(27).click({ modifiers: ['Shift'] });
  await expect(form.locator('[name=path]')).toHaveValue('groups.txt');
  await expect(form.locator('[name=start_line]')).toHaveValue('27');
  await expect(form.locator('[name=end_line]')).toHaveValue('27');
});

test('PR commits show only titles, group UTC committer dates, copy SHAs and remount through SPA', async ({ page, browser }) => {
  await page.context().grantPermissions(['clipboard-read', 'clipboard-write']);
  const url = await createPR(page);
  await expect(page.getByRole('link', { name: 'Edit title', exact: true })).toBeVisible();
  await expect(page.locator('.mr-tabs a')).toHaveText(['Conversation 0', 'Commits 3', 'Checks', 'Files changed 4']);
  await page.getByRole('link', { name: /^Commits / }).click();
  const rows = page.locator('.pr-commit-row');
  await expect(rows).toHaveCount(3);
  await expect(rows.locator('.pr-commit-subject')).toHaveText(['Add a welcoming greeting and useful helpers', 'Organize the review guide and remove legacy notes', 'Polish the greeting for the next release']);
  await expect(page.locator('.pr-commit-group')).toHaveCount(3);
  await expect(rows.first().locator('time')).toHaveAttribute('data-time-zone', 'UTC');
  await expect(rows.first().locator('time')).toHaveAttribute('title', /UTC/);
  await expect(rows.locator('details, pre, script')).toHaveCount(0);
  await expect(rows.first()).not.toContainText('Safe text:');
  await expect(rows.getByLabel('Show commit message', { exact: true })).toHaveCount(0);
  const copy = rows.first().getByRole('button', { name: 'Copy full SHA', exact: true });
  await copy.click();
  await expect(rows.first().getByRole('status')).toHaveText('Copied!');
  expect(await page.evaluate(() => navigator.clipboard.readText())).toBe(await copy.getAttribute('data-copy-sha'));
  await page.evaluate(() => Object.defineProperty(navigator.clipboard, 'writeText', { configurable: true, value: async () => { throw new Error('denied'); } }));
  await copy.click();
  await expect(rows.first().getByRole('status')).toContainText('Copy failed.');
  await expect(rows.first().getByRole('link', { name: 'Browse files at this commit' })).toHaveAttribute('href', /\/tree\/[0-9a-f]{40}$/);
  const commitLink = await rows.first().locator('.pr-commit-subject').getAttribute('href');
  expect(commitLink).toMatch(/target=[^&]+&commit=[0-9a-f]{40}&commit_page=1$/);
  await expect(rows.first().getByRole('status')).toHaveText('', { timeout: 6000 });
  for (const width of [1920, 1440, 390]) {
    await page.setViewportSize({ width, height: width === 390 ? 844 : 1000 });
    await noOverflow(page);
    await expect(page.locator('.mr-sidebar')).toHaveCount(0);
    await capture(page, `commits-${width}.png`);
  }
  const native = await browser.newContext({ javaScriptEnabled: false, storageState: await page.context().storageState() });
  const nativePage = await native.newPage();
  await nativePage.goto(page.url());
  await expect(nativePage.locator('.pr-commit-subject')).toHaveText(await rows.locator('.pr-commit-subject').allTextContents());
  await expect(nativePage.locator('.pr-commit-row details, .pr-commit-row pre')).toHaveCount(0);
  await native.close();
  await page.getByRole('link', { name: /^Conversation/ }).click();
  await expect(page).toHaveURL(/tab=discussion&base_sha=[a-f0-9]{40}&head_sha=[a-f0-9]{40}&target=[^&]+$/);
  await expect(page.locator('html')).not.toHaveAttribute('aria-busy');
  await page.goBack();
  await expect(page).toHaveURL(/tab=commits&base_sha=[a-f0-9]{40}&head_sha=[a-f0-9]{40}&target=[^&]+$/);
  await expect(rows).toHaveCount(3);
  await rows.first().locator('.pr-commit-subject').click();
  await expect(page).toHaveURL(new URL(commitLink!, url).href);
});

test('Files changed uses the viewport, searchable filter menu and mobile drawer', async ({ page }) => {
  await createPR(page, 'pr-ux-files');
  await page.getByRole('link', { name: /^Files changed/ }).click();
  const tree = page.getByRole('navigation', { name: 'Changed files', exact: true });
  const filter = page.getByRole('button', { name: /^File filters/ });
  const search = page.getByRole('searchbox', { name: 'Filter files', exact: true });
  const previous = page.getByRole('button', { name: 'Previous change', exact: true });
  const next = page.getByRole('button', { name: 'Next change', exact: true });
  const focusedFile = page.locator('.structured-file:has([data-change]:focus) .workspace-file-path');
  await expect(page.getByText('Enter a code location manually', { exact: true })).toHaveCount(0);
  await expect(page.locator('.workspace-pr-details, .workspace-file-navigation, .workspace-raw-label, .mr-sidebar')).toHaveCount(0);
  await expect(page.locator('.workspace-toolbar strong')).toHaveCount(0);
  await expect(search).toHaveAttribute('placeholder', 'Filter files...');
  await expect(page.locator('.structured-file-body').first()).toHaveAttribute('data-ready', 'true');
  await search.fill('old-guide');
  await expect(tree.getByRole('link')).toHaveCount(1);
  await expect(tree.getByRole('link')).toContainText('guide.txt');
  await next.click();
  await expect(focusedFile).toContainText('guide.txt');
  await next.click();
  await expect(page.locator('.workspace-notice')).toHaveText('Last change reached.');
  await expect(tree.getByRole('link')).toHaveCount(1);
  await filter.focus(); await page.keyboard.press('Enter');
  const popup = page.getByRole('dialog', { name: 'File filters', exact: true });
  await expect(popup.getByRole('radio', { name: 'All statuses', exact: true })).toBeFocused();
  await popup.getByRole('radio', { name: 'Modified', exact: true }).check();
  await expect(tree.getByRole('link')).toHaveCount(0);
  await expect(page.getByText('No matching files.', { exact: true })).toBeVisible();
  await expect(previous).toBeDisabled();
  await expect(next).toBeDisabled();
  await popup.getByRole('radio', { name: 'Renamed', exact: true }).check();
  await expect(tree.getByRole('link')).toHaveCount(1);
  await capture(page, 'files-filter-1440.png');
  await page.keyboard.press('Escape');
  await expect(filter).toBeFocused();
  await expect(filter).toHaveAttribute('data-active', 'true');
  await filter.click();
  await popup.getByRole('button', { name: 'Reset filters', exact: true }).click();
  await page.locator('.mr-title').click();
  await expect(popup).toHaveCount(0);
  await search.fill('');
  await expect(tree.getByRole('link')).toHaveCount(4);
  await filter.click();
  await popup.getByRole('radio', { name: 'Deleted', exact: true }).check();
  await page.keyboard.press('Escape');
  await previous.click();
  await expect(focusedFile).toHaveText('removed.txt');
  await previous.click();
  await expect(page.locator('.workspace-notice')).toHaveText('First change reached.');
  await expect(tree.getByRole('link')).toHaveCount(1);
  await filter.click();
  await popup.getByRole('button', { name: 'Reset filters', exact: true }).click();
  await page.keyboard.press('Escape');
  const helpers = page.locator('.structured-file').filter({ has: page.locator('.workspace-file-path', { hasText: 'helpers.mbt' }) });
  const helpersLink = tree.getByRole('link', { name: /helpers.mbt/ });
  const viewed = helpers.getByLabel('Viewed', { exact: true });
  await filter.click();
  await popup.getByLabel('Hide viewed', { exact: true }).check();
  await page.keyboard.press('Escape');
  await helpersLink.click();
  const viewPost = '**/merge-requests/*/viewed';
  await page.route(viewPost, route => route.fulfill({ status: 503 }));
  await viewed.click();
  await expect(helpers.locator('.workspace-file-notice')).toContainText('Your previous state was restored');
  await expect(viewed).not.toBeChecked();
  await page.unroute(viewPost);

  await helpers.getByRole('button', { name: 'new line 2', exact: true }).click();
  await expect(helpers.locator('.CodeMirror-focused')).toBeVisible();
  await page.keyboard.insertText('Keep this inline draft while filtering');
  let viewedSave: Route | undefined;
  await page.route(viewPost, route => { viewedSave = route; });
  await viewed.click();
  await expect.poll(() => viewedSave).toBeDefined();
  await helpers.getByRole('button', { name: 'Collapse helpers.mbt', exact: true }).click();
  await expect(helpers.getByText('Send or discard this draft before collapsing the file.')).toBeVisible();
  await viewedSave!.fulfill({ status: 503 });
  await expect(viewed).not.toBeChecked();
  await expect(helpers.getByText('Unable to save Viewed. Your previous state was restored; retry.')).toBeVisible();
  await expect(helpers.locator('textarea[name=body]')).toHaveValue('Keep this inline draft while filtering');
  await page.unroute(viewPost);
  await viewed.check();
  await helpersLink.click();
  await next.click();
  await expect(focusedFile).toHaveText('main.mbt');
  await helpersLink.click();
  await previous.click();
  await expect(focusedFile).toContainText('guide.txt');
  await helpers.getByRole('button', { name: 'Discard draft', exact: true }).click();
  await expect(helpers.locator('.structured-inline-composer')).toHaveCount(0);
  await search.fill('helpers.mbt');
  await expect(helpersLink).toHaveCount(0);
  await search.fill('');

  await filter.click();
  await expect(popup.getByLabel('Hide viewed', { exact: true })).toBeChecked();
  await expect(tree.getByRole('link')).toHaveCount(3);
  await page.keyboard.press('Escape');
  await search.fill('helpers.mbt');
  await expect(next).toBeDisabled();
  await search.fill('');
  await tree.getByRole('link', { name: /guide.txt/ }).click();
  await next.click();
  await expect(focusedFile).toContainText('guide.txt');
  await next.click();
  await expect(focusedFile).toHaveText('main.mbt');
  await expect(tree.getByRole('link', { name: /helpers.mbt/ })).toHaveCount(0);
  await filter.click();
  await popup.getByRole('button', { name: 'Reset filters', exact: true }).click();
  await page.keyboard.press('Escape');
  for (const width of [1920, 1440, 390]) {
    await page.setViewportSize({ width, height: width === 390 ? 844 : 1000 });
    await page.evaluate(() => scrollTo(0, 0));
    const box = (await page.locator('main.page').boundingBox())!;
    expect(box.width).toBe(width);
    const heading = (await page.locator('.mr-page-heading').boundingBox())!;
    expect(heading.x).toBe(width === 390 ? 12 : 16);
    await noOverflow(page);
    await capture(page, `files-${width}.png`);
  }
  const files = page.getByRole('button', { name: 'Files', exact: true });
  await files.click();
  await expect(search).toBeFocused();
  await filter.click();
  await popup.getByRole('radio', { name: 'Added', exact: true }).check();
  await page.keyboard.press('Escape');
  await expect(page.getByRole('dialog', { name: 'File directory', exact: true })).toBeVisible();
  await capture(page, 'files-drawer-390.png');
  await page.keyboard.press('Escape');
  await expect(files).toBeFocused();
  await noOverflow(page);
});

for (const diffFailsFirst of [false, true]) test('Viewed rollback hides the jump target even when the diff ' + (diffFailsFirst ? 'has failed' : 'is pending'), async ({ page }) => {
  await createPR(page, diffFailsFirst ? 'review-viewed-navigation-error' : 'review-viewed-navigation');
  await page.getByRole('link', { name: /^Files changed/ }).click();
  const file = page.locator('.structured-file').filter({ has: page.locator('.workspace-file-path', { hasText: 'helpers.mbt' }) });
  const viewed = file.getByLabel('Viewed', { exact: true });
  const filter = page.getByRole('button', { name: /^File filters/ });
  const next = page.getByRole('button', { name: 'Next change', exact: true });
  const search = page.getByRole('searchbox', { name: 'Filter files', exact: true });
  await search.fill('helpers.mbt');
  await viewed.check();
  await expect(viewed).toBeEnabled();
  await page.reload();
  await expect(viewed).toBeChecked();
  await search.fill('helpers.mbt');
  const id = await file.getAttribute('data-file-id');
  let viewedRoute: Route | undefined;
  let diffRoute: Route | undefined;
  await page.route('**/merge-requests/*/viewed', route => { viewedRoute = route; });
  await page.route(url => url.pathname.endsWith('/diff') && url.searchParams.get('file_id') === id,
    route => { diffRoute = route; });
  await viewed.uncheck();
  await expect.poll(() => viewedRoute).toBeDefined();
  await filter.click();
  await page.getByLabel('Hide viewed', { exact: true }).check();
  await page.keyboard.press('Escape');
  await next.click();
  await expect.poll(() => diffRoute).toBeDefined();
  if (diffFailsFirst) {
    await diffRoute!.fulfill({ status: 503 });
    await expect(file.getByRole('button', { name: 'Retry file', exact: true })).toBeVisible();
  }
  await viewedRoute!.fulfill({ status: 503 });
  await expect(page.getByText('No matching files.', { exact: true })).toBeVisible();
  await expect(file).toHaveCount(0);
  await expect(page.locator('.workspace-notice')).toContainText('helpers.mbt: Unable to save Viewed. Your previous state was restored');
  await expect(next).toBeDisabled();
  if (!diffFailsFirst) await diffRoute!.abort().catch(() => {});
  await expect(page.locator('[data-change]:focus')).toHaveCount(0);
});

test('Review dialog keeps body and decision across tabs, traps focus and recovers errors', async ({ page }) => {
  const url = await createPR(page, 'pr-ux-review');
  await page.getByRole('link', { name: /^Files changed/ }).click();
  await page.locator('.workspace-toolbar').getByRole('button', { name: 'Review', exact: true }).click();
  await write(page, 'Review draft shared between Conversation and Files changed.');
  await page.locator('.mr-review-form select[name=decision]').selectOption('approved');
  const saved = await page.evaluate(() => {
    const prefix = 'moonhub.draft:';
    const key = Object.keys(sessionStorage).find(key => key.startsWith(prefix + '[') && sessionStorage.getItem(key)?.includes('Review draft shared'))!;
    const data = sessionStorage.getItem(key)!;
    const [actor, path, ...range] = JSON.parse(key.slice(prefix.length));
    if (actor !== document.querySelector<HTMLElement>('.mr-workspace')?.dataset.draftActor) throw new Error('Wrong draft owner');
    sessionStorage.removeItem(key);
    sessionStorage.setItem(prefix + JSON.stringify(['another-user', path, ...range]), data);
    const legacy = prefix + document.querySelector('.account-identity span')!.textContent + ':' + path + ':999999';
    sessionStorage.setItem(legacy, JSON.stringify({ fields: { body: 'Unmapped historical review' }, at: Date.now() }));
    return { key, data, legacy };
  });
  await page.reload();
  const recovery = page.locator('details.draft-notice').filter({ hasText: 'Unmapped historical review' });
  await expect(recovery).toBeVisible();
  await expect(page.locator('.mr-review-form textarea[name=body]')).toHaveValue('');
  await expect(page.locator('.mr-review-form select[name=decision]')).toHaveValue('comment');
  expect(await page.evaluate(key => sessionStorage.getItem(key), saved.legacy)).toContain('Unmapped historical review');
  await page.evaluate(({ key, data }) => sessionStorage.setItem(key, data), saved);
  await page.reload();
  await expect(page.getByRole('dialog', { name: 'Review changes', exact: true })).toBeVisible();
  await page.keyboard.press('Escape');
  await page.getByRole('link', { name: /^Conversation/ }).click();
  await expect(page.locator('.review-composer textarea[name=body]')).toHaveValue('');
  await page.getByRole('link', { name: /^Files changed/ }).click();
  const dialog = page.getByRole('dialog', { name: 'Review changes', exact: true });
  await expect(dialog).toBeVisible();
  await expect(dialog.locator('textarea[name=body]')).toHaveValue('Review draft shared between Conversation and Files changed.');
  await expect(dialog.getByRole('combobox', { name: 'Review', exact: true })).toHaveValue('approved');
  for (const width of [1440, 390]) {
    await page.setViewportSize({ width, height: width === 390 ? 844 : 1000 });
    await noOverflow(page);
    await capture(page, `review-${width}.png`);
  }
  await page.setViewportSize({ width: 1440, height: 1000 });
  await dialog.getByRole('button', { name: 'Cancel', exact: true }).click();
  const trigger = page.locator('.workspace-toolbar').getByRole('button', { name: 'Review', exact: true });
  await trigger.focus(); await page.keyboard.press('Enter');
  await expect(dialog).toBeVisible();
  await dialog.getByRole('button', { name: 'Submit review', exact: true }).focus();
  await page.keyboard.press('Tab');
  expect(await dialog.evaluate(element => element.contains(document.activeElement))).toBe(true);
  await page.keyboard.press('Escape');
  await expect(dialog).not.toBeVisible();
  await expect(trigger).toBeFocused();
  await trigger.click();
  // An actual rejected server submission must reopen the modal with both fields.
  await dialog.locator('[name=decision]').evaluate(element => { const option = document.createElement('option'); option.value = 'invalid'; option.textContent = 'Invalid'; element.append(option); (element as HTMLSelectElement).value = 'invalid'; });
  await dialog.getByRole('button', { name: 'Submit review', exact: true }).click();
  await expect(dialog).toBeVisible();
  await expect(dialog.getByRole('alert')).toBeVisible();
  await expect(dialog.locator('textarea[name=body]')).toHaveValue('Review draft shared between Conversation and Files changed.');
  await expect(dialog.getByRole('combobox', { name: 'Review', exact: true })).toHaveValue('invalid');
  await dialog.getByRole('combobox', { name: 'Review', exact: true }).selectOption('approved');
  await dialog.getByRole('button', { name: 'Submit review', exact: true }).click();
  await expect(page).toHaveURL(url);
  await expect(page.locator('.pr-conversation-timeline')).toContainText('Review draft shared between Conversation and Files changed.');
  for (const width of [1440, 390]) {
    await page.setViewportSize({ width, height: width === 390 ? 844 : 1000 });
    await capture(page, `conversation-${width}.png`);
  }
});

test('a rejected old review cannot silently move its draft to the new target', async ({ page }) => {
  const url = await createPR(page, 'pr-ux-stale');
  const header = await page.request.get(url + '?edit=header');
  const html = await header.text();
  const editVersion = html.match(/name="edit_version" value="(\d+)"/)![1];
  const csrf = html.match(/name="csrf_token" value="([^"]+)"/)![1];
  await page.getByRole('link', { name: /^Files changed/ }).click();
  await page.locator('.workspace-toolbar').getByRole('button', { name: 'Review', exact: true }).click();
  const dialog = page.getByRole('dialog', { name: 'Review changes', exact: true });
  await write(page, 'This draft belongs to the original target.');
  await dialog.getByRole('combobox', { name: 'Review', exact: true }).selectOption('approved');
  const retarget = await page.request.post(url + '/edit-header?tab=discussion', {
    form: { csrf_token: csrf, edit_version: editVersion, title: 'Review a newer target', target: 'master' }, maxRedirects: 0,
  });
  expect(retarget.status()).toBe(303);
  await dialog.getByRole('button', { name: 'Submit review', exact: true }).click();
  await expect(dialog).toBeVisible();
  await expect(dialog).toContainText('This comparison is no longer current.');
  await expect(dialog.locator('textarea[name=body]')).toHaveValue('This draft belongs to the original target.');
  await expect(dialog.locator('[name=target]')).toHaveValue('pr-ux-base');
  await expect(dialog.getByRole('combobox', { name: 'Review', exact: true })).toHaveValue('approved');
  await expect(dialog.getByRole('button', { name: 'Submit review', exact: true })).toBeDisabled();
  await page.goto(url);
  await expect(page.locator('.mr-review-form textarea[name=body]')).toHaveValue('');
  await expect(page.locator('.mr-workspace')).toHaveAttribute('data-draft-range', /&target=master$/);
  const updated = await (await page.request.get(url + '?edit=header')).text();
  const returned = await page.request.post(url + '/edit-header?tab=discussion', {
    form: {
      csrf_token: csrf, edit_version: updated.match(/name="edit_version" value="(\d+)"/)![1],
      title: 'Return to the original target', target: 'pr-ux-base',
    }, maxRedirects: 0,
  });
  expect(returned.status()).toBe(303);
  await page.goto(url + '?tab=changes');
  await expect(dialog).toBeVisible();
  await expect(dialog.locator('textarea[name=body]')).toHaveValue('This draft belongs to the original target.');
  await expect(dialog.getByRole('combobox', { name: 'Review', exact: true })).toHaveValue('comment');
  await expect(dialog).toContainText('Review context changed');
});

test('inline server errors reopen the original editor and retain a read-only recovery location', async ({ page }) => {
  await createPR(page, 'pr-ux-inline');
  await page.getByRole('link', { name: /^Files changed/ }).click();
  const main = page.locator('.structured-file').filter({ has: page.locator('.workspace-file-path', { hasText: 'main.mbt' }) }).first();
  await main.getByRole('button', { name: 'new line 2', exact: true }).click();
  const form = page.locator('[data-inline-form]');
  await expect(form.locator('.CodeMirror')).toBeVisible();
  const location = await form.evaluate(node => Object.fromEntries([...new FormData(node as HTMLFormElement)].filter(([key]) => ['document_id', 'file_id', 'hunk_id', 'side', 'start_line', 'end_line', 'base_sha', 'head_sha', 'target', 'target_sha', 'mode'].includes(key))));
  // Native submission bypasses the browser's length guard to exercise the real
  // server rejection and full-page recovery, rather than a mocked error page.
  await form.evaluate(node => {
    const form = node as HTMLFormElement;
    (form.elements.namedItem('body') as HTMLTextAreaElement).value = 'Preserved comment '.repeat(1200);
    HTMLFormElement.prototype.submit.call(form);
  });
  await expect(page.locator('#inline-composer [role=alert]')).toBeVisible();
  await expect(page.locator('.structured-inline-composer')).toBeVisible();
  await expect(page.locator('[data-inline-form] textarea[name=body]')).toHaveValue('Preserved comment '.repeat(1200));
  for (const [name, value] of Object.entries(location)) await expect(page.locator(`[data-inline-form] [name=${name}]`)).toHaveValue(String(value));
  await expect(page.getByText('Enter a code location manually', { exact: true })).toHaveCount(0);
  await expect(page.locator('[data-inline-form] input[name=path]')).toHaveAttribute('type', 'hidden');
});

for (const submission of ['enhanced', 'native', 'native without draft storage']) {
  test('an unavailable inline file keeps the draft after ' + submission + ' submission', async ({ page }) => {
    const blockedStorage = submission === 'native without draft storage';
    if (blockedStorage) {
      await page.addInitScript(() => {
        const setItem = Storage.prototype.setItem;
        Storage.prototype.setItem = function (key, value) {
          if (key.startsWith('moonhub.draft:')) throw new DOMException('Draft storage unavailable', 'QuotaExceededError');
          setItem.call(this, key, value);
        };
      });
    }
    const url = await createPR(page, 'pr-ux-inline-missing-file-' + submission.replaceAll(' ', '-'));
    const changes = page.getByRole('link', { name: /^Files changed/ });
    const originalUrl = new URL((await changes.getAttribute('href'))!, url);
    const recoveryUrl = new URL(originalUrl);
    recoveryUrl.searchParams.set('commit', '');
    const changesUrl = recoveryUrl.href;
    await changes.click();
    const main = page.locator('.structured-file').filter({ has: page.locator('.workspace-file-path', { hasText: 'main.mbt' }) });
    const line = main.getByRole('button', { name: 'new line 2', exact: true });
    await line.click();
    const composer = page.locator('#inline-composer');
    const form = composer.locator('[data-inline-form]');
    const body = form.locator('textarea[name=body]');
    const draft = 'Keep this comment at its original location.';
    const missingFile = 'f'.repeat(64);
    await expect(form.locator('.CodeMirror')).toBeVisible();
    await page.keyboard.insertText(draft);
    await expect(body).toHaveValue(draft);
    await form.locator('[name=file_id]').evaluate((field, value) => { (field as HTMLInputElement).value = value; }, missingFile);
    let pending: Route | undefined;
    if (submission === 'enhanced') await page.route(url + '/inline-comment?*', route => { pending = route; });
    else await form.evaluate(node => node.setAttribute('data-native-navigation', ''));
    await form.getByRole('button', { name: 'Comment', exact: true }).click();
    if (submission === 'enhanced') {
      await expect.poll(() => pending?.request().method()).toBe('POST');
      await expect(form).toHaveAttribute('inert', '');
      await form.locator('.CodeMirror textarea').evaluate(node => (node as HTMLTextAreaElement).focus());
      await page.keyboard.insertText('Edit after submission');
      await expect(body).toHaveValue(draft);
      await pending!.continue();
    }
    await expect(composer.getByRole('alert')).toContainText('The saved file is unavailable in this comparison.');
    await expect(composer.locator('.inline-recovery-location')).toHaveText('Saved location: main.mbt · new lines 2–2.');
    await expect(body).toHaveValue(draft);
    await expect(form.locator('[name=file_id]')).toHaveValue(missingFile);
    const backToChanges = page.getByRole('link', { name: 'Back to changes', exact: true });
    if (submission === 'enhanced') {
      pending = undefined;
      await form.getByRole('button', { name: 'Comment', exact: true }).click();
      await expect.poll(() => pending?.request().method()).toBe('POST');
      const allowed = await backToChanges.evaluate(link => link.dispatchEvent(new MouseEvent('click', { bubbles: true, cancelable: true })));
      expect(allowed).toBe(false);
      await pending!.continue();
      await expect(form).not.toHaveAttribute('inert', '');
      await expect(composer.getByRole('alert')).toBeVisible();
      await expect(body).toHaveValue(draft);
      let upload: Route | undefined;
      await page.route('**/attachments?*', route => { upload = route; });
      await composer.locator('input[type=file]').setInputFiles({ name: 'draft.txt', mimeType: 'text/plain', buffer: Buffer.from(draft) });
      await expect.poll(() => upload?.request().method()).toBe('POST');
      await backToChanges.click();
      const uploadStatus = composer.locator('.markdown-editor-status');
      await expect(uploadStatus).toContainText('Wait for file uploads to finish before leaving this page.');
      await upload!.fulfill({ status: 500, json: { error: { message: 'Fixture upload failure' } } });
      await expect(uploadStatus).toContainText('Fixture upload failure');
    }
    if (blockedStorage) {
      const leaving = page.waitForEvent('dialog');
      const openChanges = backToChanges.click();
      const dialog = await leaving;
      expect(dialog.type()).toBe('confirm');
      expect(dialog.message()).toContain('This draft could not be saved.');
      await dialog.dismiss();
      await openChanges;
      await expect(body).toHaveValue(draft);
      let returning: Route | undefined;
      await page.route(changesUrl, route => { returning = route; }, { times: 1 });
      const confirming = page.waitForEvent('dialog');
      const confirmLeave = backToChanges.click();
      const confirmDialog = await confirming;
      await confirmDialog.accept();
      await confirmLeave;
      await expect.poll(() => returning?.request().method()).toBe('GET');
      await expect(backToChanges).toHaveAttribute('inert', '');
      const allowed = await backToChanges.evaluate(link => link.dispatchEvent(new MouseEvent('click', { bubbles: true, cancelable: true })));
      expect(allowed).toBe(false);
      await expect(body).toHaveValue(draft);
      await returning!.continue();
      await expect(page).toHaveURL(changesUrl);
      await expect(line).toBeVisible();
      return;
    }
    if (submission === 'enhanced') {
      let returning: Route | undefined;
      await page.route(changesUrl, route => { returning = route; }, { times: 1 });
      await backToChanges.click();
      await expect.poll(() => returning?.request().method()).toBe('GET');
      await expect(form).toHaveAttribute('inert', '');
      const retry = form.getByRole('button', { name: 'Comment', exact: true });
      await retry.evaluate(button => (button as HTMLButtonElement).focus());
      await expect(retry).not.toBeFocused();
      await returning!.continue();
    } else await backToChanges.click();
    await expect(page).toHaveURL(changesUrl);
    await expect(body).toHaveValue(draft);
    if (submission === 'native') {
      await page.goBack();
      await expect(page).toHaveURL(originalUrl.href);
      await expect(body).toHaveValue(draft);
    }
    await composer.getByRole('button', { name: 'Cancel', exact: true }).click();
    await expect(composer).toBeHidden();
    await line.click();
    await expect(composer).toBeVisible();
    await expect(body).toHaveValue(draft);
    await expect(form.locator('[name=file_id]')).toHaveValue(missingFile);
    await composer.getByRole('button', { name: 'Discard draft', exact: true }).click();
    await line.click();
    await expect(form.locator('[name=file_id]')).not.toHaveValue(missingFile);
    await expect(body).toHaveValue('');
  });
}


test('Conversation shows preparation errors without a run and approvals return to checks', async ({ page }) => {
  await createPR(page, 'pr-ux-checks', 'pr-ux-checks-base');
  const checks = page.getByRole('region', { name: 'Checks', exact: true });
  await expect.poll(async () => {
    await page.reload();
    return checks.getByRole('alert').count();
  }, { timeout: 15000, intervals: [500, 1000] }).toBeGreaterThan(0);
  await expect(checks).toContainText('.github/workflows/review-check.yml');
  await expect(checks).toContainText('Required for merge');
  await expect(checks.getByRole('link', { name: 'Refresh checks', exact: true })).toHaveAttribute('href', /tab=checks&base_sha=[a-f0-9]{40}&head_sha=[a-f0-9]{40}&target=[^&]+#pr-checks$/);
  await expect(checks.locator('a[href*="/pipelines/"]')).toHaveCount(0);
  for (const width of [1440, 390]) {
    await page.setViewportSize({ width, height: width === 390 ? 844 : 1000 });
    await checks.scrollIntoViewIfNeeded();
    await noOverflow(page);
    await capture(page, `checks-preparation-${width}.png`);
  }
  await checks.getByRole('button', { name: 'Approve and run checks', exact: true }).click();
  await expect(page).toHaveURL(/tab=checks&base_sha=[a-f0-9]{40}&head_sha=[a-f0-9]{40}&target=[^&]+#pr-checks$/);
  await expect(checks).toBeInViewport();
});

test('Conversation editor and file-level notices are visible without opening a review', async ({ page, browser }) => {
  test.setTimeout(60000);
  const pr = await createPR(page, 'settings-update', 'settings-base');
  const editor = page.locator('.review-composer');
  await expect(editor.getByRole('button', { name: 'Comment', exact: true })).toBeVisible();
  const submit = editor.getByRole('button', { name: 'Comment', exact: true });
  const close = editor.getByRole('button', { name: 'Close pull request' });
  await expect(submit).toBeDisabled();
  const icon = close.locator('[data-icon="pr-close"]');
  await expect(icon).toBeVisible();
  expect(await icon.evaluate(node => getComputedStyle(node, '::before').maskImage)).toContain('data:image/svg+xml');
  await expect(icon).toHaveCSS('color', 'rgb(207, 34, 46)');
  await expect(editor.locator('.CodeMirror-placeholder')).toHaveText('Add your comment here…');
  await expect(editor.locator('.markdown-editor-help')).toHaveText('Paste, drop, or click to add files');
  for (const width of [1440, 390]) {
    await page.setViewportSize({ width, height: 1000 });
    await editor.evaluate(node => node.scrollIntoView({ block: 'center' }));
    await noOverflow(page);
    expect((await close.boundingBox())!.y).toBe((await submit.boundingBox())!.y);
    await capture(page, 'empty-' + width + '.png');
  }
  await write(page, 'The **default settings** look good. Can we document the two exceptions?');
  for (const width of [1440, 390]) {
    await page.setViewportSize({ width, height: 1000 });
    await editor.evaluate(node => node.scrollIntoView({ block: 'center' }));
    await noOverflow(page);
    await expect(submit).toBeEnabled();
    await capture(page, 'comment-' + width + '.png');
    await editor.getByRole('button', { name: 'Preview', exact: true }).click();
    await expect(editor.locator('.markdown-editor-preview strong')).toHaveText('default settings');
    await capture(page, 'preview-' + width + '.png');
    await editor.getByRole('button', { name: 'Write', exact: true }).click();
  }
  await page.getByRole('link', { name: /^Files changed/ }).click();
  await expect(page.locator('.filtered-file')).toHaveCount(1);
  await expect(page.locator('.inline-discussions')).toBeEmpty();
  await expect(page.getByText('Code discussions', { exact: true })).toHaveCount(0);
  for (const width of [1440, 390]) for (const layout of ['Split', 'Unified']) {
    await page.setViewportSize({ width, height: 1000 });
    await page.getByRole('button', { name: layout, exact: true }).click();
    const notice = page.locator('.filtered-file');
    await notice.evaluate(node => node.scrollIntoView({ block: 'center' }));
    expect(await notice.evaluate(node => Math.abs(node.getBoundingClientRect().left - node.closest('article')!.getBoundingClientRect().left))).toBeLessThan(3);
    await noOverflow(page);
    await capture(page, 'filtered-' + layout + '-' + width + '.png');
  }
  await page.goto('/alice/demo/commits?rev=settings-update');
  await commitLink(page, 'Enable settings for !1').click();
  await expect(page.locator('.commit-revisions a[href*="/merge-requests/"]')).toHaveAttribute('href', new URL(pr).pathname);
  await expect(page.locator('.filtered-file')).toBeVisible();
  const url = new URL(page.url());
  url.searchParams.set('file_id', (await page.locator('.structured-file').filter({ has: page.locator('.filtered-file') }).getAttribute('data-file-id'))!);
  const native = await browser.newContext({ javaScriptEnabled: false, storageState: await page.context().storageState() });
  const fallback = await native.newPage();
  await fallback.goto(url.href);
  await expect(fallback.locator('.filtered-file')).toHaveText('Test changes are hidden. Turn off “Ignore tests” to show them.');
  await capture(fallback, 'no-script.png');
  await native.close();
});

test('narrow viewport keeps PR branch copy buttons attached and opens diff file menu upward', async ({ page }) => {
  await page.context().grantPermissions(['clipboard-read', 'clipboard-write']);
  await page.setViewportSize({ width: 375, height: 740 });
  await login(page);
  await page.goto('/alice/public/merge-requests/1?tab=changes&version=1');
  await expect(page.locator('.structured-file-body').first()).toHaveAttribute('data-ready', 'true');
  await noOverflow(page);

  for (const branch of ['feature/breadcrumbs', 'master']) {
    const ref = page.locator('.mr-branch-reference').filter({
      has: page.locator('code', { hasText: branch }),
    });
    const codeBox = (await ref.locator('code').boundingBox())!;
    const buttonBox = (await ref.getByRole('button', { name: 'Copy branch ' + branch, exact: true }).boundingBox())!;
    expect(buttonBox.x).toBeGreaterThanOrEqual(codeBox.x + codeBox.width - 1);
    const codeCenterY = codeBox.y + codeBox.height / 2;
    const buttonCenterY = buttonBox.y + buttonBox.height / 2;
    expect(Math.abs(buttonCenterY - codeCenterY)).toBeLessThanOrEqual(Math.max(codeBox.height, buttonBox.height) / 2);
  }

  const file = page.locator('.structured-file').filter({
    has: page.locator('.workspace-file-path', { hasText: 'src/main.mbt' }),
  });
  const header = file.locator('.workspace-file-header');
  await expect(header).toBeVisible();
  await header.evaluate(node => {
    const targetY = window.innerHeight - 100;
    const currentY = node.getBoundingClientRect().top;
    window.scrollBy(0, currentY - targetY);
  });
  const scrollBefore = await page.evaluate(() => window.scrollY);
  const menu = file.locator('.workspace-file-menu');
  const trigger = menu.locator('summary');
  const triggerBox = (await trigger.boundingBox())!;
  expect(triggerBox.y).toBeGreaterThan(500);
  await trigger.click();
  await expect(menu).toHaveAttribute('open', '');
  await expect(menu).toHaveAttribute('data-open-up', '');
  expect(await page.evaluate(() => window.scrollY)).toBe(scrollBefore);

  const copyLink = menu.getByRole('button', { name: 'Copy file link', exact: true });
  await expect(copyLink).toBeVisible();
  for (const action of await menu.locator('a, button').all()) {
    const box = (await action.boundingBox())!;
    expect(box.y).toBeGreaterThanOrEqual(0);
    expect(box.y + box.height).toBeLessThanOrEqual(740);
    expect(box.x).toBeGreaterThanOrEqual(0);
    expect(box.x + box.width).toBeLessThanOrEqual(375);
  }
  await copyLink.click();
  await expect.poll(() => page.evaluate(() => navigator.clipboard.readText())).toContain('file_id=');
  expect(await page.evaluate(() => window.scrollY)).toBe(scrollBefore);
});
