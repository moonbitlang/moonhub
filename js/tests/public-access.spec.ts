import { test, expect } from '@playwright/test';

for (const width of [1440, 390]) {
  test(`repository filter has one focus ring at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height: 900 });
    await page.goto('/');
    const search = page.getByRole('searchbox', { name: 'Find a repository' });
    const field = page.locator('.search-field').filter({ has: search });
    await expect(page.locator('[data-list-total]')).toHaveText('1 repository');
    await search.click();
    await expect(field).toHaveCSS('outline-style', 'solid');
    await expect(search).toHaveCSS('outline-style', 'none');
    await expect(search).toHaveCSS('box-shadow', 'none');
    if (width === 390) expect((await field.boundingBox())!.height).toBeGreaterThanOrEqual(44);
    await search.press('Tab');
    await expect(field).toHaveCSS('outline-style', 'none');
    await page.keyboard.press('Shift+Tab');
    await expect(search).toBeFocused();
    await expect(field).toHaveCSS('outline-style', 'solid');
    await expect(search).toHaveCSS('outline-style', 'none');
    await search.fill('no-matching-repository');
    await expect(page.getByText('No matching repositories.')).toBeVisible();
    await expect(page.locator('[data-list-total]')).toHaveText('0 repositories');
    await search.fill('alice/public');
    await expect(page.locator('[data-list-total]')).toHaveText('1 repository');
  });

  test(`account links are separated from submit buttons at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height: 900 });
    for (const path of ['login', 'register', 'forgot-password', 'reset-password']) {
      await page.goto('/-/' + path);
      const button = (await page.locator('.auth-card button[type=submit]').boundingBox())!;
      const link = (await page.locator('.auth-card > p > a').first().boundingBox())!;
      expect(link.y - (button.y + button.height), path).toBeGreaterThanOrEqual(12);
    }
  });
}

for (const javaScriptEnabled of [true, false]) {
  for (const width of [1440, 390]) {
    test(`anonymous public browsing at ${width}px with JavaScript ${javaScriptEnabled}`, async ({ browser, baseURL }) => {
      const context = await browser.newContext({ javaScriptEnabled, viewport: { width, height: 900 } });
      const page = await context.newPage();
      const errors: string[] = [];
      page.on('pageerror', error => errors.push(error.message));
      try {
        for (const path of ['/', '/alice']) {
          expect((await page.goto(baseURL + path))?.status()).toBe(200);
          await expect(page.locator('a[href="/alice/public"]').first()).toBeVisible();
          await expect(page.getByRole('link', { name: 'demo', exact: true })).toHaveCount(0);
        }
        expect((await page.goto(baseURL + '/alice/public'))?.status()).toBe(200);
        if (javaScriptEnabled) {
          await expect(page.locator('html')).toHaveAttribute('data-hydrated', 'true');
          await page.evaluate(() => { (window as any).publicDocument = document; });
        }
        const tabs = page.getByRole('navigation', { name: 'Repository navigation', exact: true });
        const issueTab = tabs.getByRole('link', { name: 'Issues', exact: true });
        const pullRequestTab = tabs.getByRole('link', { name: 'Pull requests', exact: true });
        const checkCounts = async () => {
          await expect(issueTab).toHaveAccessibleDescription('1 open issue');
          await expect(issueTab.locator('.count-badge')).toHaveText('1');
          await expect(pullRequestTab).toHaveAccessibleDescription('2 open pull requests');
          await expect(pullRequestTab.locator('.count-badge')).toHaveText('2');
        };
        await checkCounts();
        for (const tab of [issueTab, pullRequestTab]) {
          const label = tab.locator('.nav-label');
          const badge = tab.locator('.count-badge');
          const labelBounds = (await label.boundingBox())!;
          const badgeBounds = (await badge.boundingBox())!;
          expect(labelBounds.x + labelBounds.width).toBeLessThan(badgeBounds.x);
          expect(Math.abs(labelBounds.y + labelBounds.height / 2 - badgeBounds.y - badgeBounds.height / 2)).toBeLessThan(2);
          expect(badgeBounds.x + badgeBounds.width).toBeLessThanOrEqual(width);
        }
        const signIn = page.getByRole('banner').getByRole('link', { name: 'Sign in', exact: true });
        await expect(signIn).toBeVisible();
        const bounds = await signIn.boundingBox();
        expect(bounds).not.toBeNull();
        expect(bounds!.x).toBeGreaterThanOrEqual(0);
        expect(bounds!.x + bounds!.width).toBeLessThanOrEqual(width);
        if (width === 390) expect(bounds!.height).toBeGreaterThanOrEqual(44);
        if (javaScriptEnabled) await page.screenshot({ path: `test-results/public-repository-${width}.png`, fullPage: true });
        await page.getByRole('link', { name: 'src', exact: true }).click();
        await expect(page).toHaveURL(/public\/tree\/master\/src$/);
        await page.getByRole('link', { name: 'main.mbt', exact: true }).click();
        await expect(page).toHaveURL(/public\/blob\/master\/src\/main.mbt$/);
        await expect(page.locator('moonhub-file-view')).toContainText('println("hi")');
        await checkCounts();
        if (javaScriptEnabled) expect(await page.evaluate(() => (window as any).publicDocument === document)).toBe(true);
        await signIn.click();
        await expect(page).toHaveURL(/\/-\/login$/);
        await expect(page.getByRole('heading', { name: 'Sign in', exact: true })).toBeVisible();
        expect((await page.goto(baseURL + '/alice/demo'))?.status()).toBe(404);
        expect(errors).toEqual([]);
      } finally {
        await context.close();
      }
    });
  }
}
