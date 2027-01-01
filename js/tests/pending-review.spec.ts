import { test, expect, type Page } from '@playwright/test';

test.use({ viewport: { width: 1440, height: 1000 } });

async function login(page: Page) {
  await page.goto('/-/login');
  await page.locator('[name=name_key]').fill('alice');
  await page.locator('[name=password]').fill('browser-test-password');
  await page.getByRole('button', { name: 'Sign in', exact: true }).click();
  await expect(page).toHaveURL(/\/$/, { timeout: 15000 });
}

test('reviewer can save multiple pending inline comments, edit or discard them, and publish together with review', async ({ page }) => {
  const errors: string[] = [];
  page.on('pageerror', error => errors.push(error.message));

  await login(page);
  await page.goto('/alice/demo/merge-requests/new');
  await page.getByLabel('Compare branch', { exact: true }).selectOption('pending-review-head');
  await page.getByLabel('Base branch', { exact: true }).selectOption('pending-review-base');
  await page.getByLabel('Title', { exact: true }).fill(`Pending review batch ${Date.now()}`);
  await page.getByRole('button', { name: 'Create pull request', exact: true }).click();
  await expect(page).toHaveURL(/\/merge-requests\/\d+$/);

  await page.getByRole('link', { name: /^Files changed(?: \d+)?$/ }).click();
  await expect(page.locator('.workspace-toolbar')).toBeVisible();

  const notesFile = page.locator('.structured-file').filter({
    has: page.locator('.workspace-file-path', { hasText: 'notes.txt' }),
  }).first();
  await expect(notesFile).toBeVisible();

  // Save two pending inline comments via "Add to review".
  await notesFile.getByRole('button', { name: 'new line 6', exact: true }).click();
  const inlineForm = page.locator('[data-inline-form]');
  await expect(inlineForm).toBeVisible();
  await inlineForm.getByRole('textbox', { name: 'Comment', exact: true }).fill('Pending note one');
  await inlineForm.getByRole('button', { name: 'Add to review', exact: true }).click();
  await expect(page.locator('#pending-review')).toContainText('1 pending comment');
  await expect(page.locator('#pending-review')).toContainText('Pending note one');

  await notesFile.getByRole('button', { name: 'new line 7', exact: true }).click();
  await inlineForm.getByRole('textbox', { name: 'Comment', exact: true }).fill('Pending note two');
  await inlineForm.getByRole('button', { name: 'Add to review', exact: true }).click();
  await expect(page.locator('#pending-review')).toContainText('2 pending comments');

  // Edit first pending comment and discard the second.
  const firstCard = page.locator('.pending-comment-card').first();
  await firstCard.locator('summary', { hasText: 'Edit' }).click();
  const editTextarea = firstCard.locator('textarea[name=body]');
  if (await editTextarea.getAttribute('data-markdown-source') === 'easymde') {
    const editor = editTextarea.locator('xpath=ancestor::div[contains(@class, "markdown-editor")][1]').locator('.CodeMirror');
    await editor.evaluate((node: any, next) => node.CodeMirror.setValue(next), 'Edited pending note one');
    await expect(editTextarea).toHaveValue('Edited pending note one');
  } else {
    await editTextarea.fill('Edited pending note one');
  }
  await firstCard.getByRole('button', { name: 'Save', exact: true }).click();
  await expect(firstCard.locator(':scope > .markdown-body')).toContainText('Edited pending note one');

  const secondCard = page.locator('.pending-comment-card').nth(1);
  await secondCard.getByRole('button', { name: 'Discard', exact: true }).click();
  await expect(page.locator('#pending-review')).toContainText('1 pending comment');
  await expect(page.locator('#pending-review')).not.toContainText('Pending note two');

  // Open Finish review dialog and submit a Comment review with empty summary body.
  await page.locator('.workspace-toolbar').getByRole('button', { name: 'Finish review (1)', exact: true }).click();
  const dialog = page.getByRole('dialog', { name: 'Review changes', exact: true });
  await expect(dialog).toBeVisible();
  await expect(dialog).toContainText('1 pending inline comment will be published with this review');
  await dialog.getByRole('button', { name: 'Submit review', exact: true }).click();

  await expect(page.locator('#pending-review')).toHaveCount(0);
  await expect(page.locator('main')).toContainText('Edited pending note one');
  expect(errors).toEqual([]);
});
