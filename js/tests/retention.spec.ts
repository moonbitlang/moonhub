import { test, expect, type Page } from '@playwright/test';

async function login(page: Page) {
  await page.goto('/-/login');
  await page.locator('[name=name_key]').fill('alice');
  await page.locator('[name=password]').fill('browser-test-password');
  await page.getByRole('button', { name: 'Sign in', exact: true }).click();
  await expect(page).toHaveURL(/\/$/, { timeout: 15000 });
}

test('retention controls invalidate stale preview when edited from 7 to 30 or cleared to keep and preserve retained logs, refs, and archives', async ({ page }) => {
  const errors: string[] = [];
  page.on('pageerror', error => errors.push(error.message));

  await login(page);
  await page.goto('/alice/retention-fixture/settings/retention');

  const previewForm = page.locator('[data-retention-preview-form]');
  const cleanupForm = page.locator('[data-retention-cleanup-form]');
  const staleNotice = page.locator('[data-retention-stale-notice]');
  const confirmBox = cleanupForm.locator('[data-retention-confirm]');
  const runCleanupBtn = cleanupForm.locator('[data-retention-cleanup-submit]');

  // Save a 30-day policy for logs, archives, and Git refs.
  const policyForm = page.locator('form[action$="/settings/retention/policy"]');
  await policyForm.locator('input[name="log_days"]').fill('30');
  await policyForm.locator('input[name="archive_days"]').fill('30');
  await policyForm.locator('input[name="ref_days"]').fill('30');
  await policyForm.getByRole('button', { name: 'Save policy', exact: true }).click();
  await expect(page.locator('.settings-notice')).toContainText('Retention policy updated');

  // Preview at 7 days: 2 runs (90d and 12d) qualify; diff vs saved 30-day policy is shown.
  await previewForm.locator('input[name="log_days"]').fill('7');
  await previewForm.locator('input[name="archive_days"]').fill('7');
  await previewForm.locator('input[name="ref_days"]').fill('7');
  await previewForm.getByRole('button', { name: 'Preview cleanup', exact: true }).click();
  await expect(page.locator('[data-retention-preview-summary]')).toContainText('2 attempts; run results and links remain intact');
  await expect(page.locator('[data-retention-preview-summary]')).toContainText('2 archive refs');
  await expect(page.locator('[data-retention-preview-summary]')).toContainText('differs from saved policy (30 days)');
  await expect(runCleanupBtn).toBeDisabled(); // Requires explicit confirmation checkbox.

  // Editing 7 back to 30 invalidates the preview and keeps cleanup disabled even without refreshing.
  await previewForm.locator('input[name="log_days"]').fill('30');
  await previewForm.locator('input[name="archive_days"]').fill('30');
  await previewForm.locator('input[name="ref_days"]').fill('30');
  await expect(staleNotice).toBeVisible();
  await expect(confirmBox).toBeDisabled();
  await expect(runCleanupBtn).toBeDisabled();

  // Clearing archive_days to blank ("keep") invalidates preview; refreshing shows keep and 0 reclaimable archives.
  await previewForm.locator('input[name="archive_days"]').fill('');
  await previewForm.getByRole('button', { name: 'Preview cleanup', exact: true }).click();
  await expect(staleNotice).toBeHidden();
  await expect(page.locator('[data-retention-preview-summary]')).toContainText('Saved source archives: keep');
  await expect(page.locator('[data-retention-preview-summary]')).toContainText('0 archive refs');
  await expect(page.locator('[data-retention-preview-summary]')).toContainText('1 attempts; run results and links remain intact');

  // Confirm and run cleanup with log=30, archive=keep, ref=30:
  // Only the 90-day log expires; 12-day & 2-day logs stay, and all 3 archives/pins stay because archives=keep!
  await confirmBox.check();
  await expect(runCleanupBtn).toBeEnabled();
  await runCleanupBtn.click();
  await expect(page.locator('.settings-notice')).toContainText('Retention cleanup completed');
  // 2 runs' logs remain (mid12 400B + new2 380B = 780 bytes), all 3 archives & 3 pipeline pins remain!
  await expect(page.locator('main')).toContainText('Stored pipeline logs: 780 bytes');
  await expect(page.locator('main')).toContainText('saved source archives 3');
  await expect(page.locator('main')).toContainText('pipeline pins 3');

  // Now preview with archive_days=30 & ref_days=30 -> 1 old archive + 1 old pin qualify; confirm & clean!
  await previewForm.locator('input[name="log_days"]').fill('30');
  await previewForm.locator('input[name="archive_days"]').fill('30');
  await previewForm.locator('input[name="ref_days"]').fill('30');
  await previewForm.getByRole('button', { name: 'Preview cleanup', exact: true }).click();
  await expect(page.locator('[data-retention-preview-summary]')).toContainText('1 archive refs');
  await expect(page.locator('[data-retention-preview-summary]')).toContainText('Reclaimable pipeline pin refs: 1');
  await confirmBox.check();
  await runCleanupBtn.click();
  await expect(page.locator('.settings-notice')).toContainText('Retention cleanup completed');
  // 12-day & 2-day logs, archives, and pins remain completely intact!
  await expect(page.locator('main')).toContainText('Stored pipeline logs: 780 bytes');
  await expect(page.locator('main')).toContainText('saved source archives 2');
  await expect(page.locator('main')).toContainText('pipeline pins 2');
  expect(errors).toEqual([]);
});
