import { expect, test } from '@playwright/test';

const widePage = '/alice/public?rev=wide-browse';
const filesRoute = '**/alice/public/-/browse/*/files?**';
const historyRoute = '**/alice/public/-/browse/*/history?**';

test('a 3,000-row directory stays usable while visible history loads', async ({ page }) => {
  const requestedRows: number[][] = [];
  let resumeHistory!: () => void;
  const held = new Promise<void>(resolve => { resumeHistory = resolve; });
  let fileRequests = 0;
  page.on('request', request => {
    if (/\/-\/browse\/[^/]+\/files\?/.test(request.url())) fileRequests++;
  });
  await page.route(historyRoute, async route => {
    requestedRows.push(new URL(route.request().url()).searchParams.getAll('row').map(Number));
    await held;
    await route.continue();
  });
  try {
    await page.goto(widePage);
    const table = page.locator('.file-table');
    await expect(table.locator('tbody tr')).toHaveCount(3000);
    await expect(page.locator('.readme-preview')).toBeVisible();
    await expect(page.locator('.commit-history')).toHaveText('2 commits');
    await expect(table.locator('tbody tr').first()).toContainText('Loading');
    await expect.poll(() => requestedRows.length).toBe(1);
    expect(requestedRows[0].length).toBeGreaterThan(0);
    expect(requestedRows[0].length).toBeLessThanOrEqual(64);
    expect(fileRequests).toBe(0);

    const file = table.getByRole('link', { name: 'wide-2999.txt', exact: true });
    await file.scrollIntoViewIfNeeded();
    await expect(file).toBeVisible();
    await expect(file).toBeEnabled();
    resumeHistory();
    await expect(file.locator('xpath=ancestor::tr')).toContainText('Add 3,000 browse entries');
    expect(requestedRows.flat()).toContain(2999);
    expect(requestedRows.every(rows => rows.length <= 64)).toBe(true);
    expect(requestedRows.flat().length).toBeLessThan(3000);
    await file.click();
    await expect(page.locator('[data-file-content]')).toBeVisible();
    expect(fileRequests).toBe(0);
  } finally {
    resumeHistory();
  }
});

test('file search pages pinned results and drops a superseded response', async ({ page }) => {
  let releaseOld!: () => void;
  const held = new Promise<void>(resolve => { releaseOld = resolve; });
  await page.route(filesRoute, async route => {
    const query = new URL(route.request().url()).searchParams.get('q');
    if (query !== 'wide-0001') {
      await route.continue();
      return;
    }
    await held;
    await route.fulfill({ json: {
      files: [{ path: 'Stale result', url: '/alice/public' }],
      total: 1, has_next: false, truncated: false,
    } }).catch(() => undefined);
  });

  try {
    await page.goto(widePage);
    const sha = (await page.locator('.commit-subject').getAttribute('href'))!.split('/').at(-1);
    await page.keyboard.press('t');
    const finder = page.locator('[data-file-finder]');
    const query = finder.getByRole('searchbox');
    const rows = finder.locator('[data-file-result]');
    await expect(rows).toHaveCount(128);
    await expect(rows.first().locator('a')).toHaveAttribute('href', `/alice/public/blob/${sha}/README.md`);
    await finder.getByRole('button', { name: 'Next', exact: true }).click();
    await expect(rows).toHaveCount(128);
    await expect(rows.first()).toHaveText('wide-0128.txt');

    const old = page.waitForRequest(request => new URL(request.url()).searchParams.get('q') === 'wide-0001');
    await query.fill('wide-0001');
    await old;
    await query.fill('WIDE-2999');
    await expect(rows).toHaveText(['wide-2999.txt']);
    releaseOld();
    await expect(rows).toHaveText(['wide-2999.txt']);
    await expect(rows.first().locator('a')).toHaveAttribute('href', `/alice/public/blob/${sha}/wide-2999.txt`);
    await page.keyboard.press('Escape');
    await expect(finder).not.toHaveAttribute('open', '');
  } finally {
    releaseOld();
  }
});

test.describe('without JavaScript', () => {
  test.use({ javaScriptEnabled: false });

  test('file search and directory history both paginate on the server', async ({ page }) => {
    await page.goto(widePage);
    await page.locator('[data-file-finder] > summary').click();
    await page.getByRole('searchbox', { name: 'Find a file' }).fill('WiDe-');
    await page.getByRole('button', { name: 'Search files', exact: true }).click();
    const files = page.locator('[data-file-result]');
    await expect(files).toHaveCount(128);
    await expect(files.first()).toHaveText('wide-0001.txt');
    await page.getByRole('link', { name: 'Next', exact: true }).click();
    await expect(files).toHaveCount(128);
    await expect(files.first()).toHaveText('wide-0129.txt');
    await expect(page.getByRole('searchbox')).toHaveValue('WiDe-');

    await page.getByRole('link', { name: 'Back to files' }).click();
    await page.getByRole('link', { name: 'Directory history' }).click();
    const rows = page.locator('.file-table tbody tr');
    await expect(rows).toHaveCount(64);
    await page.getByRole('link', { name: 'Next', exact: true }).click();
    await expect(rows).toHaveCount(64);
    await expect(rows.first()).toContainText('wide-0064.txt');
    await expect(rows.first()).toContainText('Add 3,000 browse entries');
  });
});
