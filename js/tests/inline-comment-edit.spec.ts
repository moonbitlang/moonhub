import { test, expect, type Page } from '@playwright/test';

test.use({ viewport: { width: 1440, height: 1000 } });

async function login(page: Page) {
  await page.goto('/-/login');
  await page.locator('[name=name_key]').fill('alice');
  await page.locator('[name=password]').fill('browser-test-password');
  await page.getByRole('button', { name: 'Sign in', exact: true }).click();
  await expect(page).toHaveURL(/\/$/, { timeout: 15000 });
}

test('editing an inline PR comment keeps Line mode, Ignore whitespace, folded lines, and thread in view', async ({ page }) => {
  const errors: string[] = [];
  page.on('pageerror', error => errors.push(error.message));

  await login(page);
  await page.goto('/alice/demo/merge-requests/new');
  await page.getByLabel('Compare branch', { exact: true }).selectOption('whitespace-edit-head');
  await page.getByLabel('Base branch', { exact: true }).selectOption('whitespace-edit-base');
  await page.getByLabel('Title', { exact: true }).fill(`Inline edit whitespace ${Date.now()}`);
  await page.getByRole('button', { name: 'Create pull request', exact: true }).click();
  await expect(page).toHaveURL(/\/merge-requests\/\d+$/);

  await page.getByRole('link', { name: /^Files changed(?: \d+)?$/ }).click();
  await expect(page.locator('.workspace-toolbar')).toBeVisible();

  const notesFile = page.locator('.structured-file').filter({
    has: page.locator('.workspace-file-path', { hasText: 'notes.txt' }),
  }).first();
  await expect(notesFile).toBeVisible();

  // Add an inline comment on new line 6.
  await notesFile.getByRole('button', { name: 'new line 6', exact: true }).click();
  const inlineForm = page.locator('[data-inline-form]');
  await expect(inlineForm).toBeVisible();
  await inlineForm.getByRole('textbox', { name: 'Comment', exact: true }).fill('Initial inline note on R6');
  await inlineForm.getByRole('button', { name: 'Comment', exact: true }).click();
  await expect(notesFile.locator('.inline-comment')).toContainText('Initial inline note on R6');

  // Select Line mode and enable Ignore whitespace; lines 1-2 fold away.
  const toolbar = page.locator('.workspace-toolbar');
  await toolbar.getByRole('button', { name: 'Line', exact: true }).click();
  const ignoreWs = toolbar.getByLabel('Ignore whitespace', { exact: true });
  await ignoreWs.check();

  const expectLineAndWhitespacePreserved = async () => {
    await expect(toolbar.getByRole('button', { name: 'Line', exact: true })).toHaveAttribute('aria-pressed', 'true');
    await expect(ignoreWs).toBeChecked();
    await expect(notesFile).not.toContainText('header one');
    await expect(notesFile).toContainText('new body');
    await expect(notesFile.locator('.inline-comment').first()).toBeVisible();
  };

  await expectLineAndWhitespacePreserved();

  // 1. Open Edit comment from the inline thread menu.
  const editBox = () => notesFile.getByRole('textbox', { name: 'Edit comment', exact: true });
  const openEdit = async () => {
    const comment = notesFile.locator('.inline-comment').first();
    await comment.locator('summary[aria-label="Comment actions"]').click();
    await comment.getByRole('link', { name: 'Edit comment', exact: true }).click();
    await expect(editBox()).toBeVisible();
  };

  await openEdit();
  await expectLineAndWhitespacePreserved();

  // 2. Cancel editing and confirm settings remain intact.
  await notesFile.getByRole('link', { name: 'Cancel', exact: true }).click();
  await expect(editBox()).toHaveCount(0);
  await expectLineAndWhitespacePreserved();
  await expect(notesFile.locator('.inline-comment').first()).toContainText('Initial inline note on R6');

  // 3. Verify client-side validation error and server-side validation/conflict error
  // both keep Line mode, Ignore whitespace, folded lines, and the R6 editor open.
  const setEditBody = async (value: string) => {
    const textarea = notesFile.locator('form[action*="/edit-comment"] textarea[name=body]');
    if (await textarea.getAttribute('data-markdown-source') === 'easymde') {
      const editor = textarea.locator('xpath=ancestor::div[contains(@class, "markdown-editor")][1]').locator('.CodeMirror');
      await editor.evaluate((node: any, next) => node.CodeMirror.setValue(next), value);
      await expect(textarea).toHaveValue(value);
    } else {
      await textarea.fill(value);
    }
  };

  await openEdit();
  await expectLineAndWhitespacePreserved();
  await setEditBody('   ');
  await notesFile.getByRole('button', { name: 'Save changes', exact: true }).click();
  await expect(notesFile.getByRole('status')).toContainText('Write a comment before submitting.');
  await expect(editBox()).toBeVisible();
  await expectLineAndWhitespacePreserved();

  // Trigger a server-side 409 validation error (stale comment version) and verify
  // the error response preserves Line mode, Ignore whitespace, and the R6 editor.
  await setEditBody('Stale edit attempt on R6');
  await notesFile.locator('form[action*="/edit-comment"] input[name=version]').evaluate(
    node => { (node as HTMLInputElement).value = '99'; },
  );
  const conflictPost = page.waitForResponse(
    res => res.request().method() === 'POST' && new URL(res.url()).pathname.endsWith('/edit-comment'),
  );
  await notesFile.getByRole('button', { name: 'Save changes', exact: true }).click();
  expect((await conflictPost).status()).toBe(409);
  await expect(notesFile.locator('.flash-error')).toBeVisible();
  await expect(editBox()).toBeVisible();
  await expectLineAndWhitespacePreserved();

  // 4. Save revised comment text (server refreshed the form version on 409) and
  // confirm settings remain preserved after redirect.
  await setEditBody('Revised inline note on R6');
  await notesFile.getByRole('button', { name: 'Save changes', exact: true }).click();
  await expect(editBox()).toHaveCount(0);
  await expectLineAndWhitespacePreserved();
  await expect(notesFile.locator('.inline-comment').first()).toContainText('Revised inline note on R6');
  expect(errors).toEqual([]);
});
