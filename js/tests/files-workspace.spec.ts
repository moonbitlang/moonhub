import { test, expect, type Page } from '@playwright/test';
import { join } from 'node:path';

test.use({ viewport: { width: 1440, height: 1000 } });

async function login(page: Page) {
  await page.goto('/-/login');
  await page.locator('[name=name_key]').fill('alice');
  await page.locator('[name=password]').fill('browser-test-password');
  await page.getByRole('button', { name: 'Sign in', exact: true }).click();
  await expect(page).toHaveURL(/\/$/, { timeout: 15000 });
}
async function commit(page: Page, branch = 'moondiff-feature', subject = 'MoonDiff reordered declarations') {
  await page.goto(`/alice/demo/commits?rev=${branch}`);
  await page.getByRole('row').filter({ hasText: subject }).getByRole('link').click();
  await expect(page.locator('.workspace-toolbar')).toBeVisible();
}
async function createPR(page: Page, branch = 'workspace-feature', base = 'workspace-base') {
  await page.goto('/alice/demo/merge-requests/new');
  await page.getByLabel('Compare branch', { exact: true }).selectOption(branch);
  await page.getByLabel('Base branch', { exact: true }).selectOption(base);
  await page.getByLabel('Title', { exact: true }).fill(`Files workspace ${Date.now()}`);
  await page.getByRole('button', { name: 'Create pull request', exact: true }).click();
  await expect(page).toHaveURL(/\/merge-requests\/\d+$/);
  await page.getByRole('link', { name: /^Files changed(?: \d+)?$/ }).click();
  await expect(page.locator('.workspace-toolbar')).toBeVisible();
}
function file(page: Page, path: string) { return page.locator('.structured-file').filter({ has: page.locator('.workspace-file-path', { hasText: path }) }).first(); }
async function capture(page: Page, name: string) {
  if (process.env.MOONHUB_SCREENSHOT_DIR) await page.screenshot({ path: join(process.env.MOONHUB_SCREENSHOT_DIR, name), fullPage: false });
}

test('commit workspace preserves defaults, metadata, modes and independent Split scrolling', async ({ page }) => {
  await login(page); await commit(page);
  const toolbar = page.locator('.workspace-toolbar');
  await expect(page.locator('.site-header .structured-toolbar')).toHaveCount(0);
  await expect(toolbar.getByRole('button', { name: 'Token', exact: true })).toHaveAttribute('aria-pressed', 'true');
  await expect(toolbar.getByRole('button', { name: 'Split', exact: true })).toHaveAttribute('aria-pressed', 'true');
  for (const name of ['Ignore comments', 'Ignore tests', 'Wrap lines']) await expect(toolbar.getByLabel(name, { exact: true })).toBeChecked();
  await expect(page.getByLabel('Viewed', { exact: true })).toHaveCount(0);
  await expect(file(page, 'main.mbt').getByText(/Declaration order changed/)).toBeVisible();
  await expect(file(page, 'main.mbt').locator('.workspace-stats')).toContainText('+');
  await toolbar.getByRole('button', { name: 'AST', exact: true }).click();
  await expect(file(page, 'main.mbt').locator('.structured-metadata')).toContainText('ast');
  await capture(page, 'ast-declarations.png');
  await toolbar.getByRole('button', { name: 'Line', exact: true }).click();
  await expect(file(page, 'main.mbt').locator('.structured-metadata')).toContainText('line');
  await expect(toolbar.getByLabel('Ignore comments', { exact: true })).toBeDisabled();
  await capture(page, 'commit-workspace.png');
});

test('complete directory searches later pages, restores links and limits bodies for 3000 files', async ({ page }) => {
  test.setTimeout(90000);
  await login(page);
  let active = 0, maximum = 0, requests = 0;
  page.on('request', request => { const url = new URL(request.url()); if (url.pathname.endsWith('/diff') && url.searchParams.has('file_id')) { requests++; maximum = Math.max(maximum, ++active); } });
  page.on('requestfinished', request => { const url = new URL(request.url()); if (url.pathname.endsWith('/diff') && url.searchParams.has('file_id')) active--; });
  page.on('requestfailed', request => { const url = new URL(request.url()); if (url.pathname.endsWith('/diff') && url.searchParams.has('file_id')) active--; });
  await commit(page, 'wide-browse', 'Add 3,000 browse entries');
  await expect(page.getByText(/Loading directory:/)).toHaveCount(0, { timeout: 30000 });
  expect(await page.locator('.structured-file').count()).toBeGreaterThan(2900);
  expect(await page.locator('.structured-file-body').count()).toBeLessThan(15);
  expect(requests).toBeLessThan(15); expect(maximum).toBeLessThanOrEqual(2);
  await page.getByRole('searchbox', { name: 'Find a file' }).fill('wide-2999.txt');
  await page.getByRole('navigation', { name: 'Changed files', exact: true }).getByRole('link', { name: /wide-2999.txt/ }).click();
  await expect(page).toHaveURL(/page=31/);
  await expect(file(page, 'wide-2999.txt').locator('[data-source-line]').first()).toBeInViewport();
  const url = page.url(); await page.reload();
  await expect(file(page, 'wide-2999.txt').locator('[data-source-line]').first()).toBeInViewport();
  await page.getByRole('searchbox', { name: 'Find a file' }).fill('wide-0001.txt');
  await page.getByRole('navigation', { name: 'Changed files', exact: true }).getByRole('link', { name: /wide-0001.txt/ }).click();
  await expect(page).toHaveURL(/page=1(?:&|#)/);
  await page.goBack(); await expect(page).toHaveURL(url);
  await expect(file(page, 'wide-2999.txt').locator('[data-source-line]').first()).toBeInViewport();
});

test('Viewed persists per account, collapses explicitly, rolls back failures and has native forms', async ({ page, browser }) => {
  await login(page); await createPR(page);
  const main = file(page, 'main.mbt');
  const viewed = main.getByLabel('Viewed', { exact: true });
  await expect(viewed).not.toBeChecked();
  await viewed.check(); await expect(viewed).toBeChecked();
  await expect(main.locator('.workspace-file-content')).toHaveCount(0);
  await page.reload(); await expect(file(page, 'main.mbt').getByLabel('Viewed', { exact: true })).toBeChecked();
  await page.getByLabel('Hide viewed', { exact: true }).check();
  await expect(file(page, 'main.mbt')).toHaveCount(0);
  await page.getByLabel('Hide viewed', { exact: true }).uncheck();
  await page.route('**/merge-requests/*/viewed', route => route.fulfill({ status: 503, body: 'temporary failure' }));
  await file(page, 'main.mbt').getByLabel('Viewed', { exact: true }).uncheck();
  await expect(file(page, 'main.mbt').getByLabel('Viewed', { exact: true })).toBeChecked();
  await expect(file(page, 'main.mbt').getByRole('status')).toContainText('previous state was restored');
  await page.unroute('**/merge-requests/*/viewed');
  await page.route('**/merge-requests/*/viewed', route => route.fulfill({ status: 200, contentType: 'text/html', body: '<h1>Sign in</h1>' }));
  await file(page, 'main.mbt').getByLabel('Viewed', { exact: true }).uncheck();
  await expect(file(page, 'main.mbt').getByLabel('Viewed', { exact: true })).toBeChecked();
  await expect(file(page, 'main.mbt').getByRole('status')).toContainText('previous state was restored');
  await page.unroute('**/merge-requests/*/viewed');
  const context = await browser.newContext({ javaScriptEnabled: false, storageState: await page.context().storageState() });
  const native = await context.newPage(); await native.goto(page.url());
  await expect(native.locator('[data-diff-fallback] form').first()).toBeVisible();
  await expect(native.getByRole('button', { name: 'Mark unviewed', exact: true })).toHaveCount(1);
  await context.close();
  await file(page, 'main.mbt').getByLabel('Viewed', { exact: true }).uncheck();
  await file(page, 'main.mbt').getByRole('button', { name: 'Expand main.mbt', exact: true }).click();
  await expect(file(page, 'main.mbt').locator('[data-source-line]').first()).toBeVisible();
  await capture(page, 'token-split-workspace.png');
});

test('inline discussions render at source rows and drafts retain identity across mode and context changes', async ({ page }) => {
  test.setTimeout(90000);
  await login(page); await createPR(page, 'workspace-review', 'workspace-review-base');
  await page.getByRole('button', { name: 'Unified', exact: true }).click();
  const main = file(page, 'main.mbt');
  await main.getByRole('button', { name: 'new line 3', exact: true }).click();
  const form = page.locator('[data-inline-form]');
  await expect(form.locator('.CodeMirror')).toBeVisible();
  await form.locator('.CodeMirror').click(); await page.keyboard.insertText('Workspace discussion');
  const identity = await form.locator('[name=document_id]').inputValue();
  await page.getByRole('button', { name: 'Line', exact: true }).click();
  await expect(main.locator('.structured-metadata')).toContainText('line');
  await main.getByRole('button', { name: 'Show 20 more context lines', exact: true }).click();
  await expect(form.locator('[name=document_id]')).toHaveValue(identity);
  await expect(form.locator('textarea[name=body]')).toHaveValue('Workspace discussion');
  await form.getByRole('button', { name: 'Start discussion', exact: true }).click();
  await expect(page.locator('.structured-discussion-row .mr-comment').filter({ hasText: 'Workspace discussion' })).toBeVisible();
  const thread = page.locator('.structured-discussion-row .mr-discussion').filter({ hasText: 'Workspace discussion' });
  await thread.locator('.discussion-reply > summary').click();
  await expect(thread.locator('.CodeMirror')).toBeVisible();
  await thread.locator('.CodeMirror').click(); await page.keyboard.insertText('Reply from the diff');
  await thread.getByRole('button', { name: 'Send reply', exact: true }).click();
  await expect(page.locator('.structured-discussion-row .mr-comment').filter({ hasText: 'Reply from the diff' })).toBeVisible();
  await page.getByRole('button', { name: 'Unified', exact: true }).click();
  await expect(page.locator('.structured-discussion-row .mr-comment').filter({ hasText: 'Reply from the diff' })).toBeVisible();
  await page.locator('.structured-discussion-row .mr-discussion').filter({ hasText: 'Workspace discussion' }).evaluate(node => node.scrollIntoView({ block: 'center' }));
  const toolbar = (await page.locator('.workspace-toolbar').boundingBox())!;
  const tabs = (await page.locator('.repository-tabs').boundingBox())!;
  const header = (await main.locator('.workspace-file-header').boundingBox())!;
  expect(toolbar.y).toBeGreaterThanOrEqual(tabs.y + tabs.height - 1);
  expect(header.y).toBeGreaterThanOrEqual(toolbar.y + toolbar.height - 1);
  await capture(page, 'unified-inline-discussion.png');
  // Cross the independent reply cursor while the SSR preview still contains
  // the newest replies. Loading the missing middle must preserve ID order.
  await thread.locator('.discussion-reply form').evaluate(async node => {
    const form = node as HTMLFormElement;
    for (let i = 0; i < 54; i++) {
      const data = new URLSearchParams();
      for (const [key, value] of new FormData(form)) data.set(key, String(value));
      data.set('body', `Cursor reply ${i}`);
      const response = await fetch(form.action, { method: 'POST', body: data });
      if (!response.ok) throw new Error(`Reply fixture failed: ${response.status}`);
    }
  });
  await page.reload();
  const pagedThread = page.locator('.structured-discussion-row .mr-discussion').filter({ hasText: 'Workspace discussion' });
  const more = pagedThread.getByRole('button', { name: 'Load more replies', exact: true });
  await expect(more).toBeVisible();
  await more.click();
  await expect(pagedThread.locator('.discussion-replies > li')).toHaveCount(55);
  const ids = await pagedThread.locator('.discussion-replies .discussion-comment').evaluateAll(nodes => nodes.map(node => Number(node.id.replace('comment-', ''))));
  expect(ids).toEqual([...ids].sort((a, b) => a - b));
  expect(new Set(ids).size).toBe(55);
  await expect(more).toHaveCount(0);
});

test('390px file drawer closes on Escape and returns focus without horizontal overflow', async ({ page }) => {
  await page.setViewportSize({ width: 390, height: 844 });
  await login(page); await commit(page);
  await expect(page.getByRole('button', { name: 'Unified', exact: true })).toHaveAttribute('aria-pressed', 'true');
  const trigger = page.getByRole('button', { name: 'Files', exact: true });
  await trigger.click();
  await expect(page.getByRole('dialog', { name: 'File directory', exact: true })).toBeVisible();
  await expect(page.getByRole('searchbox', { name: 'Find a file' })).toBeFocused();
  await capture(page, 'mobile-file-drawer.png');
  await page.keyboard.press('Escape'); await expect(trigger).toBeFocused();
  await expect(page.getByRole('dialog')).toHaveCount(0);
  expect(await page.evaluate(() => document.documentElement.scrollWidth)).toBeLessThanOrEqual(390);
});

test('directory failures remain retryable and rename search matches the old path', async ({ page }) => {
  await login(page);
  let fail = true;
  await page.route('**/diff/files?*', route => new URL(route.request().url()).searchParams.get('page') === '2' && fail ? route.fulfill({ status: 503, body: 'temporary failure' }) : route.continue());
  await commit(page, 'moondiff-paged', 'Paged browser changes');
  await expect(page.getByRole('button', { name: 'Retry directory', exact: true })).toBeVisible();
  await page.getByRole('searchbox', { name: 'Find a file' }).fill('z-old.txt');
  await expect(page.getByText('No matching files.', { exact: true })).toHaveCount(0);
  await expect(page.getByText('Searching loaded files; more files are loading…', { exact: true })).toBeVisible();
  fail = false; await page.getByRole('button', { name: 'Retry directory', exact: true }).click();
  await page.getByRole('navigation', { name: 'Changed files', exact: true }).getByRole('link', { name: /z-new.txt/ }).click();
  await expect(page).toHaveURL(/page=2/);
  await expect(file(page, 'z-new.txt').locator('.workspace-file-path')).toHaveText('z-old.txt → z-new.txt');
  await expect(file(page, 'z-new.txt').locator('[data-source-line]').first()).toBeInViewport();
});

test('body cache evicts documents beyond its budget and virtualized files reload correctly', async ({ page }) => {
  test.setTimeout(120000);
  await login(page);
  const requests = new Map<string, number>();
  // Keep the response near one MiB while limiting per-file DOM work.
  const text = 'wide cache fixture '.repeat(280);
  await page.route('**/commit/*/diff?*', async route => {
    const id = new URL(route.request().url()).searchParams.get('file_id');
    if (!id) return route.continue();
    requests.set(id, (requests.get(id) ?? 0) + 1);
    const response = await route.fetch();
    const result = await response.json();
    result.document.sections = [{ id: 'cache', kind: 'whole', fallbacks: [], hunks: [{ id: 'cache:0', rows: Array.from({ length: 100 }, (_, i) => ({ kind: 'change', old: { number: i + 1, segments: [{ kind: 'changed', text }] }, new: { number: i + 1, segments: [{ kind: 'changed', text: `${text} new` }] } })) }] }];
    await route.fulfill({ json: result });
  });
  await commit(page, 'moondiff-paged', 'Paged browser changes');
  await page.getByLabel('Wrap lines', { exact: true }).uncheck();
  const navigation = page.getByRole('navigation', { name: 'Changed files', exact: true });
  for (let i = 100; i < 112; i++) {
    await navigation.getByRole('link', { name: new RegExp(`a-${i}\\.txt$`) }).click();
    await expect(file(page, `a-${i}.txt`).locator('.structured-file-body')).toBeVisible();
    await expect(file(page, `a-${i}.txt`).locator('[data-source-line]').first()).toBeVisible({ timeout: 15000 });
    expect(await page.locator('.structured-file-body').count()).toBeLessThan(10);
  }
  const first = await navigation.getByRole('link', { name: /a-100\.txt$/ }).getAttribute('href');
  const id = new URL(first!).searchParams.get('file_id')!;
  const before = requests.get(id) ?? 0;
  await navigation.getByRole('link', { name: /a-100\.txt$/ }).click();
  await expect.poll(() => requests.get(id) ?? 0).toBeGreaterThan(before);
  await expect(file(page, 'a-100.txt').locator('[data-source-line]').first()).toBeInViewport({ timeout: 15000 });
  await page.unrouteAll({ behavior: 'wait' });
});

test('unavailable statistics retain navigation and can be retried', async ({ page }) => {
  await login(page); await commit(page);
  await page.evaluate(() => {
    const host = document.querySelector<HTMLElement>('moonhub-structured-diff')!;
    const manifest = JSON.parse(host.dataset.manifest!);
    for (const file of manifest.files) { file.stats_status = 'unavailable'; file.additions = null; file.deletions = null; }
    const replacement = document.createElement('moonhub-structured-diff');
    for (const attribute of host.attributes) replacement.setAttribute(attribute.name, attribute.value);
    replacement.dataset.manifest = JSON.stringify(manifest); host.replaceWith(replacement);
  });
  const main = file(page, 'main.mbt');
  await expect(main.locator('.workspace-stats')).toHaveText('Stats unavailable');
  await expect(main.locator('[data-source-line]').first()).toBeVisible();
  const retry = main.getByRole('button', { name: 'Retry statistics', exact: true });
  let fail = true;
  await page.route('**/diff/files?*', route => new URL(route.request().url()).searchParams.get('retry_stats') === 'true' && fail ? route.fulfill({ status: 503, body: 'temporary failure' }) : route.continue());
  await retry.click(); await expect(page.locator('.workspace-notice')).toContainText('Unable to load statistics');
  await expect(main.locator('[data-source-line]').first()).toBeVisible();
  fail = false; await retry.click();
  await expect(main.locator('.workspace-stats')).toContainText('+2');
  await expect(retry).toHaveCount(0);
});
