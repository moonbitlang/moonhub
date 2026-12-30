import { expect, test, type Page } from '@playwright/test';

const repo = '/alice/public';
const branch = 'file-history';
const guide = '说明 [1].txt';
const addFiles = 'Add the history fixture files';
const guideTitle = 'Revise the <guide> "index" and document behavior for each supported workspace configuration';
const nestedTitle = 'Update the nested guide';
const commitPath = /^\/alice\/public\/commit\/[0-9a-f]{40}$/;

function fileRow(page: Page, name: string) {
  return page.locator('.file-table tbody tr').filter({
    has: page.getByRole('link', { name, exact: true }),
  });
}

test('branch picker filters ref names and opens the focused branch or tag', async ({ page, browser }) => {
  await page.setViewportSize({ width: 390, height: 844 });
  await page.goto(repo);
  const picker = page.locator('.branch-picker');
  const trigger = picker.locator('summary');
  const query = picker.getByRole('searchbox', { name: 'Filter branches and tags' });
  const choices = picker.getByRole('link');
  await trigger.click();
  await expect(query).toBeFocused();
  await query.fill('URE/CONTEXT');
  await expect(choices).toHaveText(['Branch: feature/context', 'Tag: feature/context']);
  await page.keyboard.press('ArrowDown');
  await expect(choices.first()).toBeFocused();
  await page.keyboard.press('ArrowDown');
  await expect(choices.last()).toBeFocused();
  await page.keyboard.press('ArrowUp');
  await expect(choices.first()).toBeFocused();
  await page.keyboard.press('ArrowUp');
  await expect(query).toBeFocused();
  await query.fill('missing-ref');
  await expect(picker.getByRole('status')).toHaveText('No matching branches or tags.');
  await expect(choices).toHaveCount(0);
  await query.press('Enter');
  await expect(page).toHaveURL(repo);
  await query.press('Escape');
  await expect(trigger).toBeFocused();
  await trigger.press('Enter');
  await expect(query).toBeFocused();
  await expect(query).toHaveValue('');
  await query.fill('feature/context');
  await query.press('ArrowUp');
  await expect(choices.last()).toBeFocused();
  await page.keyboard.press('Enter');
  await expect(page).toHaveURL(repo + '?rev=refs/tags/feature/context');
  await expect(trigger).toHaveText('Tag: feature/context');
  await page.goto(repo + '/commits');
  await expect(page.locator('html')).toHaveAttribute('data-hydrated', 'true');
  // Enter a query in the same task as opening, before the native toggle event.
  await picker.evaluate(element => {
    element.querySelector('summary')!.click();
    const input = element.querySelector<HTMLInputElement>('input[type=search]')!;
    input.value = 'feature/context';
    input.dispatchEvent(new Event('input', { bubbles: true }));
  });
  await expect(query).toBeFocused();
  await expect(choices).toHaveText(['Branch: feature/context', 'Tag: feature/context']);
  await query.press('Enter');
  await expect(page).toHaveURL(repo + '/commits?rev=refs/heads/feature/context');

  const native = await browser.newContext({ javaScriptEnabled: false });
  try {
    const nativePage = await native.newPage();
    await nativePage.goto(new URL(repo, page.url()).href);
    await nativePage.locator('.branch-picker > summary').click();
    await expect(nativePage.getByRole('searchbox', { name: 'Filter branches and tags' })).toBeHidden();
    await nativePage.getByRole('link', { name: 'Branch: feature/context', exact: true }).click();
    await expect(nativePage).toHaveURL(new URL(repo + '?rev=refs/heads/feature/context', page.url()).href);
  } finally {
    await native.close();
  }
});

test('file rows show the latest commit for each path at the selected revision', async ({ page }) => {
  await page.goto(`${repo}/commits?rev=${branch}`);
  const history = page.locator('main tbody tr');
  const commitLinks = await history.locator('a.path').evaluateAll(links =>
    links.map(link => link.getAttribute('href')!),
  );
  const [head, blank, nested, revised, added] = commitLinks;
  for (const href of [head, blank, nested, revised, added]) expect(href).toMatch(commitPath);

  await page.goto(repo);
  await expect(page.locator('.file-table .file-row-commit-title')).toHaveText([
    'initial fixture commit', 'initial fixture commit',
  ]);
  await page.locator('.branch-picker > summary').click();
  await page.getByRole('link', { name: 'Branch: file-history', exact: true }).click();
  await expect(fileRow(page, guide).locator('.file-row-commit-title')).toHaveAttribute('href', revised);
  await expect(fileRow(page, guide).locator('.file-row-commit-title')).toHaveText(guideTitle);
  await page.locator('.file-finder > summary').click();
  await page.getByRole('searchbox', { name: 'Find a file' }).fill(guide);
  const found = page.locator('.file-finder').getByRole('link', { name: guide, exact: true });
  await expect(found).toBeVisible();
  const target = await found.getAttribute('href');
  expect((await page.request.get(target!)).ok()).toBe(true);
  await page.locator('.file-finder > summary').click();
  await expect(fileRow(page, '说明 1.txt').getByRole('link', { name: addFiles })).toHaveAttribute('href', added);
  await expect(fileRow(page, 'notes').getByRole('link', { name: nestedTitle })).toHaveAttribute('href', nested);
  await expect(fileRow(page, 'flags.txt').getByRole('link', { name: blank.slice(-40, -28) })).toHaveAttribute('href', blank);
  await expect(page.locator('.file-table').locator(`a[href="${head}"]`)).toHaveCount(0);

  await expect(page.locator('.commit-history')).toHaveAttribute('href', `${repo}/commits?rev=${branch}`);
  // The tag file-history/notes makes only the tree path ambiguous.
  await fileRow(page, 'notes').getByRole('link', { name: 'notes', exact: true }).click();
  await expect(page).toHaveURL(new RegExp(`/alice/public/tree/${head.slice(-40)}/notes$`));
  await expect(fileRow(page, 'child.txt').getByRole('link', { name: nestedTitle })).toHaveAttribute('href', nested);
  await expect(fileRow(page, 'Parent directory').locator('td').last()).toBeEmpty();
  await fileRow(page, 'Parent directory').getByRole('link').click();
  await expect(fileRow(page, guide)).toBeVisible();
  await page.locator('.branch-picker > summary').click();
  await page.getByRole('link', { name: 'Tag: file-history-before', exact: true }).click();
  await expect(page.locator('.file-table .file-row-commit-title')).toHaveCount(4);
  await expect(page.locator('.file-table .file-row-commit-title')).toHaveText(Array(4).fill(addFiles));
  await expect(fileRow(page, guide).locator('.file-row-commit-title')).toHaveAttribute('href', added);
});

test('commit titles truncate, respond to hover and keyboard focus, and open the full commit URL', async ({ page }) => {
  await page.setViewportSize({ width: 1280, height: 900 });
  await page.goto(`${repo}?rev=${branch}`);
  const row = fileRow(page, guide);
  const title = row.getByRole('link', { name: guideTitle, exact: true });
  const time = row.locator('time');
  const href = (await title.getAttribute('href'))!;
  expect(href).toMatch(commitPath);
  await expect(title).toHaveAttribute('title', guideTitle);
  await expect(time).toHaveAttribute('data-relative-time', '');
  await expect(time).not.toHaveText((await time.getAttribute('datetime'))!);
  const muted = await time.evaluate(element => getComputedStyle(element).color);
  await expect(title).toHaveCSS('color', muted);
  await expect(title).toHaveCSS('text-decoration-line', 'none');
  const desktopTitle = (await title.boundingBox())!;
  const desktopTime = (await time.boundingBox())!;
  expect(desktopTitle.x + desktopTitle.width).toBeLessThan(desktopTime.x);
  expect(Math.abs(desktopTitle.y - desktopTime.y)).toBeLessThan(3);
  await title.hover();
  await expect(title).toHaveCSS('text-decoration-line', 'underline');
  await expect(title).not.toHaveCSS('color', muted);
  const highlighted = await title.evaluate(element => getComputedStyle(element).color);

  await page.mouse.move(0, 0);
  await page.setViewportSize({ width: 320, height: 900 });
  await expect(title).toHaveCSS('text-overflow', 'ellipsis');
  expect(await title.evaluate(element => element.scrollWidth > element.clientWidth)).toBe(true);
  const mobileTitle = (await title.boundingBox())!;
  const mobileTime = (await time.boundingBox())!;
  expect(mobileTime.x).toBeCloseTo(mobileTitle.x, 0);
  expect(mobileTime.y).toBeGreaterThanOrEqual(mobileTitle.y + mobileTitle.height);
  expect(await page.locator('.file-table .table-scroll').evaluate(element => element.scrollWidth <= element.clientWidth)).toBe(true);
  expect(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth)).toBe(true);
  await row.getByRole('link', { name: guide, exact: true }).focus();
  await page.keyboard.press('Tab');
  await expect(title).toBeFocused();
  await expect(title).toHaveCSS('color', highlighted);
  await expect(title).toHaveCSS('text-decoration-line', 'underline');
  await page.keyboard.press('Enter');
  await expect(page).toHaveURL(href);
});

test.describe('without JavaScript', () => {
  test.use({ javaScriptEnabled: false, viewport: { width: 320, height: 900 } });

  test('file history shows absolute time and links to commit details', async ({ page }) => {
    await page.goto(`${repo}?rev=${branch}`);
    await page.getByRole('link', { name: 'Directory history' }).click();
    const row = page.locator('.file-table tbody tr').filter({ hasText: guide });
    const time = row.locator('time');
    const absolute = await time.getAttribute('datetime');
    expect(absolute).toMatch(/^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:Z|[+-]\d{2}:\d{2})$/);
    await expect(time).toHaveText(absolute!);
    const title = row.getByRole('link', { name: guideTitle, exact: true });
    const href = (await title.getAttribute('href'))!;
    expect(href).toMatch(commitPath);
    const [response] = await Promise.all([
      page.waitForNavigation(),
      title.click(),
    ]);
    expect(response?.ok()).toBe(true);
    await expect(page).toHaveURL(href);
  });
});

test('lazy branch picker searches, paginates, and degrades without JavaScript for large ref sets', async ({ page, browser }) => {
  await page.goto('/-/login');
  await expect(page.locator('html')).toHaveAttribute('data-hydrated', 'true');
  await page.locator('[name=name_key]').fill('alice');
  await page.locator('[name=password]').fill('browser-test-password');
  await page.getByRole('button', { name: 'Sign in', exact: true }).click();
  await expect(page).toHaveURL(/\/$/, { timeout: 15000 });

  await page.goto('/alice/many-refs');
  const picker = page.locator('.branch-picker');
  await expect(picker).toHaveAttribute('data-branch-picker', '/alice/many-refs/-/browse/refs');
  await expect(picker.locator('[data-branch-choice]')).toHaveCount(0);

  const trigger = picker.locator('summary');
  const query = picker.getByRole('searchbox', { name: 'Filter branches and tags' });
  const choices = picker.locator('[data-branch-results] a');
  const next = picker.locator('[data-branch-next]');
  const prev = picker.locator('[data-branch-prev]');

  await trigger.click();
  await expect(query).toBeFocused();
  await expect(choices).toHaveCount(64);
  await expect(prev).toBeDisabled();
  await expect(next).toBeEnabled();

  await next.click();
  await expect(prev).toBeEnabled();
  await expect(choices).toHaveCount(64);

  await query.fill('release-140');
  await expect(choices).toHaveText(['Tag: release-140']);
  await query.press('ArrowDown');
  await expect(choices.first()).toBeFocused();
  await page.keyboard.press('Enter');
  await expect(page).toHaveURL('/alice/many-refs?rev=refs/tags/release-140');
  await expect(trigger).toHaveText('Tag: release-140');

  // Verify no-JS fallback submits the search form to view=page.
  const cookies = await page.context().cookies();
  const native = await browser.newContext({ javaScriptEnabled: false });
  try {
    await native.addCookies(cookies);
    const nativePage = await native.newPage();
    await nativePage.goto(new URL('/alice/many-refs', page.url()).href);
    await nativePage.locator('.branch-picker > summary').click();
    await nativePage.locator('.branch-picker-query').fill('release-139');
    await Promise.all([
      nativePage.waitForNavigation(),
      nativePage.getByRole('button', { name: 'Search branches and tags' }).click(),
    ]);
    await expect(nativePage).toHaveURL(/\/alice\/many-refs\/-\/browse\/refs\?.*q=release-139/);
    await nativePage.getByRole('link', { name: 'Tag: release-139', exact: true }).click();
    await expect(nativePage).toHaveURL(new URL('/alice/many-refs?rev=refs/tags/release-139', page.url()).href);
  } finally {
    await native.close();
  }
});
