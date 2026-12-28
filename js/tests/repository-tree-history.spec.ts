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
