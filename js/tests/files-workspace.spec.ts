import { test, expect, type Locator, type Page } from '@playwright/test';
import { join } from 'node:path';
import { commitLink } from './commit-link';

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
  await commitLink(page, subject).click();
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

async function expectBelowHeader(target: Locator) {
  await expect.poll(() => target.evaluate(node => {
    const header = node.closest('.structured-file')!.querySelector('.workspace-file-header')!;
    const top = node.getBoundingClientRect().top;
    return top >= header.getBoundingClientRect().bottom && top < innerHeight;
  })).toBe(true);
}

for (const view of ['Commit', 'Files changed']) test(`${view} keeps only review controls pinned while scrolling and resizing`, async ({ page }) => {
  await login(page);
  if (view === 'Commit') await commit(page, 'moondiff-review', 'Inline review long file');
  else await createPR(page, 'moondiff-review', 'workspace-review-base');
  const main = file(page, 'main.mbt');
  const line = main.getByRole('button', { name: 'new line 40', exact: true });
  await expect(line).toBeVisible();
  const toolbar = page.locator('.workspace-toolbar');
  for (const [width, height] of [[1440, 900], [1280, 720]]) {
    await page.setViewportSize({ width, height });
    if (width === 1440) await page.evaluate(() => window.scrollTo(0, 730));
    await expect(page.locator('.site-header')).not.toBeInViewport();
    await expect(page.locator('.repository-tabs')).not.toBeInViewport();
    await expect(page.locator('.workspace-files')).toBeInViewport();
    await expect.poll(() => toolbar.evaluate(node => node.getBoundingClientRect().top)).toBe(0);
    const header = (await main.locator('.workspace-file-header').boundingBox())!;
    expect(header.y).toBe((await toolbar.boundingBox())!.height);
    expect(header.y + header.height).toBeLessThanOrEqual(112);
    if (view === 'Files changed') {
      await expect(toolbar.getByRole('button', { name: 'Review', exact: true })).toBeInViewport();
      await expect(toolbar.locator('.workspace-progress')).toBeInViewport();
    }
    await capture(page, `${view}-scrolled-${width}.png`);
  }
  await page.getByRole('navigation', { name: 'Changed files' }).getByRole('link', { name: /main\.mbt$/ }).click();
  await expect(main.locator('.workspace-file-path')).toBeInViewport();
  await expect.poll(() => main.evaluate(node => {
    const gap = node.getBoundingClientRect().top - document.querySelector('.workspace-toolbar')!.getBoundingClientRect().bottom;
    return gap >= 0 && gap <= 10;
  })).toBe(true);
  await page.setViewportSize({ width: 1024, height: 720 });
  await expect.poll(() => toolbar.evaluate(node => {
    const host = node.closest<HTMLElement>('moonhub-structured-diff');
    if (!host) return false;
    const measured = Number.parseFloat(getComputedStyle(host).getPropertyValue('--workspace-toolbar-height'));
    return Math.abs(measured - node.getBoundingClientRect().height) <= 1;
  })).toBe(true);
  await page.evaluate(() => new Promise<void>(resolve => requestAnimationFrame(() => resolve())));
  await page.mouse.move(500, 360);
  await page.mouse.wheel(0, 1);
  await line.evaluate(node => node.scrollIntoView({ block: 'start' }));
  await expectBelowHeader(line);
  await page.evaluate(() => window.scrollTo(0, 0));
  await expect(page.locator('.site-header')).toBeInViewport();
  await expect(page.locator('.repository-tabs')).toBeInViewport();
  if (view === 'Files changed') {
    await page.getByRole('link', { name: /^Conversation/ }).click();
    await expect(page.locator('.site-header')).toHaveCSS('position', 'sticky');
    await expect(page.locator('.repository-tabs')).toHaveCSS('position', 'sticky');
  }
});

async function expectChangePosition(target: Locator) {
  await expect(target).toBeFocused();
  await expect(target).toBeInViewport({ ratio: 1 });
  await expect.poll(() => target.evaluate(node => {
    const above = node.matches('.workspace-file-header') ? document.querySelector('.workspace-toolbar')!
      : node.closest('.structured-file')!.querySelector('.workspace-file-header')!;
    const gap = node.getBoundingClientRect().top - above.getBoundingClientRect().bottom;
    return Math.abs(gap - 8);
  })).toBeLessThanOrEqual(1);
}

test('320px change navigation uses each file header height and adapts to a wider viewport', async ({ page }) => {
  await page.setViewportSize({ width: 320, height: 800 });
  await login(page); await commit(page, 'moondiff-paths', 'Wrapped diff paths');
  const long = file(page, 'a-long-filename');
  const header = long.locator('.workspace-file-header');
  const next = page.getByRole('button', { name: 'Next change', exact: true });
  await next.click();
  expect((await header.boundingBox())!.height).toBeGreaterThan(48);
  await expectChangePosition(long.locator('tr[data-change]'));
  await next.click();
  await expectChangePosition(file(page, 'b.txt').locator('tr[data-change]'));
  await page.setViewportSize({ width: 1440, height: 800 });
  await expect(header).toHaveCSS('height', '48px');
  await page.getByRole('button', { name: 'Previous change', exact: true }).click();
  await expectChangePosition(long.locator('tr[data-change]'));
});

test('390px change navigation clears both paths in a wrapped rename', async ({ page }) => {
  await page.setViewportSize({ width: 390, height: 844 });
  await login(page); await commit(page, 'moondiff-paths', 'Wrapped diff paths');
  const renamed = file(page, 'c-after-renaming');
  const header = renamed.locator('.workspace-file-header');
  await expect(header).toContainText(/c-before-renaming.* → c-after-renaming/);
  expect((await header.boundingBox())!.height).toBeGreaterThan(48);
  const next = page.getByRole('button', { name: 'Next change', exact: true });
  for (const path of ['a-long-filename', 'b.txt']) {
    await next.click();
    await expect(file(page, path).locator('tr[data-change]')).toBeFocused();
  }
  await next.click();
  await expectChangePosition(header);
  await next.click();
  await expectChangePosition(renamed.locator('tr[data-change]'));
});

test('commit workspace preserves defaults, metadata, modes and independent Split scrolling', async ({ page }) => {
  await login(page); await commit(page);
  const toolbar = page.locator('.workspace-toolbar');
  await expect(page.locator('.site-header .structured-toolbar')).toHaveCount(0);
  await expect(toolbar.getByRole('button', { name: 'Token', exact: true })).toHaveAttribute('aria-pressed', 'true');
  await expect(toolbar.getByRole('button', { name: 'Split', exact: true })).toHaveAttribute('aria-pressed', 'true');
  for (const name of ['Ignore comments', 'Ignore tests', 'Wrap lines']) await expect(toolbar.getByLabel(name, { exact: true })).toBeChecked();
  await expect(page.getByLabel('Viewed', { exact: true })).toHaveCount(0);
  await expect(file(page, 'main.mbt').getByText(/Top-level declarations are reordered/)).toBeVisible();
  await expect(file(page, 'main.mbt').locator('.workspace-stats')).toContainText('+');
  await toolbar.getByRole('button', { name: 'AST', exact: true }).click();
  await expect(file(page, 'main.mbt').locator('.structured-file-body')).toHaveAttribute('data-mode', 'ast');
  await capture(page, 'ast-declarations.png');
  await toolbar.getByRole('button', { name: 'Line', exact: true }).click();
  await expect(file(page, 'main.mbt').locator('.structured-file-body')).toHaveAttribute('data-mode', 'line');
  await expect(toolbar.getByLabel('Ignore comments', { exact: true })).toBeDisabled();
  await capture(page, 'commit-workspace.png');
});

for (const expansion of ['Split', 'Unified'] as const) test(`${expansion} context survives remounts and drives file and change navigation`, async ({ page }) => {
  await login(page); await commit(page, 'moondiff-scroll', 'MoonDiff block scrolling');
  const configured = expansion === 'Unified' ? 7 : 3;
  const url = new URL(page.url()); url.searchParams.set('mode', 'line'); url.searchParams.set('context_lines', String(configured));
  await page.goto(url.href);
  await page.getByLabel('Wrap lines', { exact: true }).uncheck();
  const source = file(page, 'grouped.mbt');
  const id = (await source.getAttribute('data-file-id'))!;
  const requests: string[] = [];
  page.on('request', request => {
    const url = new URL(request.url());
    if (url.pathname.endsWith('/diff') && url.searchParams.get('file_id') === id) requests.push(`${url.searchParams.get('mode')}:${url.searchParams.get('context_lines')}`);
  });
  await expect(source.getByRole('button', { name: 'new line 3', exact: true })).toBeVisible();
  await expect(source.getByRole('button', { name: 'new line 15', exact: true })).toHaveCount(0);
  const context = configured + 20;
  await page.getByRole('button', { name: expansion, exact: true }).click();
  await source.locator('.context-gap button').first().click();
  await expect(source.getByRole('button', { name: 'new line 15', exact: true })).toHaveCount(1);
  await expect(source.getByRole('button', { name: 'new line 44', exact: true })).toHaveCount(0);
  const documentId = await source.locator('.structured-file-body').getAttribute('data-document-id');
  const before = requests.length;
  await source.getByRole('button', { name: 'Collapse grouped.mbt', exact: true }).click();
  await expect(source.locator('.structured-file-body')).toHaveCount(0);
  await source.getByRole('button', { name: 'Expand grouped.mbt', exact: true }).click();
  await expect(source.locator('.structured-file-body')).toHaveAttribute('data-document-id', documentId!);
  // A spacer makes viewport eviction independent of the fixture's other files.
  await page.evaluate(() => {
    (document.activeElement as HTMLElement)?.blur();
    const spacer = document.createElement('div'); spacer.id = 'virtualization-spacer'; spacer.style.height = '3000px';
    document.querySelector('.workspace-code')!.append(spacer);
    window.scrollTo(0, document.documentElement.scrollHeight);
  });
  await expect(source.locator('.workspace-file-placeholder')).toHaveCount(1);
  const tree = page.getByRole('navigation', { name: 'Changed files', exact: true });
  await tree.getByRole('link', { name: /grouped\.mbt$/ }).click();
  await expect(source.locator('.structured-file-body')).toHaveAttribute('data-document-id', documentId!);
  await expect(source.getByRole('button', { name: 'new line 1', exact: true })).toBeInViewport({ timeout: 2000 });
  await page.locator('#virtualization-spacer').evaluate(node => node.remove());
  for (const [direction, line] of [['Next', '3'], ['Next', '23'], ['Previous', '3']]) {
    const button = page.getByRole('button', { name: `${direction} change`, exact: true });
    await button.click();
    await expect(button).toBeEnabled({ timeout: 2000 });
    await expect(source.locator('[data-change]:focus [data-source-line]').first()).toHaveAttribute('data-source-line', line);
    await expectBelowHeader(source.locator('[data-change]:focus'));
  }
  expect(requests.length).toBe(before); // Collapse, virtualization and jumps reuse success.
  expect(requests).toContain(`line:${context}`);
  await expect(page.locator('.workspace-notice')).not.toContainText(/Unable|Retry/);
  await page.getByRole('button', { name: 'AST', exact: true }).click();
  await expect(source.locator('.structured-file-body')).toHaveAttribute('data-mode', 'ast');
  expect(requests.at(-1)).toBe(`ast:${configured}`);
  await page.getByRole('button', { name: 'Line', exact: true }).click();
  await expect(source.locator('.structured-file-body')).toHaveAttribute('data-mode', 'line');
  expect(requests.at(-1)).toBe(`line:${configured}`);
  await expect(source.getByRole('button', { name: 'new line 15', exact: true })).toHaveCount(0);
  await page.reload();
  await expect(source.getByRole('button', { name: 'new line 3', exact: true })).toBeVisible();
  await expect(source.getByRole('button', { name: 'new line 15', exact: true })).toHaveCount(0);
  expect(requests.at(-1)).toBe(`line:${configured}`);
});

for (const action of ['retry', 'supersede'] as const) test(`failed context expansion retains readable content during navigation: ${action}`, async ({ page }) => {
  await login(page); await commit(page, 'moondiff-scroll', 'MoonDiff block scrolling');
  await page.getByRole('button', { name: 'Line', exact: true }).click();
  await page.getByLabel('Wrap lines', { exact: true }).uncheck();
  const source = file(page, 'grouped.mbt');
  await expect(source.locator('.structured-file-body')).toHaveAttribute('data-mode', 'line');
  const original = await source.locator('.structured-file-body').getAttribute('data-document-id');
  let fail = true, requests = 0;
  let release!: () => void;
  const held = new Promise<void>(resolve => { release = resolve; });
  await page.route('**/commit/*/diff?*', async route => {
    if (new URL(route.request().url()).searchParams.get('context_lines') !== '23') return route.continue();
    requests++;
    const response = await route.fetch();
    const result = await response.json();
    if (fail) { result.error = 'Context computation failed.'; result.document = null; }
    else await held;
    await route.fulfill({ response, json: result });
  });
  try {
    await source.locator('.context-gap button').first().click();
    await expect(source.getByRole('alert')).toContainText('Context computation failed.');
    await expect(source.locator('.structured-file-body')).toHaveAttribute('data-document-id', original!);
    await expect(source.getByRole('button', { name: 'new line 3', exact: true })).toBeVisible();
    await expect(source.getByRole('button', { name: 'new line 15', exact: true })).toHaveCount(0);
    expect(requests).toBe(1);
    fail = false;
    if (action === 'retry') {
      await source.getByRole('button', { name: 'Retry file', exact: true }).click();
      await expect.poll(() => requests).toBe(2);
    }
    const next = page.getByRole('button', { name: 'Next change', exact: true });
    await next.click();
    await expect(next).toBeDisabled();
    await expect.poll(() => requests).toBe(2);
    if (action === 'supersede') await source.locator('.context-gap button').first().click();
    else release();
    // A newer context must finish navigation without waiting for the held fetch.
    await expect(next).toBeEnabled({ timeout: 2000 });
    await expect(source.getByRole('button', { name: 'new line 15', exact: true })).toHaveCount(1);
    await expect(source.getByRole('alert')).toHaveCount(0);
    await expect(source.locator('[data-change]:focus [data-source-side=new]')).toHaveAttribute('data-source-line', '3');
    expect(requests).toBe(2);
    const current = await source.locator('.structured-file-body').getAttribute('data-document-id');
    release(); await page.unrouteAll({ behavior: 'wait' });
    await expect(source.locator('.structured-file-body')).toHaveAttribute('data-document-id', current!);
  } finally { release(); await page.unrouteAll({ behavior: 'wait' }); }
});

for (const action of ['complete', 'expand while rendering', 'change mode'] as const) test(`context changes during navigation follow the latest document: ${action}`, async ({ page }) => {
  await login(page); await commit(page, 'moondiff-scroll', 'MoonDiff block scrolling');
  await page.getByRole('button', { name: 'Line', exact: true }).click();
  await page.getByLabel('Wrap lines', { exact: true }).uncheck();
  const source = file(page, 'grouped.mbt');
  await expect(source.locator('.structured-file-body')).toHaveAttribute('data-mode', 'line');
  let release!: () => void;
  const held = new Promise<void>(resolve => { release = resolve; });
  let requests = 0;
  await page.route('**/commit/*/diff?*', async route => {
    const url = new URL(route.request().url());
    if (url.searchParams.get('context_lines') !== '23' || url.searchParams.get('mode') !== 'line') return route.continue();
    requests++;
    const response = await route.fetch();
    await held;
    await route.fulfill({ response });
  });
  try {
    const next = page.getByRole('button', { name: 'Next change', exact: true });
    if (action === 'expand while rendering') {
      // Hold the rendered identity behind the cached response so navigation
      // has entered its DOM wait before the context control is used.
      await source.locator('.structured-file-body').evaluate(node => node.removeAttribute('data-document-id'));
      await next.click();
      await expect(next).toBeDisabled();
      await source.locator('.context-gap button').first().click();
    } else {
      // Expand before navigation's cached-request await resumes.
      await source.evaluate(node => {
        [...document.querySelectorAll<HTMLButtonElement>('.structured-change-navigation button')].find(button => button.textContent === 'Next change')!.click();
        node.querySelector<HTMLButtonElement>('.context-gap button')!.click();
      });
    }
    await expect.poll(() => requests).toBe(1);
    await expect(next).toBeDisabled();
    await expect(source.locator('[data-change]:focus')).toHaveCount(0);
    if (action !== 'change mode') {
      release();
      await expect(next).toBeEnabled({ timeout: 2000 });
      await expect(source.getByRole('button', { name: 'new line 15', exact: true })).toHaveCount(1);
      await expect(source.locator('[data-change]:focus [data-source-side=new]')).toHaveAttribute('data-source-line', '3');
      expect(requests).toBe(1);
      return;
    }
    await page.getByRole('button', { name: 'AST', exact: true }).click();
    await expect(next).toBeEnabled({ timeout: 2000 });
    await expect(source.locator('.structured-file-body')).toHaveAttribute('data-mode', 'ast');
    const current = await source.locator('.structured-file-body').getAttribute('data-document-id');
    await expect(source.locator('.structured-context-controls')).toHaveCount(0);
    release();
    await page.unrouteAll({ behavior: 'wait' });
    await expect(source.locator('.structured-file-body')).toHaveAttribute('data-document-id', current!);
    await expect(page.locator('.workspace-notice')).not.toContainText(/Unable|Retry/);
    await expect(source.locator('[data-change]:focus')).toHaveCount(0);
    await next.click();
    await expect(next).toBeEnabled({ timeout: 2000 });
    await expect(source.locator('[data-change]:focus')).toHaveCount(1);
  } finally { release(); await page.unrouteAll({ behavior: 'wait' }); }
});

async function expectFilePosition(page: Page, path: string) {
  const target = file(page, path);
  await expect(target.locator('[data-source-line]').first()).toBeFocused();
  await expect.poll(() => target.evaluate(node => {
    const top = document.querySelector('.workspace-toolbar')!.getBoundingClientRect().bottom + 8;
    return Math.abs(node.getBoundingClientRect().top - top);
  })).toBeLessThanOrEqual(1);
  await expect(page.locator('.workspace-files [aria-current="location"] .workspace-tree-path')).toHaveText([path]);
}

async function holdFile(page: Page, target: Locator, mode: string) {
  const id = await target.getAttribute('data-file-id');
  let release!: () => void;
  const held = new Promise<void>(resolve => { release = resolve; });
  const matches = (url: URL) => url.pathname.endsWith('/diff') && url.searchParams.get('file_id') === id && url.searchParams.get('mode') === mode;
  await page.route(matches, async route => { await held; await route.continue(); });
  return { pending: page.waitForRequest(request => matches(new URL(request.url()))), release };
}

async function expectReadingPosition(page: Page, previous: string) {
  await expect.poll(() => page.evaluate(path => {
    const top = document.querySelector('.workspace-toolbar')!.getBoundingClientRect().bottom + 8;
    const files = [...document.querySelectorAll('.structured-file')];
    const current = files.find(node => node.getBoundingClientRect().bottom > top);
    const reading = current?.querySelector('.workspace-file-path')?.textContent;
    const active = document.querySelectorAll('.workspace-files [aria-current="location"] .workspace-tree-path');
    return reading !== path && active.length === 1 && active[0].textContent === reading;
  }, previous)).toBe(true);
}

for (const input of ['wheel', 'touch', 'wheel with filters open'] as const) test(`directory ${input} scrolling preserves a pending file jump`, async ({ page }) => {
  await login(page); await commit(page, 'moondiff-paged', 'Paged browser changes');
  const path = 'a-170.txt';
  const directory = page.locator('.workspace-files');
  const link = directory.getByRole('link', { name: /a-170\.txt/ });
  const { pending, release } = await holdFile(page, file(page, path), 'lexical');
  try {
    await link.click();
    await pending;
    const scroller = directory.locator('nav');
    const before = await scroller.evaluate(node => node.scrollTop);
    expect(before).toBeGreaterThan(0);
    if (input !== 'touch') {
      const filters = directory.getByRole('button', { name: 'File filters' });
      await filters.click();
      await expect(directory.getByRole('dialog')).toBeVisible();
      await expect(scroller).toHaveJSProperty('scrollTop', before);
      if (input === 'wheel') {
        await filters.click();
        await expect(directory.getByRole('dialog')).toBeHidden();
        await expect(scroller).toHaveJSProperty('scrollTop', before);
      }
    }
    const box = (await link.boundingBox())!;
    const x = box.x + box.width / 2, y = box.y + box.height / 2;
    if (input !== 'touch') {
      await page.mouse.move(x, y);
      await page.mouse.wheel(0, -180);
    } else {
      const session = await page.context().newCDPSession(page);
      await session.send('Input.dispatchTouchEvent', { type: 'touchStart', touchPoints: [{ x, y }] });
      await session.send('Input.dispatchTouchEvent', { type: 'touchMove', touchPoints: [{ x, y: y + 100 }] });
      await session.send('Input.dispatchTouchEvent', { type: 'touchEnd', touchPoints: [] });
    }
    await expect.poll(() => scroller.evaluate(node => node.scrollTop)).toBeLessThan(before);
    release();
    await expectFilePosition(page, path);
  } finally { release(); await page.unrouteAll({ behavior: 'wait' }); }
});

test('scrolling past the directory boundary yields to page scrolling', async ({ page }) => {
  await login(page); await commit(page, 'moondiff-paged', 'Paged browser changes');
  const directory = page.locator('.workspace-files');
  await directory.getByRole('link', { name: /a-170\.txt/ }).click();
  await expectFilePosition(page, 'a-170.txt');
  const scroller = directory.locator('nav');
  await scroller.evaluate(node => { node.scrollTop = node.scrollHeight; });
  await scroller.hover();
  await page.mouse.wheel(0, 390);
  await expectReadingPosition(page, 'a-170.txt');
});

for (const key of ['Tab', 'Shift+Tab']) test(`${key} across files keeps focus visible after layout changes`, async ({ page }) => {
  await page.setViewportSize({ width: 1440, height: 540 });
  await login(page); await commit(page, 'moondiff-paged', 'Paged browser changes');
  const first = file(page, 'a-170.txt'), second = file(page, 'a-171.txt');
  // Keep the adjacent file mounted but outside the viewport in either direction.
  await first.evaluate(node => { node.style.marginBottom = '550px'; });
  const path = key === 'Tab' ? 'a-170.txt' : 'a-171.txt';
  await page.locator('.workspace-files a').filter({ hasText: path }).click();
  await expectFilePosition(page, path);
  const lastLine = first.locator('[data-source-line]').last();
  const collapse = second.locator('.workspace-collapse');
  await expect(lastLine).toBeVisible();
  const [from, to] = key === 'Tab' ? [lastLine, collapse] : [collapse, lastLine];
  await from.evaluate(node => node.focus({ preventScroll: true }));
  await page.keyboard.press(key);
  await expect(to).toBeFocused();
  await expect(to).toBeInViewport({ ratio: 1 });
  await page.setViewportSize({ width: 980, height: 500 });
  await expectReadingPosition(page, path);
  await expect(to).toBeFocused();
  await expect(to).toBeInViewport({ ratio: 1 });
});

test('a file jump after switching to Line waits for the new test file', async ({ page }) => {
  await login(page); await commit(page, 'settings-update', 'Enable settings for !1');
  const target = file(page, 'api_test.mbt');
  const link = page.locator('.workspace-files a').filter({ hasText: 'api_test.mbt' });
  await expect(target.locator('.filtered-file')).toBeVisible();
  const { pending, release } = await holdFile(page, target, 'line');
  try {
    await page.getByRole('button', { name: 'Line', exact: true }).click();
    await link.click();
    await pending;
    await expect(target.locator('.filtered-file')).toBeVisible();
    await expect(link).toBeFocused();
    release();
    await expect(target.locator('.structured-file-body')).toHaveAttribute('data-mode', 'line');
    await expect(target.locator('[data-source-line]').first()).toBeFocused();
    await expect(target.locator('[data-source-line]').first()).toBeInViewport({ ratio: 1 });
    await expect(link).toHaveAttribute('aria-current', 'location');
  } finally { release(); await page.unrouteAll({ behavior: 'wait' }); }
});

test('file navigation holds its position through delayed neighbors and yields to manual scrolling', async ({ page }) => {
  await login(page); await commit(page, 'moondiff-paged', 'Paged browser changes');
  // Test the workspace compensation independently of native scroll anchoring.
  await page.addStyleTag({ content: 'html { overflow-anchor: none }' });
  const before = file(page, 'a-169.txt');
  const id = await before.getAttribute('data-file-id');
  let release!: () => void;
  const held = new Promise<void>(resolve => { release = resolve; });
  await page.route('**/commit/*/diff?*', async route => {
    if (new URL(route.request().url()).searchParams.get('file_id') !== id) return route.continue();
    const response = await route.fetch();
    const result = await response.json();
    const hunk = result.document.sections[0].hunks[0];
    hunk.rows = Array.from({ length: 25 }, () => hunk.rows[0]);
    await held;
    await route.fulfill({ response, json: result });
  });
  try {
    await page.locator('.workspace-files a').filter({ hasText: 'a-170.txt' }).click();
    await expect(before.getByRole('status')).toContainText('Loading');
    await expectFilePosition(page, 'a-170.txt');
    release();
    await expect(before.locator('tr')).toHaveCount(25);
    await expectFilePosition(page, 'a-170.txt');
    await page.mouse.move(900, 600);
    await page.mouse.wheel(0, 390);
    await expectReadingPosition(page, 'a-170.txt');
    await page.setViewportSize({ width: 960, height: 800 });
    await expect(file(page, 'a-170.txt')).not.toBeInViewport();
  } finally { release(); await page.unrouteAll({ behavior: 'wait' }); }
});

test('file navigation honors only the latest click and reopens the same collapsed file', async ({ page }) => {
  await login(page); await commit(page, 'moondiff-paged', 'Paged browser changes');
  const tree = page.locator('.workspace-files a');
  const slow = await file(page, 'a-145.txt').getAttribute('data-file-id');
  let release!: () => void;
  const held = new Promise<void>(resolve => { release = resolve; });
  await page.route('**/commit/*/diff?*', async route => {
    if (new URL(route.request().url()).searchParams.get('file_id') !== slow) return route.continue();
    await held;
    await route.fulfill({ status: 503 });
  });
  try {
    const pending = page.waitForRequest(request => new URL(request.url()).searchParams.get('file_id') === slow);
    await tree.filter({ hasText: 'a-145.txt' }).click();
    await pending;
    await tree.filter({ hasText: 'a-182.txt' }).click();
    await tree.filter({ hasText: 'a-125.txt' }).click();
    await expectFilePosition(page, 'a-125.txt');
    release();
    await page.unrouteAll({ behavior: 'wait' });
    await expectFilePosition(page, 'a-125.txt');
    await expect(page.locator('.workspace-notice')).not.toContainText('Unable');
    const target = file(page, 'a-125.txt');
    for (const link of [tree.filter({ hasText: 'a-125.txt' }), target.locator('.workspace-file-path')]) {
      await target.getByRole('button', { name: 'Collapse a-125.txt' }).click();
      await expect(target.locator('.structured-file-body')).toHaveCount(0);
      await link.click();
      await expectFilePosition(page, 'a-125.txt');
    }
    await page.getByRole('button', { name: 'Next change' }).click();
    await expect(target.locator('[data-change]:focus')).toHaveCount(1);
    await tree.filter({ hasText: 'a-180.txt' }).click();
    await expectFilePosition(page, 'a-180.txt');
    await page.getByRole('button', { name: 'Next change' }).click();
    await expect(file(page, 'a-180.txt').locator('[data-change]:focus')).toHaveCount(1);
  } finally { release(); await page.unrouteAll({ behavior: 'wait' }); }
});

test('file navigation focuses a failed destination and keeps retry available', async ({ page }) => {
  await login(page); await commit(page, 'moondiff-paged', 'Paged browser changes');
  const target = file(page, 'a-150.txt');
  const id = await target.getAttribute('data-file-id');
  await page.route(url => url.pathname.endsWith('/diff') && url.searchParams.get('file_id') === id,
    route => route.fulfill({ status: 503 }), { times: 1 });
  await page.locator('.workspace-files a').filter({ hasText: 'a-150.txt' }).click();
  await expect(target.getByRole('alert')).toBeFocused();
  await expect(target.getByRole('alert')).toBeInViewport({ ratio: 1 });
  await expect(page.locator('.workspace-files [aria-current="location"] .workspace-tree-path')).toHaveText(['a-150.txt']);
  await target.getByRole('button', { name: 'Retry file' }).click();
  await expect(target.locator('[data-source-line]').first()).toBeInViewport();
  await expect(target.getByRole('alert')).toHaveCount(0);
});

test('390px file navigation closes the drawer and aligns the chosen file', async ({ page }) => {
  await page.setViewportSize({ width: 390, height: 844 });
  await login(page); await commit(page, 'moondiff-paged', 'Paged browser changes');
  await page.getByRole('button', { name: 'Files', exact: true }).click();
  await page.locator('.workspace-files a').filter({ hasText: 'a-180.txt' }).click();
  await expect(page.getByRole('dialog', { name: 'File directory' })).toHaveCount(0);
  await expectFilePosition(page, 'a-180.txt');
});

async function blockFileQueue(page: Page, limit = Infinity) {
  await login(page);
  await page.setViewportSize({ width: 1440, height: 1800 });
  const starts: { id: string; release: () => void }[] = [];
  await page.route('**/commit/*/diff?*', async route => {
    const id = new URL(route.request().url()).searchParams.get('file_id');
    if (id) await new Promise<void>(release => {
      starts.push({ id, release });
      if (starts.length > limit) release();
    });
    await route.continue();
  });
  await commit(page, 'moondiff-paged', 'Paged browser changes');
  await expect.poll(() => starts.length).toBe(2);
  await expect(file(page, 'a-102.txt').locator('.structured-file-body')).toBeAttached();
  return starts;
}

for (const destination of ['queued', 'distant']) test(`file jump promotes a ${destination} file into the next available slot`, async ({ page }) => {
  const starts = await blockFileQueue(page);
  const target = file(page, destination === 'queued' ? 'a-102.txt' : 'a-145.txt');
  const id = await target.getAttribute('data-file-id');
  expect(starts.map(start => start.id)).not.toContain(id);
  await page.locator(`#diff-link-${id}`).click();
  await expect(target.locator('.structured-file-body')).toBeAttached();
  expect(starts).toHaveLength(2);
  starts[0].release();
  await expect.poll(() => starts[2]?.id).toBe(id);
  starts[2].release();
  await expect(page.locator(`#diff-file-${id} [data-source-line]`).first()).toBeFocused();
  expect(starts.filter(start => start.id === id)).toHaveLength(1);
});

for (const scenario of ['queued', 'running', 'revisit', 'visible'] as const) test(`cancelling a file jump: ${scenario}`, async ({ page }) => {
  await page.clock.install();
  const starts = await blockFileQueue(page, scenario === 'queued' ? 2 : Infinity);
  await page.clock.pauseAt(new Date(await page.evaluate(() => Date.now() + 1000)));
  const id = scenario === 'visible' ? starts[0].id : await file(page, 'a-145.txt').getAttribute('data-file-id');
  const body = page.locator(`#diff-file-${id} .structured-file-body`);
  const jump = () => page.locator(`#diff-link-${id}`).evaluate(node => (node as HTMLElement).click());
  if (scenario === 'visible') await expect(body).toBeInViewport();
  else await expect(body).toHaveCount(0);
  await jump();
  await expect(body).toBeAttached();
  if (scenario === 'running' || scenario === 'revisit') {
    starts[0].release();
    await expect.poll(() => starts[2]?.id).toBe(id);
  }
  await page.evaluate(() => window.dispatchEvent(new WheelEvent('wheel', { deltaY: 1 })));
  if (scenario !== 'visible') await expect(body).toHaveCount(0);
  if (scenario === 'queued') {
    // Drain all nearby work so a leaked low-priority request would also start.
    starts[0].release();
    starts[1].release();
    await expect(page.locator('.structured-file-body:not([data-ready])')).toHaveCount(0);
    expect(starts.map(start => start.id)).not.toContain(id);
    return;
  }
  await page.clock.fastForward(199);
  if (scenario === 'running') {
    expect(starts).toHaveLength(3);
    await page.clock.fastForward(1);
    await expect.poll(() => starts.length).toBe(4);
    expect(starts[3].id).not.toBe(id);
    return;
  }
  if (scenario === 'revisit') {
    await jump();
    await expect(body).toBeAttached();
  }
  await page.clock.fastForward(2);
  starts[scenario === 'visible' ? 0 : 2].release();
  await expect(body.locator('[data-source-line]').first()).toBeAttached();
  expect(starts.filter(start => start.id === id)).toHaveLength(1);
});

test('scrolling drops stale queued files and reuses requests within the cancellation window', async ({ page }) => {
  await page.clock.install();
  const starts = await blockFileQueue(page);
  await page.clock.pauseAt(new Date(await page.evaluate(() => Date.now() + 1000)));
  const first = page.locator(`#diff-file-${starts[0].id} .structured-file-body`);
  const top = await page.evaluate(() => scrollY);
  // Keep placeholder replacement from shifting the scroll target.
  await page.addStyleTag({ content: '.structured-file { height: 420px }' });
  const middle = file(page, 'a-145.txt');
  await middle.evaluate(node => node.scrollIntoView());
  await expect(first).toHaveCount(0);
  await expect(middle.locator('.structured-file-body')).toBeAttached();
  const skipped = await page.locator('.structured-file:has(.structured-file-body)').evaluateAll(nodes => nodes.map(node => node.id));
  await page.clock.fastForward(199);
  await page.evaluate(y => scrollTo(0, y), top);
  await expect(first).toBeAttached();
  await expect(middle.locator('.structured-file-body')).toHaveCount(0);
  await page.clock.fastForward(201);
  expect(starts).toHaveLength(2);
  starts[0].release();
  await expect(first.locator('[data-source-line]').first()).toBeAttached();
  await expect.poll(() => starts.length).toBe(3);
  expect(skipped).not.toContain(`diff-file-${starts[2].id}`);
  expect(starts.filter(start => start.id === starts[0].id)).toHaveLength(1);
});

test('cancelling change navigation leaves the mounted file subscribed', async ({ page }) => {
  await page.clock.install();
  const starts = await blockFileQueue(page);
  const next = page.getByRole('button', { name: 'Next change', exact: true });
  const shared = starts[0];
  await page.locator(`#diff-link-${shared.id}`).click();
  await expect(next).toBeEnabled();
  await next.click();
  await expect(next).toBeDisabled();
  await page.evaluate(() => window.dispatchEvent(new WheelEvent('wheel', { deltaY: 1 })));
  await expect(next).toBeEnabled();
  await page.clock.fastForward(201);
  shared.release();
  await expect(page.locator(`#diff-file-${shared.id} [data-source-line]`).first()).toBeAttached();
  expect(starts.filter(start => start.id === shared.id)).toHaveLength(1);
});

test('a jump can immediately reclaim an abandoned slot during the cancellation window', async ({ page }) => {
  await page.clock.install();
  const starts = await blockFileQueue(page);
  await page.clock.pauseAt(new Date(await page.evaluate(() => Date.now() + 1000)));
  await file(page, 'a-145.txt').evaluate(node => node.scrollIntoView());
  await expect(page.locator(`#diff-file-${starts[0].id} .structured-file-body`)).toHaveCount(0);
  const id = await file(page, 'a-180.txt').getAttribute('data-file-id');
  await page.locator(`#diff-link-${id}`).evaluate(node => (node as HTMLElement).click());
  await expect.poll(() => starts[2]?.id).toBe(id);
});

test('file timeouts free both slots and queued files get their own deadline', async ({ page }) => {
  await page.clock.install();
  const starts = await blockFileQueue(page);
  await page.clock.fastForward(15000);
  await expect(page.getByText(/File loading timed out/)).toHaveCount(2);
  await expect.poll(() => starts.length).toBe(4);
  starts[2].release();
  await expect(page.locator(`#diff-file-${starts[2].id} [data-source-line]`).first()).toBeAttached();
  const failed = page.locator(`#diff-file-${starts[0].id}`);
  await failed.getByRole('button', { name: 'Retry file' }).click();
  starts[3].release();
  const retry = () => starts.slice(2).find(start => start.id === starts[0].id);
  await expect.poll(retry).toBeDefined();
  retry()!.release();
  await expect(failed.locator('[data-source-line]').first()).toBeAttached();
});

async function expectPanelOrder(page: Page) {
  const links = await page.locator('.workspace-files [id^=diff-link-]').evaluateAll(nodes => nodes.map(node => node.id.slice('diff-link-'.length)));
  const panels = await page.locator('.structured-file').evaluateAll(nodes => nodes.map(node => node.getAttribute('data-file-id')));
  expect(links).toEqual(panels);
}

test('interface and source folders follow the panels across pages and filters', async ({ page }) => {
  await login(page);
  await commit(page, 'moondiff-tree', 'Grouped files');
  const tree = page.getByRole('navigation', { name: 'Changed files', exact: true });
  await expect(tree.getByRole('link')).toHaveCount(103);
  await expect(tree.getByRole('heading')).toHaveText(['Interfaces', 'Other files']);
  await expect(tree.locator('.workspace-tree-path').first()).toHaveText('pkg.generated.mbti');
  await expect(tree.locator('[aria-current=location]')).toHaveCount(1);
  await expectPanelOrder(page);
  await page.getByRole('searchbox', { name: 'Filter files' }).fill('core/');
  await expect(tree.locator('.workspace-tree-path')).toHaveText(['pkg.generated.mbti', 'pkg.generated.mbti', 'calc_rat.mbt', 'compute.mbt']);
  await expectPanelOrder(page);
  await tree.getByRole('link', { name: /calc_rat\.mbt/ }).click();
  await expect(page).toHaveURL(/page=2/);
  await expect(file(page, 'core/calc_rat/calc_rat.mbt').locator('[data-source-line]').first()).toBeFocused();
  await page.getByRole('searchbox', { name: 'Filter files' }).fill('.mbt');
  await expectPanelOrder(page);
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
  await expectPanelOrder(page);
  expect(await page.locator('.structured-file-body').count()).toBeLessThan(15);
  expect(requests).toBeLessThan(15); expect(maximum).toBeLessThanOrEqual(2);
  await page.getByRole('searchbox', { name: 'Filter files' }).fill('wide-2999.txt');
  await page.getByRole('navigation', { name: 'Changed files', exact: true }).getByRole('link', { name: /wide-2999.txt/ }).click();
  await expect(page).toHaveURL(/page=31/);
  await expect(file(page, 'wide-2999.txt').locator('[data-source-line]').first()).toBeInViewport();
  const url = page.url(); await page.reload();
  await expect(file(page, 'wide-2999.txt').locator('[data-source-line]').first()).toBeInViewport();
  await page.getByRole('searchbox', { name: 'Filter files' }).fill('wide-0001.txt');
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
  await page.getByRole('button', { name: /^File filters/ }).click();
  await page.getByLabel('Hide viewed', { exact: true }).check();
  await expect(file(page, 'main.mbt')).toHaveCount(0);
  await page.getByLabel('Hide viewed', { exact: true }).uncheck();
  await page.keyboard.press('Escape');
  // A failed save restores the checked state, so uncheck() would race its
  // post-click assertion against the intentional rollback.
  await page.route('**/merge-requests/*/viewed', route => route.fulfill({ status: 503, body: 'temporary failure' }));
  await file(page, 'main.mbt').getByLabel('Viewed', { exact: true }).click();
  await expect(file(page, 'main.mbt').getByLabel('Viewed', { exact: true })).toBeChecked();
  await expect(file(page, 'main.mbt').getByRole('status')).toContainText('previous state was restored');
  await page.unroute('**/merge-requests/*/viewed');
  await page.route('**/merge-requests/*/viewed', route => route.fulfill({ status: 200, contentType: 'text/html', body: '<h1>Sign in</h1>' }));
  await file(page, 'main.mbt').getByLabel('Viewed', { exact: true }).click();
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

async function draftAnchor(form: Locator) {
  return form.evaluate(node => Object.fromEntries([...new FormData(node as HTMLFormElement)].filter(([key]) =>
    ['document_id', 'file_id', 'hunk_id', 'mode', 'context_lines', 'side', 'start_line', 'end_line'].includes(key))));
}

test('a restored inline draft keeps its source and editor in view until the user navigates', async ({ page }) => {
  await login(page); await createPR(page, 'workspace-review', 'moondiff-review-base');
  const main = file(page, 'main.mbt');
  const source = main.getByRole('button', { name: 'new line 95', exact: true });
  const form = main.locator('[data-inline-form]');
  await source.click();
  await expect(form.locator('.CodeMirror-focused')).toBeVisible();
  await page.keyboard.insertText('Keep this draft on line 95');
  const anchor = await draftAnchor(form);
  await page.reload();
  await expect(form.locator('textarea[name=body]')).toHaveValue('Keep this draft on line 95');
  expect(await draftAnchor(form)).toEqual(anchor);
  await expect(source).toHaveAttribute('aria-pressed', 'true');
  await expect(form.locator('.CodeMirror-focused')).toBeInViewport({ ratio: 1 });
  await expectBelowHeader(source);

  const tree = page.getByRole('navigation', { name: 'Changed files', exact: true });
  await tree.getByRole('link', { name: /other\.txt$/ }).click();
  await expect(file(page, 'other.txt').locator('[data-source-line]').first()).toBeInViewport();
  await tree.getByRole('link', { name: /main\.mbt$/ }).click();
  await expect(main.locator('[data-source-line]').first()).toBeInViewport();
  await expect(form.locator('textarea[name=body]')).toHaveValue('Keep this draft on line 95');
});

test('inline discussions render at source rows and drafts retain identity across mode and context changes', async ({ page }) => {
  test.setTimeout(90000);
  await login(page); await createPR(page, 'workspace-review', 'workspace-review-base');
  await page.getByRole('button', { name: 'Unified', exact: true }).click();
  const main = file(page, 'main.mbt');
  const source = main.getByRole('button', { name: 'new line 95', exact: true });
  await source.click();
  const form = page.locator('[data-inline-form]');
  await expect(form.locator('.CodeMirror')).toBeVisible();
  await form.locator('.CodeMirror').click(); await page.keyboard.insertText('Workspace discussion');
  const anchor = await draftAnchor(form);
  await page.getByRole('button', { name: 'Line', exact: true }).click();
  await expect(main.locator('.structured-file-body')).toHaveAttribute('data-mode', 'line');
  await expect(main.locator('.context-gap')).toHaveCount(0);
  for (const [name, value] of Object.entries(anchor)) await expect(form.locator(`[name=${name}]`)).toHaveValue(String(value));
  await expect(form.locator('textarea[name=body]')).toHaveValue('Workspace discussion');
  await form.getByRole('button', { name: 'Comment', exact: true }).click();
  await expect(page.locator('.structured-discussion-row .mr-comment').filter({ hasText: 'Workspace discussion' })).toBeVisible();
  const thread = page.locator('.structured-discussion-row .mr-discussion').filter({ hasText: 'Workspace discussion' });
  const permalink = await thread.locator('.inline-comment-menu a').first().getAttribute('href');
  const sourceLink = await thread.locator('.discussion-anchor a').getAttribute('href');
  await page.setViewportSize({ width: 1280, height: 720 });
  await page.goto(permalink!);
  await expectBelowHeader(thread.locator('.discussion-comment'));
  await page.goto(sourceLink!);
  await expect(source).toBeFocused();
  await expectBelowHeader(source);
  await thread.locator('.discussion-reply > summary').click();
  await expect(thread.locator('.CodeMirror')).toBeVisible();
  await thread.locator('.CodeMirror').click(); await page.keyboard.insertText('Reply from the diff');
  await thread.getByRole('button', { name: 'Send reply', exact: true }).click();
  await expect(page.locator('.structured-discussion-row .mr-comment').filter({ hasText: 'Reply from the diff' })).toBeVisible();
  await page.getByRole('button', { name: 'Unified', exact: true }).click();
  await expect(page.locator('.structured-discussion-row .mr-comment').filter({ hasText: 'Reply from the diff' })).toBeVisible();
  await thread.evaluate(node => node.scrollIntoView({ block: 'start' }));
  await expectBelowHeader(thread);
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
  const fetched = pagedThread.locator('.discussion-comment').filter({ hasText: 'Cursor reply 50' });
  await expect(fetched).toHaveClass(/inline-comment/);
  await expect(fetched.locator('time')).not.toContainText('UTC');
  const fetchedMenu = fetched.locator('.inline-comment-menu');
  await fetchedMenu.locator('summary').click();
  await expect(fetchedMenu.getByRole('link', { name: 'Link to comment' })).toBeVisible();
  await page.keyboard.press('Escape');
  await expect(fetchedMenu.locator('summary')).toBeFocused();
  await fetchedMenu.locator('summary').click();
  await pagedThread.locator(':scope > summary').click();
  await expect(fetchedMenu).not.toHaveAttribute('open', '');
});

test('390px file drawer closes on Escape and returns focus without horizontal overflow', async ({ page }) => {
  await page.setViewportSize({ width: 390, height: 844 });
  await login(page); await commit(page);
  await expect(page.getByRole('button', { name: 'Unified', exact: true })).toHaveAttribute('aria-pressed', 'true');
  const trigger = page.getByRole('button', { name: 'Files', exact: true });
  await trigger.click();
  await expect(page.getByRole('dialog', { name: 'File directory', exact: true })).toBeVisible();
  await expect(page.getByRole('searchbox', { name: 'Filter files' })).toBeFocused();
  await page.keyboard.press('Shift+Tab');
  await expect(page.locator('.workspace-files a').last()).toBeFocused();
  await page.keyboard.press('Tab');
  await expect(page.getByRole('searchbox', { name: 'Filter files' })).toBeFocused();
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
  await page.getByRole('searchbox', { name: 'Filter files' }).fill('z-old.txt');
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
    await expect(file(page, `a-${i}.txt`).locator('[data-source-line]').first()).toBeInViewport({ timeout: 15000 });
    expect(await page.locator('.structured-file-body').count()).toBeLessThan(10);
  }
  const first = await navigation.getByRole('link', { name: /a-100\.txt$/ }).getAttribute('href');
  const id = new URL(first!).searchParams.get('file_id')!;
  const before = requests.get(id) ?? 0;
  const session = await page.context().newCDPSession(page);
  await session.send('Emulation.setCPUThrottlingRate', { rate: 6 });
  await navigation.getByRole('link', { name: /a-100\.txt$/ }).click();
  await expect.poll(() => requests.get(id) ?? 0).toBeGreaterThan(before);
  await expect(file(page, 'a-100.txt').locator('[data-source-line]').first()).toBeInViewport({ timeout: 15000 });
  await expect(file(page, 'a-100.txt').locator('[data-source-line]').first()).toBeFocused();
  await page.unrouteAll({ behavior: 'wait' });
});

test('unavailable statistics retain navigation and can be retried', async ({ page }) => {
  await login(page); await commit(page, 'settings-update', 'Enable settings for !1');
  const header = page.locator('.commit-stats .workspace-stats');
  const counts = await header.innerText();
  await page.evaluate(() => {
    const host = document.querySelector<HTMLElement>('moonhub-structured-diff')!;
    const manifest = JSON.parse(host.dataset.manifest!);
    manifest.summary.additions = manifest.summary.deletions = null;
    document.querySelector('.commit-stats .workspace-stats')!.textContent = 'Stats unavailable';
    for (const file of manifest.files) { file.stats_status = 'unavailable'; file.additions = null; file.deletions = null; }
    const replacement = document.createElement('moonhub-structured-diff');
    for (const attribute of host.attributes) replacement.setAttribute(attribute.name, attribute.value);
    replacement.dataset.manifest = JSON.stringify(manifest); host.replaceWith(replacement);
  });
  const main = file(page, 'settings.txt');
  await expect(main.locator('.workspace-stats')).toHaveText('Stats unavailable');
  await expect(main.locator('[data-source-line]').first()).toBeVisible();
  const retry = main.getByRole('button', { name: 'Retry statistics', exact: true });
  let fail = true;
  await page.route('**/diff/files?*', route => new URL(route.request().url()).searchParams.get('retry_stats') === 'true' && fail ? route.fulfill({ status: 503, body: 'temporary failure' }) : route.continue());
  await retry.click(); await expect(page.locator('.workspace-notice')).toContainText('Unable to load statistics');
  await expect(main.locator('[data-source-line]').first()).toBeVisible();
  await expect(header).toHaveText('Stats unavailable');
  fail = false; await retry.click();
  await expect(main.locator('.workspace-stats')).toContainText('+2');
  await expect(header).toHaveText(counts);
  await expect(file(page, 'api_test.mbt').locator('.workspace-stats')).toContainText('+1');
  await expect(header.locator('.additions')).toHaveText('+3');
  await expect(header.locator('.deletions')).toHaveText('−2');
  await expect(retry).toHaveCount(0);
});

test('inline cards align with each source side and retain editor, menu and native workflows', async ({ page, browser }) => {
  test.setTimeout(120000);
  await login(page); await createPR(page, 'inline-cards', 'workspace-review-base');
  const base = page.url().split('?')[0];
  const main = file(page, 'main.mbt');
  const form = page.locator('[data-inline-form]');
  for (const side of ['old', 'new']) {
    await main.getByRole('button', { name: `${side} line 3`, exact: true }).click();
    await expect(form.locator('.CodeMirror-focused')).toBeVisible();
    await expect(form.getByRole('button', { name: 'Comment', exact: true })).toBeDisabled();
    await expect(form.locator('.markdown-editor-toolbar .markdown-editor-formats')).toBeVisible();
    await expect(form.locator('.markdown-editor-help')).toHaveText('Paste, drop, or click to add files');
    await capture(page, 'composer-' + side + '.png');
    await page.keyboard.insertText(side === 'old' ? 'Could we keep the original value here?' : 'The new value looks correct. Please document the reason.');
    await form.getByRole('button', { name: 'Comment', exact: true }).click();
    await expect(main.locator('.inline-thread')).toHaveCount(side === 'old' ? 1 : 2);
  }
  for (const side of ['old', 'new']) {
    await main.getByRole('button', { name: `${side} line 3`, exact: true }).click();
    const editor = main.locator('.structured-inline-composer');
    await expect(editor).toBeVisible();
    expect(await editor.evaluate(node => node.closest('tr')!.previousElementSibling!.querySelectorAll('[data-source-line]').length)).toBeGreaterThan(0);
    await form.getByRole('button', { name: 'Discard draft', exact: true }).click();
  }
  const old = main.locator('.structured-annotation.old .inline-thread');
  const updated = main.locator('.structured-annotation.new .inline-thread');
  for (const width of [1440, 390]) for (const layout of ['Split', 'Unified']) {
    await page.setViewportSize({ width, height: width === 390 ? 844 : 1000 });
    await page.getByRole('button', { name: layout, exact: true }).click();
    for (const [side, thread] of [['old', old], ['new', updated]] as const) {
      await expect(thread).toBeVisible();
      const box = await thread.evaluate(node => {
        const cell = node.closest('td')!.getBoundingClientRect();
        let previous = node.closest('tr')!.previousElementSibling;
        while (previous?.classList.contains('structured-discussion-row')) previous = previous.previousElementSibling;
        const sources = previous!.querySelectorAll('.diff-source');
        const split = sources.length === 2 && innerWidth > 800;
        const first = sources[split && node.closest('.structured-annotation.new') ? 1 : 0];
        const last = split ? first : sources[sources.length - 1];
        const colors = (row: Element) => [...row.querySelectorAll(':scope > td')].map(td => getComputedStyle(td).backgroundColor);
        const sourceColors = colors(previous!);
        const expected = split ? sourceColors : sources.length === 2 && node.closest('.structured-annotation.old')
          ? sourceColors.slice(0, 2) : sourceColors.slice(-2);
        return { left: cell.left - first.getBoundingClientRect().left, right: cell.right - last.getBoundingClientRect().right,
          colors: colors(node.closest('tr')!), expected,
          previous: [...previous!.querySelectorAll('[data-source-side]')].map(n => n.getAttribute('aria-label')) };
      });
      expect(box.left).toBe(0);
      expect(box.right).toBe(0);
      expect(box.previous).toContain(`${side} line 3`);
      expect(box.colors).toEqual(box.expected);
      await expect(thread).toHaveCSS('background-color', 'rgb(255, 255, 255)');
      await expect(thread.locator('.discussion-anchor')).toBeHidden();
      await expect(thread.locator('.avatar')).toHaveText('A');
      await expect(thread.locator('time')).toHaveAttribute('data-relative-time', '');
    }
    expect(await page.evaluate(() => document.documentElement.scrollWidth)).toBeLessThanOrEqual(width);
    await old.evaluate(node => window.scrollBy(0, node.getBoundingClientRect().top - (innerWidth > 800 ? 360 : 480)));
    if (width === 1440 && layout === 'Split') await capture(page, 'split-inline-discussions.png');
    if (width === 390 && layout === 'Split') await capture(page, 'mobile-split-discussion.png');
    if (width === 390 && layout === 'Unified') await capture(page, 'mobile-inline-discussion.png');
  }
  await page.setViewportSize({ width: 1440, height: 1000 });
  await page.getByRole('button', { name: 'Split', exact: true }).click();
  await updated.locator('.discussion-reply > summary').click();
  await expect(updated.locator('.CodeMirror-focused')).toBeVisible();
  const reply = updated.locator('.discussion-reply');
  const draft = '**Documented** with a regression case.\n\n`' + 'long_identifier_'.repeat(18) + '`';
  await page.keyboard.insertText(draft);
  await reply.getByRole('button', { name: 'Preview', exact: true }).click();
  await expect(reply.locator('.markdown-editor-preview strong')).toHaveText('Documented');
  await reply.getByRole('button', { name: 'Cancel', exact: true }).click();
  await expect(reply.locator('summary')).toBeFocused();
  await reply.locator('summary').click();
  await expect(reply.locator('textarea[name=body]')).toHaveValue(draft);
  await expect(reply.locator('.CodeMirror-focused')).toBeVisible();
  await reply.locator('input[type=file]').setInputFiles({ name: 'review.txt', mimeType: 'text/plain', buffer: Buffer.from('Supporting review notes') });
  await expect(reply.locator('textarea[name=body]')).toHaveValue(/\[review.txt\]\(\/alice\/demo\/attachments\//);
  const saved = await reply.locator('textarea[name=body]').inputValue();
  await reply.getByRole('button', { name: 'Cancel', exact: true }).click();
  await page.reload();
  await expect(reply.locator('textarea[name=body]')).toHaveValue(saved);
  await expect(reply.locator('.CodeMirror')).toBeVisible();
  await page.setViewportSize({ width: 1440, height: 1200 });
  await updated.evaluate(node => {
    const top = document.querySelector('.workspace-toolbar')!.getBoundingClientRect().bottom + 70;
    window.scrollBy(0, node.getBoundingClientRect().top - top);
  });
  await capture(page, 'expanded-inline-reply.png');
  await page.setViewportSize({ width: 1440, height: 1000 });
  await reply.getByRole('button', { name: 'Send reply', exact: true }).click();
  await expect(updated.locator('.discussion-replies .mr-comment')).toContainText('Documented');
  // Replies share the root's left edge, including wide Markdown content.
  const positions = await updated.locator('.discussion-comment').evaluateAll(nodes => nodes.map(n => n.getBoundingClientRect().left));
  expect(positions[0]).toBe(positions[1]);
  for (const width of [390, 1440]) {
    await page.setViewportSize({ width, height: 1000 });
    expect(await page.evaluate(() => document.documentElement.scrollWidth)).toBeLessThanOrEqual(width);
  }
  const menu = updated.locator('.discussion-replies .inline-comment-menu');
  const trigger = menu.locator('summary');
  await trigger.focus(); await page.keyboard.press('Enter');
  await expect(menu).toHaveAttribute('open', '');
  await page.keyboard.press('Tab');
  await expect(menu.getByRole('link', { name: 'Link to comment' })).toBeFocused();
  await page.keyboard.press('Escape');
  await expect(trigger).toBeFocused(); await expect(menu).not.toHaveAttribute('open', '');
  await trigger.click();
  await menu.getByRole('button', { name: 'Delete comment', exact: true }).click();
  await expect(updated.locator('.discussion-replies')).toContainText('Comment deleted.');
  await updated.locator('.discussion-replies .inline-comment-menu > summary').click();
  await updated.getByRole('button', { name: 'Restore comment', exact: true }).click();
  await expect(updated.locator('.discussion-replies')).toContainText('Documented');
  await updated.getByRole('button', { name: 'Resolve comment', exact: true }).click();
  await expect(updated.locator('.discussion-state')).toHaveText('Resolved');
  if (await updated.evaluate(node => node.hasAttribute('open'))) await updated.locator(':scope > summary').click();
  await expect(updated.locator(':scope > summary')).toContainText('Comment on line R3');
  await expect(updated.locator('.discussion-content')).toBeHidden();
  await updated.scrollIntoViewIfNeeded();
  await capture(page, 'resolved.png');
  await updated.locator(':scope > summary').click();
  await updated.getByRole('button', { name: 'Reopen comment', exact: true }).click();
  await expect(updated.getByRole('button', { name: 'Resolve comment', exact: true })).toBeVisible();
  // A rejected reply must retain the inline variant and the submitted body.
  await reply.locator('summary').click();
  await expect(reply.locator('.CodeMirror-focused')).toBeVisible();
  await page.keyboard.insertText('Keep this reply [missing](/alice/demo/attachments/missing)');
  await reply.getByRole('button', { name: 'Send reply', exact: true }).click();
  await expect(reply.locator('textarea[name=body]')).toHaveValue('Keep this reply [missing](/alice/demo/attachments/missing)');
  await expect(updated).toBeVisible();
  await expect(reply.getByRole('button', { name: 'Cancel', exact: true })).toBeVisible();
  // Native forms and menus stay usable without JavaScript.
  const context = await browser.newContext({ javaScriptEnabled: false, storageState: await page.context().storageState() });
  const native = await context.newPage(); await native.goto(page.url());
  const nativeThread = native.locator(`#${await updated.getAttribute('id')}`);
  await expect(nativeThread.locator('.discussion-anchor')).toBeVisible();
  await expect(nativeThread.locator('.anchor-context')).toBeVisible();
  await nativeThread.locator('.discussion-reply > summary').click();
  await nativeThread.locator('textarea[name=body]').fill('Native reply');
  await nativeThread.getByRole('button', { name: 'Send reply', exact: true }).click();
  await expect(native.locator('.inline-thread')).toContainText(['Native reply']);
  await context.close();
  // The rejected reply stays protected on this page. Use a fresh page for the
  // independent Files changed composer scenario so its navigation is not
  // blocked by that intentionally retained draft.
  const filesContext = await browser.newContext({ storageState: await page.context().storageState() });
  const filesPage = await filesContext.newPage();
  await filesPage.goto(base + '?tab=changes');
  const filesMain = file(filesPage, 'main.mbt');
  await filesPage.getByRole('button', { name: 'old line 4', exact: true }).click();
  const filesForm = filesPage.locator('[data-inline-form]');
  await expect(filesForm.locator('.CodeMirror-focused')).toBeVisible();
  await filesPage.keyboard.insertText('Should this value change as well?');
  await filesPage.locator('.structured-inline-composer').evaluate(node => node.scrollIntoView({ block: 'center' }));
  await capture(filesPage, 'new-inline-comment.png');
  await filesPage.getByRole('button', { name: 'Unified', exact: true }).click();
  for (const width of [1440, 390]) {
    await filesPage.setViewportSize({ width, height: 1000 });
    await filesPage.locator('.structured-inline-composer').evaluate(node => {
      const toolbar = document.querySelector('.workspace-toolbar')!;
      window.scrollBy(0, node.getBoundingClientRect().top - toolbar.getBoundingClientRect().bottom - 90);
    });
    expect(await filesPage.evaluate(() => document.documentElement.scrollWidth)).toBeLessThanOrEqual(width);
    await capture(filesPage, 'composer-unified-' + width + '.png');
  }
  await filesPage.setViewportSize({ width: 1440, height: 1000 });
  await filesForm.getByRole('button', { name: 'Discard draft', exact: true }).click();
  await filesPage.goto(base + '?tab=discussion');
  await expect(filesPage.locator('.inline-thread, .inline-comment')).toHaveCount(0);
  const timeline = filesPage.locator('.pr-conversation-timeline');
  await expect(timeline).toContainText('Comment on line R3');
  await timeline.evaluate(node => window.scrollBy(0, node.getBoundingClientRect().top - 120));
  await capture(filesPage, 'timeline-code.png');
  await filesPage.getByRole('link', { name: /^Files changed(?: \d+)?$/ }).click();
  // Filtered code keeps the saved path and context visible outside the table.
  await filesPage.route('**/merge-requests/*/diff?*', async route => {
    const response = await route.fetch();
    const result = await response.json();
    if (result.file?.new_path === 'main.mbt') for (const section of result.document.sections) for (const hunk of section.hunks) hunk.rows = hunk.rows.filter((row: { old?: { number: number }; new?: { number: number } }) => row.old?.number !== 3 && row.new?.number !== 3);
    await route.fulfill({ json: result });
  });
  await filesPage.getByRole('button', { name: 'Line', exact: true }).click();
  const detached = filesMain.locator('.structured-detached-thread');
  await expect(detached).toHaveCount(2);
  for (const thread of await detached.all()) {
    await expect(thread.locator('.discussion-anchor')).toBeVisible();
    await expect(thread.locator('.anchor-context')).toBeVisible();
  }
  await filesPage.unrouteAll({ behavior: 'wait' });
  await filesContext.close();
});

test('commit card preserves messages, links and local context on desktop and mobile', async ({ page, context }) => {
  test.setTimeout(60000);
  await login(page);
  await context.grantPermissions(['clipboard-read', 'clipboard-write']);
  for (const [branch, subject, parents] of [
    ['base', 'Initialize settings', 0], ['merge', 'Merge settings updates', 2], ['update', 'Enable settings for !1', 1],
  ] as const) {
    await commit(page, 'settings-' + branch, subject);
    const sha = new URL(page.url()).pathname.split('/').pop()!;
    const card = page.locator('.commit-detail');
    await expect(card.locator('h1')).toHaveText('Commit ' + sha.slice(0, 7));
    await expect(card.locator('a[href*="/commit/"]')).toHaveCount(parents);
    await expect(card.getByText('Browse files')).toHaveAttribute('href', '/alice/demo/tree/' + sha);
    await card.getByRole('button', { name: 'Copy full SHA' }).click();
    await expect.poll(() => page.evaluate(() => navigator.clipboard.readText())).toBe(sha);
    await expect(card.locator('.commit-stats')).toContainText('2 files changed');
    if (branch === 'update') {
      await expect(card.locator('.commit-text a')).toHaveText(['!1', '#2']);
      expect(await card.locator('.commit-text').textContent()).toContain('\n\n  Keep defaults');
      await page.reload();
      await expect(card.locator('.commit-text')).toContainText(subject);
    }
    await expect(page.locator('.filtered-file')).toHaveCount(1);
    await expect(file(page, 'api_test.mbt').locator('.context-gap')).toHaveCount(0);
    for (const width of [1440, 390]) {
      await page.setViewportSize({ width, height: 1000 });
      await page.getByRole('button', { name: width === 390 ? 'Unified' : 'Split', exact: true }).click();
      await page.evaluate(() => window.scrollTo(0, 0));
      expect(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth)).toBe(true);
      await capture(page, branch + '-' + width + '.png');
    }
  }
  const source = file(page, 'settings.txt');
  const line = (n: number) => source.getByRole('button', { name: 'new line ' + n, exact: true });
  await source.getByRole('button', { name: 'Expand file down from line 16' }).press('Enter');
  await expect(line(36)).toBeVisible();
  await expect(line(37)).toHaveCount(0);
  await expect(line(9)).toHaveCount(0);
  await page.getByRole('button', { name: 'Split', exact: true }).click();
  await source.getByRole('button', { name: 'Expand file up from line 86' }).click();
  await expect(line(66)).toBeVisible();
  await expect(line(36)).toBeVisible();
  await expect(line(65)).toHaveCount(0);
  await expect(line(93)).toHaveCount(0);
  await page.setViewportSize({ width: 1440, height: 1000 });
  await source.locator('.context-gap').nth(1).evaluate(node => node.scrollIntoView({ block: 'center' }));
  await capture(page, 'gap-expanded.png');
});

test('scrolling up across virtualized tall files preserves position across cache hit and delayed reload', async ({ page }) => {
  test.setTimeout(90000);
  await page.setViewportSize({ width: 871, height: 918 });
  await login(page);
  const makeRows = (count: number, label: string) => Array.from({ length: count }, (_, i) => ({
    kind: i % 5 === 0 ? 'change' : 'context',
    old: { number: i + 1, segments: [{ kind: i % 5 === 0 ? 'changed' : 'unchanged', text: `${label} old ${i + 1}` }] },
    new: { number: i + 1, segments: [{ kind: i % 5 === 0 ? 'changed' : 'unchanged', text: `${label} new ${i + 1}` }] },
  }));
  let shortenSecond = false;
  let holdIds = new Set<string>();
  const heldResolvers: (() => void)[] = [];
  const pendingHeld = new Set<string>();
  const diffRequests = new Map<string, number>();
  await page.route('**/commit/*/diff?*', async route => {
    const id = new URL(route.request().url()).searchParams.get('file_id');
    if (!id) return route.continue();
    diffRequests.set(id, (diffRequests.get(id) ?? 0) + 1);
    const response = await route.fetch();
    const result = await response.json();
    const path = result.file?.new_path || result.file?.old_path || '';
    if (result.document) {
      if (path === 'grouped.mbt') {
        result.document.sections = [{ id: 's0', kind: 'declaration', old_context: 'fn first()', new_context: 'fn first()', fallbacks: [], hunks: [{ id: 'h0', rows: makeRows(62, 'first') }] }];
      } else if (path === 'groups.txt') {
        result.document.sections = [{ id: 's1', kind: 'declaration', old_context: 'fn second()', new_context: 'fn second()', fallbacks: [], hunks: [{ id: 'h1', rows: makeRows(shortenSecond ? 4 : 34, 'second') }] }];
      } else if (path === 'new-only.txt') {
        result.file.status = 'M';
        result.document.sections = [{ id: 's2', kind: 'declaration', old_context: 'fn third()', new_context: 'fn third()', fallbacks: [], hunks: [{ id: 'h2', rows: makeRows(66, 'third') }] }];
      } else if (path === 'old-only.txt' || path === 'short.txt') {
        result.document.ignore_reason = 'TestFile';
        result.document.sections = [];
      }
    }
    if (holdIds.has(id)) {
      pendingHeld.add(id);
      await new Promise<void>(resolve => { heldResolvers.push(resolve); });
    }
    await route.fulfill({ json: result });
  });
  try {
    await commit(page, 'moondiff-scroll', 'MoonDiff block scrolling');
    await page.getByLabel('Wrap lines', { exact: true }).check();
    const first = file(page, 'grouped.mbt');
    const second = file(page, 'groups.txt');
    const third = file(page, 'new-only.txt');
    const following = file(page, 'old-only.txt');
    const tail = file(page, 'short.txt');
    const firstId = (await first.getAttribute('data-file-id'))!;
    const secondId = (await second.getAttribute('data-file-id'))!;
    const thirdId = (await third.getAttribute('data-file-id'))!;
    const followingId = (await following.getAttribute('data-file-id'))!;

    await expect(first.locator('.structured-file-body[data-ready]')).toHaveCount(1);
    const firstRenderedHeight = (await first.boundingBox())!.height;
    expect(firstRenderedHeight).toBeGreaterThan(1000);

    // Scroll down progressively through the code so every file renders, caches,
    // and records its height before the leading files evict to placeholders.
    await second.locator('.workspace-file-header').scrollIntoViewIfNeeded();
    await expect(second.locator('.structured-file-body[data-ready]')).toHaveCount(1);
    const secondRenderedHeight = (await second.boundingBox())!.height;
    expect(secondRenderedHeight).toBeGreaterThan(700);

    await third.locator('.workspace-file-header').scrollIntoViewIfNeeded();
    await expect(third.locator('.structured-file-body[data-ready]')).toHaveCount(1);
    await page.evaluate(() => window.scrollTo(0, document.documentElement.scrollHeight));
    await expect(following.locator('.filtered-file')).toBeVisible();
    await expect(tail.locator('.filtered-file')).toBeVisible();
    await expect(first.locator('.workspace-file-placeholder')).toHaveCount(1);
    await expect(second.locator('.workspace-file-placeholder')).toHaveCount(1);

    // Placeholders must preserve exact rendered height including declaration margins.
    expect(Math.abs((await first.boundingBox())!.height - firstRenderedHeight)).toBeLessThanOrEqual(1);
    expect(Math.abs((await second.boundingBox())!.height - secondRenderedHeight)).toBeLessThanOrEqual(1);

    const startSampler = async () => page.evaluate(([id0, id1, idFollow]) => {
      const w = window as unknown as { __scrollSamples?: Array<{ y: number; h0: number; h1: number; followTop: number }>; __stopSampler?: () => void };
      w.__stopSampler?.();
      const samples: Array<{ y: number; h0: number; h1: number; followTop: number }> = [];
      w.__scrollSamples = samples;
      let active = true;
      const tick = () => {
        if (!active) return;
        const a0 = document.getElementById(`diff-file-${id0}`);
        const a1 = document.getElementById(`diff-file-${id1}`);
        const af = document.getElementById(`diff-file-${idFollow}`);
        samples.push({
          y: window.scrollY,
          h0: a0 ? a0.getBoundingClientRect().height : 0,
          h1: a1 ? a1.getBoundingClientRect().height : 0,
          followTop: af ? af.getBoundingClientRect().top : 0,
        });
        requestAnimationFrame(tick);
      };
      requestAnimationFrame(tick);
      w.__stopSampler = () => { active = false; };
    }, [firstId, secondId, (await following.getAttribute('data-file-id'))!]);
    const stopSampler = async () => page.evaluate(() => {
      const w = window as unknown as { __scrollSamples?: Array<{ y: number; h0: number; h1: number; followTop: number }>; __stopSampler?: () => void };
      w.__stopSampler?.();
      return w.__scrollSamples ?? [];
    });

    // 1) Cache hit: scroll up 1,175 CSS px in one wheel gesture over the code.
    const cacheBeforeY = await page.evaluate(() => window.scrollY);
    const cacheBeforeFollowTop = (await following.boundingBox())!.y;
    const req0Before = diffRequests.get(firstId) ?? 0;
    const req1Before = diffRequests.get(secondId) ?? 0;
    await startSampler();
    const codeBox = (await page.locator('.workspace-code').boundingBox())!;
    await page.mouse.move(codeBox.x + codeBox.width / 2, 450);
    await page.mouse.wheel(0, -1175);
    await expect(first.locator('.structured-file-body[data-ready]')).toHaveCount(1);
    await expect(second.locator('.structured-file-body[data-ready]')).toHaveCount(1);
    await page.waitForTimeout(200);
    const cacheSamples = await stopSampler();
    const cacheAfterY = await page.evaluate(() => window.scrollY);
    const cacheAfterFollowTop = (await following.boundingBox())!.y;

    expect(diffRequests.get(firstId) ?? 0).toBe(req0Before);
    expect(diffRequests.get(secondId) ?? 0).toBe(req1Before);
    expect(cacheSamples.length).toBeGreaterThan(0);
    expect(Math.min(...cacheSamples.map(s => s.h0))).toBeGreaterThan(firstRenderedHeight - 2);
    expect(Math.min(...cacheSamples.map(s => s.h1))).toBeGreaterThan(secondRenderedHeight - 2);
    expect(Math.abs((cacheBeforeY - cacheAfterY) - 1175)).toBeLessThanOrEqual(4);
    expect(Math.abs((cacheAfterFollowTop - cacheBeforeFollowTop) - 1175)).toBeLessThanOrEqual(4);

    // 2) Delayed reload (cache miss) with a genuinely shorter result for file 2.
    await page.evaluate(() => window.scrollTo(0, document.documentElement.scrollHeight));
    await expect(first.locator('.workspace-file-placeholder')).toHaveCount(1);
    await expect(second.locator('.workspace-file-placeholder')).toHaveCount(1);
    // Toggling Ignore comments creates a fresh Loader (empty cache) while the
    // evicted leading files keep their measured heights as placeholders.
    const thirdReqsBefore = diffRequests.get(thirdId) ?? 0;
    const followingReqsBefore = diffRequests.get(followingId) ?? 0;
    shortenSecond = true;
    holdIds = new Set([firstId, secondId]);
    await page.getByLabel('Ignore comments', { exact: true }).uncheck();
    await expect.poll(() => (diffRequests.get(thirdId) ?? 0) > thirdReqsBefore && (diffRequests.get(followingId) ?? 0) > followingReqsBefore).toBe(true);
    await expect(third.locator('.structured-file-body[data-ready]')).toHaveCount(1);
    await expect(following.locator('.structured-file-body[data-ready]')).toHaveCount(1);
    await expect(tail.locator('.structured-file-body[data-ready]')).toHaveCount(1);
    await page.evaluate(() => window.scrollTo(0, document.documentElement.scrollHeight));
    await expect(first.locator('.workspace-file-placeholder')).toHaveCount(1);
    await expect(second.locator('.workspace-file-placeholder')).toHaveCount(1);

    const missBeforeY = await page.evaluate(() => window.scrollY);
    const missBeforeFollowTop = (await following.boundingBox())!.y;
    await startSampler();
    await page.mouse.move(codeBox.x + codeBox.width / 2, 450);
    await page.mouse.wheel(0, -1175);
    await expect.poll(() => pendingHeld.has(firstId) && pendingHeld.has(secondId)).toBe(true);
    await expect(first.locator('.structured-file-body:not([data-ready])')).toHaveCount(1);
    await expect(second.locator('.structured-file-body:not([data-ready])')).toHaveCount(1);
    await page.waitForTimeout(150);
    const loadingSamples = await stopSampler();

    // While loading, both articles hold their measured tall heights and scroll stays up.
    const loadingY = await page.evaluate(() => window.scrollY);
    const loadingFollowTop = (await following.boundingBox())!.y;
    expect(loadingSamples.length).toBeGreaterThan(0);
    expect(Math.min(...loadingSamples.map(s => s.h0))).toBeGreaterThan(firstRenderedHeight - 2);
    expect(Math.min(...loadingSamples.map(s => s.h1))).toBeGreaterThan(secondRenderedHeight - 2);
    expect(Math.abs((missBeforeY - loadingY) - 1175)).toBeLessThanOrEqual(4);
    expect(Math.abs((loadingFollowTop - missBeforeFollowTop) - 1175)).toBeLessThanOrEqual(4);

    // Release delayed responses: file 1 keeps tall height, file 2 shrinks to 4 rows.
    await startSampler();
    holdIds.clear();
    while (heldResolvers.length) heldResolvers.pop()!();
    await expect(first.locator('.structured-file-body[data-ready]')).toHaveCount(1);
    await expect(second.locator('.structured-file-body[data-ready]')).toHaveCount(1);
    await page.waitForTimeout(150);
    const settledSamples = await stopSampler();

    const settledFirstHeight = (await first.boundingBox())!.height;
    const settledSecondHeight = (await second.boundingBox())!.height;
    const settledY = await page.evaluate(() => window.scrollY);
    const settledFollowTop = (await following.boundingBox())!.y;
    expect(settledSamples.length).toBeGreaterThan(0);
    expect(Math.min(...settledSamples.map(s => s.h0))).toBeGreaterThan(firstRenderedHeight - 2);
    expect(Math.abs(settledFirstHeight - firstRenderedHeight)).toBeLessThanOrEqual(2);
    expect(settledSecondHeight).toBeLessThan(secondRenderedHeight / 2);
    expect(settledY).toBeLessThan(missBeforeY - 400);
    expect(settledFollowTop).toBeGreaterThan(missBeforeFollowTop + 400);

    // Re-evicting the shorter file must save its new settled height, not the old tall one.
    await page.evaluate(() => window.scrollTo(0, document.documentElement.scrollHeight));
    await expect(second.locator('.workspace-file-placeholder')).toHaveCount(1);
    expect(Math.abs((await second.boundingBox())!.height - settledSecondHeight)).toBeLessThanOrEqual(1);
  } finally {
    holdIds.clear();
    while (heldResolvers.length) heldResolvers.pop()!();
    await page.unrouteAll({ behavior: 'wait' });
  }
});

test('inline CI annotations can be toggled globally, per file, with keyboard shortcut a, and persist across reload', async ({ page }) => {
  await login(page);
  await commit(page, 'moondiff-paths', 'Wrapped diff paths');
  const diffUrl = page.url();

  // Without file annotations, neither the global toolbar nor file menus render the toggle.
  const toolbar = page.locator('.workspace-toolbar');
  await expect(toolbar.getByLabel('Show annotations', { exact: true })).toHaveCount(0);
  const firstMenu = file(page, 'a-long-filename').locator('.workspace-file-menu');
  await firstMenu.locator('summary').click();
  await expect(firstMenu.getByLabel('Show annotations', { exact: true })).toHaveCount(0);
  await firstMenu.locator('summary').click();

  const annotations = [
    {
      workflow: 'MoonBit CI',
      run_number: 1,
      job_id: 10,
      job_name: 'MoonBit Check',
      job_state: 'failed',
      step_id: 'check',
      severity: 'error',
      title: 'MoonBit Error [4014]',
      message: 'Type mismatch in long filename',
      file: 'a-long-filename-that-wraps-across-several-lines-in-the-mobile-diff-workspace.txt',
      line: 4,
      end_line: 4,
      column: 1,
      end_column: 10,
    },
    {
      workflow: 'MoonBit CI',
      run_number: 1,
      job_id: 10,
      job_name: 'MoonBit Check',
      job_state: 'failed',
      step_id: 'check',
      severity: 'warning',
      title: 'Inline warning',
      message: 'Check line 4 in b.txt',
      file: 'b.txt',
      line: 4,
      end_line: 4,
      column: 1,
      end_column: 5,
    },
    {
      workflow: 'MoonBit CI',
      run_number: 1,
      job_id: 10,
      job_name: 'MoonBit Check',
      job_state: 'failed',
      step_id: 'check',
      severity: 'warning',
      title: 'File-level warning',
      message: 'General diagnostic for b.txt',
      file: 'b.txt',
      line: 0,
      end_line: 0,
      column: 0,
      end_column: 0,
    },
    {
      workflow: 'MoonBit CI',
      run_number: 1,
      job_id: 10,
      job_name: 'MoonBit Check',
      job_state: 'failed',
      step_id: 'check',
      severity: 'notice',
      title: 'Summary',
      message: 'Repo-level notice',
      file: '',
      line: 0,
      end_line: 0,
      column: 0,
      end_column: 0,
    },
  ];
  const rawJson = JSON.stringify(annotations);
  const encodedHtmlAttr = rawJson.replaceAll('&', '&amp;').replaceAll('"', '&quot;');
  const encodedBootstrapVal = JSON.stringify(rawJson)
    .replaceAll('<', '\\u003c')
    .replaceAll('>', '\\u003e')
    .replaceAll('&', '\\u0026');

  await page.route(url => url.href === diffUrl, async route => {
    if (route.request().resourceType() !== 'document') {
      await route.continue();
      return;
    }
    const response = await route.fetch();
    const html = await response.text();
    const patched = html
      .replaceAll('data-ci-annotations="[]"', `data-ci-annotations="${encodedHtmlAttr}"`)
      .replaceAll('["data-ci-annotations","[]"]', `["data-ci-annotations",${encodedBootstrapVal}]`);
    expect(patched).not.toBe(html);
    await route.fulfill({ response, body: patched });
  });

  try {
    await page.goto(diffUrl);
    await expect(toolbar).toBeVisible();

    const longFile = file(page, 'a-long-filename');
    const bFile = file(page, 'b.txt');
    const globalToggle = toolbar.getByLabel('Show annotations', { exact: true });
    await expect(globalToggle).toBeVisible();
    await expect(globalToggle).toBeChecked();

    await expect(longFile.locator('.structured-ci-annotation')).toHaveCount(1);
    await expect(longFile.locator('.structured-ci-annotation')).toContainText('Type mismatch in long filename');
    await expect(bFile.locator('.structured-ci-annotation')).toHaveCount(2);
    await expect(bFile.locator('.structured-ci-file-diagnostics')).toContainText('General diagnostic for b.txt');
    await expect(page.locator('.workspace-files .workspace-ci-badge')).toHaveCount(2);

    // 1. Global toolbar toggle hides all inline & file-level annotations and persists across reload.
    await globalToggle.uncheck();
    await expect(globalToggle).not.toBeChecked();
    await expect(longFile.locator('.structured-ci-annotation')).toHaveCount(0);
    await expect(bFile.locator('.structured-ci-annotation')).toHaveCount(0);
    await expect(bFile.locator('.structured-ci-file-diagnostics')).toHaveCount(0);
    await expect(page.locator('.workspace-files .workspace-ci-badge')).toHaveCount(2);
    expect(await page.evaluate(() => localStorage.getItem('moonhub.diff.annotations'))).toBe('hidden');

    await page.reload();
    await expect(globalToggle).toBeVisible();
    await expect(globalToggle).not.toBeChecked();
    await expect(longFile.locator('.structured-ci-annotation')).toHaveCount(0);
    await expect(bFile.locator('.structured-ci-annotation')).toHaveCount(0);

    // 2. Typing "a" in an input must not trigger the shortcut; pressing "a" outside inputs toggles annotations.
    const filterInput = page.getByRole('searchbox', { name: 'Filter files', exact: true });
    await filterInput.click();
    await page.keyboard.type('a');
    await expect(filterInput).toHaveValue('a');
    await expect(globalToggle).not.toBeChecked();
    await filterInput.fill('');
    await filterInput.blur();

    await page.keyboard.press('a');
    await expect(globalToggle).toBeChecked();
    await expect(longFile.locator('.structured-ci-annotation')).toHaveCount(1);
    await expect(bFile.locator('.structured-ci-annotation')).toHaveCount(2);
    expect(await page.evaluate(() => localStorage.getItem('moonhub.diff.annotations'))).toBe('shown');

    // 3. Per-file menu toggles only that file and puts the global checkbox into indeterminate state.
    const longMenu = longFile.locator('.workspace-file-menu');
    await longMenu.locator('summary').click();
    const longToggle = longMenu.getByLabel('Show annotations', { exact: true });
    await expect(longToggle).toBeChecked();
    await longToggle.uncheck();
    await expect(longFile.locator('.structured-ci-annotation')).toHaveCount(0);
    await expect(bFile.locator('.structured-ci-annotation')).toHaveCount(2);
    await expect.poll(() => globalToggle.evaluate(el => (el as HTMLInputElement).indeterminate)).toBe(true);
    await longMenu.locator('summary').click();

    // 4. Clicking the global checkbox restores all annotations and clears indeterminate state.
    await globalToggle.click();
    await expect(globalToggle).toBeChecked();
    await expect.poll(() => globalToggle.evaluate(el => (el as HTMLInputElement).indeterminate)).toBe(false);
    await expect(longFile.locator('.structured-ci-annotation')).toHaveCount(1);
    await expect(bFile.locator('.structured-ci-annotation')).toHaveCount(2);

    // 5. Toggling via "a" works in Unified mode too.
    await toolbar.getByRole('button', { name: 'Unified', exact: true }).click();
    await page.keyboard.press('a');
    await expect(globalToggle).not.toBeChecked();
    await expect(longFile.locator('.structured-ci-annotation')).toHaveCount(0);
    await expect(bFile.locator('.structured-ci-annotation')).toHaveCount(0);
  } finally {
    await page.unrouteAll({ behavior: 'wait' });
  }
});
