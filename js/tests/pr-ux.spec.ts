import { test, expect, type Page } from '@playwright/test';
import { join } from 'node:path';

test.use({ timezoneId: 'America/Los_Angeles', viewport: { width: 1440, height: 1000 } });

async function createPR(page: Page, branch = 'pr-ux-feature', base = 'pr-ux-base') {
  await page.goto('/-/login');
  await page.locator('[name=name_key]').fill('alice');
  await page.locator('[name=password]').fill('browser-test-password');
  await page.getByRole('button', { name: 'Sign in', exact: true }).click();
  await expect(page).toHaveURL(/\/$/, { timeout: 15000 });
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

test('PR commits group UTC committer dates, escape bodies, copy SHAs and remount through SPA', async ({ page, browser }) => {
  await page.context().grantPermissions(['clipboard-read', 'clipboard-write']);
  const url = await createPR(page);
  await expect(page.getByRole('link', { name: 'Edit title', exact: true })).toBeVisible();
  await expect(page.locator('.mr-tabs a')).toHaveText(['Conversation 0', 'Commits 3', 'Files changed 4']);
  const legacy = await page.request.get(url + '?tab=checks&version=1', { maxRedirects: 0 });
  expect(legacy.status()).toBe(303);
  expect(legacy.headers().location).toBe(new URL(url).pathname + '?tab=discussion&version=1#pr-checks');
  await page.getByRole('link', { name: /^Commits / }).click();
  const rows = page.locator('.pr-commit-row');
  await expect(rows).toHaveCount(3);
  await expect(rows.locator('.pr-commit-subject')).toHaveText(['Add a welcoming greeting and useful helpers', 'Organize the review guide and remove legacy notes', 'Polish the greeting for the next release']);
  await expect(page.locator('.pr-commit-group')).toHaveCount(3);
  await expect(rows.first().locator('time')).toHaveAttribute('data-time-zone', 'UTC');
  await expect(rows.first().locator('time')).toHaveAttribute('title', /UTC/);
  await expect(rows.first().locator('.pr-commit-body')).not.toHaveAttribute('open', '');
  await rows.first().getByLabel('Show commit message', { exact: true }).click();
  await expect(rows.first().locator('pre')).toContainText('Safe text: <script> & "quoted".');
  await expect(rows.first().locator('script')).toHaveCount(0);
  const copy = rows.first().getByRole('button', { name: 'Copy full SHA', exact: true });
  await copy.click();
  await expect(rows.first().getByRole('status')).toHaveText('Copied!');
  expect(await page.evaluate(() => navigator.clipboard.readText())).toBe(await copy.getAttribute('data-copy-sha'));
  await page.evaluate(() => Object.defineProperty(navigator.clipboard, 'writeText', { configurable: true, value: async () => { throw new Error('denied'); } }));
  await copy.click();
  await expect(rows.first().getByRole('status')).toContainText('Copy failed.');
  await expect(rows.first().getByRole('link', { name: 'Browse files at this commit' })).toHaveAttribute('href', /\/tree\/[0-9a-f]{40}$/);
  const commitLink = await rows.first().locator('.pr-commit-subject').getAttribute('href');
  expect(commitLink).toMatch(/version=1&commit=[0-9a-f]{40}&commit_page=1$/);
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
  await nativePage.locator('.pr-commit-body > summary').first().click();
  await expect(nativePage.locator('.pr-commit-body pre').first()).toBeVisible();
  await native.close();
  await page.getByRole('link', { name: /^Conversation/ }).click();
  await expect(page).toHaveURL(/tab=discussion&version=1$/);
  await page.goBack();
  await expect(page).toHaveURL(/tab=commits&version=1$/);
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
  await expect(page.getByText('Enter a code location manually', { exact: true })).toHaveCount(0);
  await expect(page.locator('.workspace-pr-details, .workspace-file-navigation, .workspace-raw-label, .mr-sidebar')).toHaveCount(0);
  await expect(page.locator('.workspace-toolbar strong')).toHaveCount(0);
  await expect(search).toHaveAttribute('placeholder', 'Filter files...');
  await search.fill('old-guide');
  await expect(tree.getByRole('link')).toHaveCount(1);
  await expect(tree.getByRole('link')).toContainText('guide.txt');
  await filter.focus(); await page.keyboard.press('Enter');
  const popup = page.getByRole('dialog', { name: 'File filters', exact: true });
  await expect(popup.getByRole('radio', { name: 'All statuses', exact: true })).toBeFocused();
  await popup.getByRole('radio', { name: 'Modified', exact: true }).check();
  await expect(tree.getByRole('link')).toHaveCount(0);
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
  await page.locator('.structured-file').filter({ has: page.locator('.workspace-file-path', { hasText: 'helpers.mbt' }) }).getByLabel('Viewed', { exact: true }).check();
  await filter.click();
  await popup.getByLabel('Hide viewed', { exact: true }).check();
  await expect(tree.getByRole('link')).toHaveCount(3);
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

test('Review dialog keeps body and decision across tabs, traps focus and recovers errors', async ({ page }) => {
  const url = await createPR(page, 'pr-ux-review');
  await page.getByText('Write a comment or review', { exact: true }).click();
  await write(page, 'Review draft shared between Conversation and Files changed.');
  await page.locator('.mr-review-form select[name=decision]').selectOption('approved');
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

test('a rejected old review cannot silently move its draft to the new version', async ({ page }) => {
  const url = await createPR(page, 'pr-ux-stale');
  const header = await page.request.get(url + '?edit=header');
  const html = await header.text();
  const editVersion = html.match(/name="edit_version" value="(\d+)"/)![1];
  const csrf = html.match(/name="csrf_token" value="([^"]+)"/)![1];
  await page.getByRole('link', { name: /^Files changed/ }).click();
  await page.locator('.workspace-toolbar').getByRole('button', { name: 'Review', exact: true }).click();
  const dialog = page.getByRole('dialog', { name: 'Review changes', exact: true });
  await write(page, 'This draft belongs to the original version.');
  await dialog.getByRole('combobox', { name: 'Review', exact: true }).selectOption('approved');
  const retarget = await page.request.post(url + '/edit-header?tab=discussion&version=1', {
    form: { csrf_token: csrf, edit_version: editVersion, title: 'Review a newer target', target: 'master' }, maxRedirects: 0,
  });
  expect(retarget.status()).toBe(303);
  await dialog.getByRole('button', { name: 'Submit review', exact: true }).click();
  await expect(dialog).toBeVisible();
  await expect(dialog).toContainText('This draft belongs to v1.');
  await expect(dialog.locator('textarea[name=body]')).toHaveValue('This draft belongs to the original version.');
  await expect(dialog.locator('[name=version]')).toHaveValue('1');
  await expect(dialog.getByRole('combobox', { name: 'Review', exact: true })).toHaveValue('approved');
  await expect(dialog.getByRole('button', { name: 'Submit review', exact: true })).toBeDisabled();
  await page.goto(url);
  await page.getByText('Write a comment or review', { exact: true }).click();
  await expect(page.locator('.mr-review-form textarea[name=body]')).toHaveValue('');
  await expect(page.locator('.mr-review-form [name=version]')).toHaveValue('2');
});

test('inline server errors reopen the original editor and retain a read-only recovery location', async ({ page }) => {
  await createPR(page, 'pr-ux-inline');
  await page.getByRole('link', { name: /^Files changed/ }).click();
  const main = page.locator('.structured-file').filter({ has: page.locator('.workspace-file-path', { hasText: 'main.mbt' }) }).first();
  await main.getByRole('button', { name: 'new line 2', exact: true }).click();
  const form = page.locator('[data-inline-form]');
  await expect(form.locator('.CodeMirror')).toBeVisible();
  const location = await form.evaluate(node => Object.fromEntries([...new FormData(node as HTMLFormElement)].filter(([key]) => ['document_id', 'file_id', 'hunk_id', 'side', 'start_line', 'end_line', 'version', 'mode'].includes(key))));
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


test('Conversation shows preparation errors without a run and approvals return to checks', async ({ page }) => {
  const url = await createPR(page, 'pr-ux-checks', 'pr-ux-checks-base');
  const checks = page.getByRole('region', { name: 'Checks', exact: true });
  await expect.poll(async () => {
    await page.reload();
    return checks.getByRole('alert').count();
  }, { timeout: 15000, intervals: [500, 1000] }).toBeGreaterThan(0);
  await expect(checks).toContainText('.github/workflows/review-check.yml');
  await expect(checks).toContainText('Required for merge');
  await expect(checks.getByRole('link', { name: 'Refresh checks', exact: true })).toHaveAttribute('href', /version=1#pr-checks$/);
  await expect(checks.locator('a[href*="/pipelines/"]')).toHaveCount(0);
  for (const width of [1440, 390]) {
    await page.setViewportSize({ width, height: width === 390 ? 844 : 1000 });
    await checks.scrollIntoViewIfNeeded();
    await noOverflow(page);
    await capture(page, `checks-preparation-${width}.png`);
  }
  await checks.getByRole('button', { name: 'Approve and run checks', exact: true }).click();
  await expect(page).toHaveURL(url + '?tab=discussion&version=1#pr-checks');
  await expect(checks).toBeInViewport();
});
