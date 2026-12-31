import { test, expect } from '@playwright/test';

test('device code login works with JavaScript enabled from sign-in through Continue and Deny', async ({ page, request, baseURL }) => {
  const errors: string[] = [];
  page.on('pageerror', error => errors.push(error.message));

  const startRes = await request.post(`${baseURL}/-/oauth/device/code`, {
    data: { client_id: 'moonhub-cli', scope: 'read write merge', device_name: 'playwright-box', expires_days: 14 },
  });
  expect(startRes.status()).toBe(200);
  const { device_code, user_code, verification_uri_complete } = await startRes.json() as Record<string, string>;
  const completeURL = new URL(verification_uri_complete);
  expect([completeURL.pathname, completeURL.searchParams.get('user_code')]).toEqual(['/-/device', user_code]);

  // Open the CLI direct link while signed out, sign in, and confirm prefill without auto-approval.
  await page.goto(completeURL.pathname + completeURL.search);
  await expect(page.locator('html')).toHaveAttribute('data-hydrated', 'true');
  await expect(page).toHaveURL(new RegExp(`/-/login\\?next=%2F-%2Fdevice%3Fuser_code%3D${user_code}$`));
  await page.locator('[name=name_key]').fill('alice');
  await page.locator('[name=password]').fill('browser-test-password');
  await page.getByRole('button', { name: 'Sign in', exact: true }).click();

  await expect(page).toHaveURL(new RegExp(`/-/device\\?user_code=${user_code}$`));
  await expect(page.locator('html')).toHaveAttribute('data-hydrated', 'true');
  await expect(page.locator('input[name=user_code]')).toHaveValue(user_code);
  await page.evaluate(() => { (window as any).deviceDoc = document; });

  // Continue must POST to /-/device (not clobbered by <input name="action">) and render the permission summary.
  const postedPaths: string[] = [];
  page.on('request', req => { if (req.method() === 'POST') postedPaths.push(new URL(req.url()).pathname); });
  const waitDevicePost = () => page.waitForResponse(
    res => res.request().method() === 'POST' && new URL(res.url()).pathname === '/-/device',
  );
  const continueRes = waitDevicePost();
  await page.getByRole('button', { name: 'Continue', exact: true }).click();
  expect((await continueRes).status()).toBe(200);
  await expect(page.getByRole('heading', { name: 'Confirm device authorization', exact: true })).toBeVisible();
  for (const text of ['MoonHub CLI', 'playwright-box', user_code, 'Repository read access', 'Collaboration writes', 'Merge pull requests', '14 days']) {
    await expect(page.locator('main')).toContainText(text);
  }
  await expect(page.getByRole('alert')).toContainText('high-privilege permissions');
  expect(await page.evaluate(() => (window as any).deviceDoc === document)).toBe(true);

  // Deny exercises the second form without issuing an access token.
  const denyRes = waitDevicePost();
  await page.getByRole('button', { name: 'Deny', exact: true }).click();
  expect((await denyRes).status()).toBe(200);
  await expect(page.getByRole('heading', { name: 'Authorization denied', exact: true })).toBeVisible();
  expect(postedPaths).toEqual(['/-/device', '/-/device']);

  const pollRes = await request.post(`${baseURL}/-/oauth/token`, {
    data: { grant_type: 'urn:ietf:params:oauth:grant-type:device_code', client_id: 'moonhub-cli', device_code },
  });
  expect(pollRes.status()).toBe(400);
  const pollBody = await pollRes.json() as { error: string; access_token?: string };
  expect(pollBody.error).toBe('access_denied');
  expect(pollBody.access_token).toBeUndefined();
  expect(errors).toEqual([]);
});
