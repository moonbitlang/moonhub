import { test, expect, type Page } from '@playwright/test';

async function login(page: Page) {
  await page.goto('/-/login');
  await expect(page.locator('html')).toHaveAttribute('data-hydrated', 'true');
  await page.locator('[name=name_key]').fill('alice');
  await page.locator('[name=password]').fill('browser-test-password');
  await page.getByRole('button', { name: 'Sign in', exact: true }).click();
  await expect(page).toHaveURL(/\/$/, { timeout: 15000 });
}

async function fillMarkdown(page: Page, selector: string, value: string) {
  const textarea = page.locator(selector);
  await textarea.evaluate(element => element.dispatchEvent(new Event('markdown-focus', { cancelable: true })));
  await expect(textarea).toHaveAttribute('data-markdown-source', 'easymde');
  const editor = textarea.locator('xpath=ancestor::div[contains(@class, "markdown-editor")][1]').locator('.CodeMirror');
  await editor.evaluate((node: any, value) => node.CodeMirror.setValue(value), value);
  await expect(textarea).toHaveValue(value);
}

test('Code aligns with its row and the clone menu stays inside the viewport', async ({ page }) => {
  await login(page);
  await page.context().grantPermissions(['clipboard-read', 'clipboard-write']);
  const trigger = page.locator('.repo-clone > summary');
  const panel = page.locator('.repo-clone-panel');
  for (const { path, repo, hasToolbar } of [
    { path: '/alice/demo/commits', repo: 'demo', hasToolbar: false },
    { path: '/alice/empty', repo: 'empty', hasToolbar: false },
    { path: '/alice/demo', repo: 'demo', hasToolbar: true },
  ]) {
    const sshUrl = `ssh://git@ssh.example.test:2222/alice/${repo}.git`;
    const httpsUrl = `https://git.example.test/alice/${repo}.git`;
    await page.goto(path);
    await expect(page.locator('html')).toHaveAttribute('data-hydrated', 'true');
    const row = page.locator(hasToolbar ? '.code-toolbar' : '.repo-heading');
    await expect(row.locator('.repo-clone > summary')).toBeVisible();
    for (const width of [1280, 1440, 320]) {
      const height = 900;
      await page.setViewportSize({ width, height });
      if (!hasToolbar) {
        const heading = (await row.boundingBox())!;
        const title = (await row.getByRole('heading', { name: repo, exact: true }).boundingBox())!;
        const button = (await trigger.boundingBox())!;
        expect(button.x + button.width).toBeCloseTo(heading.x + heading.width, 0);
        expect(button.y + button.height / 2).toBeCloseTo(title.y + title.height / 2, 0);
      }
      await trigger.click();
      const box = (await panel.boundingBox())!;
      expect(box.x).toBeGreaterThanOrEqual(20);
      expect(box.x + box.width).toBeLessThanOrEqual(width - 20);
      expect(box.width).toBeCloseTo(Math.min(440, width - 40), 0);
      expect(box.y).toBeGreaterThanOrEqual(0);
      expect(box.y + box.height).toBeLessThanOrEqual(height);
      expect(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth)).toBe(true);
      await expect(panel.getByLabel('Clone with HTTPS')).toHaveValue(httpsUrl);
      await expect(panel.getByLabel('Clone with SSH')).toHaveValue(sshUrl);
      const httpsCopy = panel.getByRole('button', { name: 'Copy HTTPS URL' });
      await httpsCopy.press('Enter');
      await expect(httpsCopy).toBeFocused();
      await expect(panel.getByText('HTTPS URL copied.', { exact: true })).toBeVisible();
      expect(await page.evaluate(() => navigator.clipboard.readText())).toBe(httpsUrl);
      await panel.getByRole('button', { name: 'Copy SSH URL' }).click();
      await expect(panel.getByText('SSH URL copied.', { exact: true })).toBeVisible();
      expect(await page.evaluate(() => navigator.clipboard.readText())).toBe(sshUrl);
      await page.keyboard.press('Escape');
      await expect(panel).toBeHidden();
      await expect(trigger).toBeFocused();
    }
  }
  await page.setViewportSize({ width: 1280, height: 900 });
  const triggerBox = (await trigger.boundingBox())!;
  await page.setViewportSize({ width: 1280, height: Math.ceil(triggerBox.y + triggerBox.height) + 25 });
  await trigger.click();
  const flipped = (await panel.boundingBox())!;
  expect(flipped.y).toBeGreaterThanOrEqual(0);
  expect(flipped.y + flipped.height).toBeLessThan((await trigger.boundingBox())!.y);
});

test('notification settings keep unsaved changes until the form is submitted', async ({ page }) => {
  await login(page);
  await page.goto('/-/notifications');
  await page.getByRole('link', { name: 'Notification settings', exact: true }).click();
  await expect(page).toHaveURL('/-/notifications?settings=1');
  const header = page.locator('.page-heading');
  const settings = header.getByText('Notification settings', { exact: true });
  await expect(header.getByRole('link', { name: 'Notification settings' })).toHaveCount(0);
  await expect(settings).toHaveAttribute('aria-current', 'page');
  const email = page.getByRole('checkbox', { name: 'Email me about collaboration updates' });
  const checked = !(await email.isChecked());
  await email.setChecked(checked);
  await settings.click();
  await expect(email).toBeChecked({ checked });
  await page.getByRole('button', { name: 'Save notification settings' }).click();
  await expect(page.getByText('Notification settings saved.')).toBeVisible();
  await page.reload();
  await expect(email).toBeChecked({ checked });
});

test('branch protection breadcrumb links back to the repository', async ({ page }) => {
  await login(page);
  await page.goto('/alice/demo/settings/branches');
  await expect(page.getByRole('heading', { name: 'Branch protection', exact: true })).toBeVisible();
  await expect(page.locator('.repository-tabs a[aria-current]')).toHaveText('Settings');
  const trail = page.getByRole('navigation', { name: 'Breadcrumb', exact: true });
  await expect(trail.getByRole('listitem')).toHaveText(['demo', 'Settings', 'Branch protection']);
  await expect(trail.locator('span[aria-current=page]')).toHaveText('Branch protection');
  await expect(trail.getByRole('link')).toHaveCount(1);
  await trail.getByRole('link', { name: 'demo', exact: true }).click();
  await expect(page).toHaveURL('/alice/demo');
  await expect(page.locator('.file-table')).toBeVisible();
});

test('issue details show creation metadata and independent discussion actions', async ({ page }) => {
  await login(page);
  for (const [title, description] of [
    ['Title only', ''], ['Whitespace description', ' \n\t '], ['With description', '**Rendered body**'],
  ]) {
    await page.goto('/alice/demo/issues/new');
    await expect(page.locator('html')).toHaveAttribute('data-hydrated', 'true');
    await page.getByLabel('Title', { exact: true }).fill(title);
    if (description) await fillMarkdown(page, 'textarea[name=description]', description);
    await page.getByRole('button', { name: 'Create issue', exact: true }).click();
    await expect(page).toHaveURL(/\/issues\/\d+$/);
    const heading = page.locator('.issue-page-heading');
    await expect(heading.getByRole('heading', { name: new RegExp(title) })).toBeVisible();
    await expect(heading.getByRole('link', { name: 'Edit', exact: true })).toBeVisible();
    await expect(page.getByText('Opened by Alice', { exact: false })).toHaveCount(0);
    await expect(page.getByRole('link', { name: 'Create pull request', exact: true })).toHaveCount(0);
    await expect(page.getByRole('complementary', { name: 'Issue details' })).toContainText('Unassigned');
    await expect(page.locator('.mr-timeline > li')).toHaveCount(0);
    const card = page.locator('.discussion-description');
    await expect(card.locator('header strong')).toHaveText('Alice');
    await expect(card.locator('header time')).toHaveAttribute('datetime', /T.*Z$/);
    if (description.trim()) {
      await expect(card.locator('.markdown-body strong')).toHaveText('Rendered body');
    } else {
      await expect(card.getByText('No description provided.', { exact: true })).toBeVisible();
    }
  }
  const actions = page.locator('.issue-workspace .form-actions');
  const addComment = actions.getByRole('button', { name: 'Add comment', exact: true });
  const close = actions.getByRole('button', { name: 'Close issue', exact: true });
  for (const width of [1440, 320]) {
    await page.setViewportSize({ width, height: 900 });
    const title = (await page.locator('.issue-page-heading h1').boundingBox())!;
    const edit = (await page.locator('.issue-page-heading').getByRole('link', { name: 'Edit', exact: true }).boundingBox())!;
    expect(edit.x).toBeGreaterThanOrEqual(title.x + title.width);
    const cardHeader = page.locator('.discussion-description header');
    const author = (await cardHeader.locator('strong').boundingBox())!;
    const creationTime = (await cardHeader.locator('time').boundingBox())!;
    expect(creationTime.y + creationTime.height / 2).toBeCloseTo(author.y + author.height / 2, 0);
    const commentButton = (await addComment.boundingBox())!;
    const closeButton = (await close.boundingBox())!;
    expect(closeButton.y).toBeCloseTo(commentButton.y, 0);
    expect(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth)).toBe(true);
  }
  await expect(page.locator('textarea[name=body]')).toHaveValue('');
  await close.click();
  await expect(page.locator('.issue-page-heading span.status-badge[data-state=closed][data-tone=neutral]')).toHaveText('Closed');
  await actions.getByRole('button', { name: 'Reopen issue', exact: true }).click();
  await expect(page.locator('.issue-page-heading span.status-badge[data-state=open][data-tone=passed]')).toHaveText('Open');
  await expect(page.locator('.mr-timeline .mr-event-heading > span')).toHaveText(['reopen', 'close']);
  await fillMarkdown(page, 'textarea[name=body]', 'Discussion comment');
  await addComment.click();
  const entry = page.locator('.mr-timeline > li').filter({ hasText: 'Discussion comment' });
  await expect(entry.locator('.mr-comment')).toHaveText('Discussion comment');
  const commentHeading = entry.locator('.mr-event-heading');
  await expect(commentHeading.locator('strong')).toHaveText('Alice');
  await expect(commentHeading.locator('time')).toHaveAttribute('datetime', /T.*Z$/);
  await expect(commentHeading.locator('time')).toHaveAttribute('data-relative-time', '');
  await expect(commentHeading.locator('span')).toHaveCount(0);
  for (const width of [1440, 320]) {
    await page.setViewportSize({ width, height: 900 });
    const author = (await commentHeading.locator('strong').boundingBox())!;
    const time = (await commentHeading.locator('time').boundingBox())!;
    const gap = time.x - author.x - author.width;
    expect(gap).toBeGreaterThanOrEqual(0);
    expect(gap).toBeLessThan(24);
    expect(time.y + time.height / 2).toBeCloseTo(author.y + author.height / 2, 0);
  }
});

test('repository creation forms share the release form width at desktop and narrow sizes', async ({ page }) => {
  await login(page);
  for (const section of ['issues', 'merge-requests', 'releases']) {
    await page.goto('/alice/demo/' + section + '/new');
    const form = page.locator('main form.repository-form');
    const fields = section === 'releases'
      ? ['input[name=title]', 'textarea[name=body]']
      : ['input[name=title]', '.markdown-editor', '.markdown-editor-toolbar'];
    for (const [width, max] of [[1440, 720], [1600, 760], [320, 720]]) {
      await page.setViewportSize({ width, height: 900 });
      const available = await page.locator('main').evaluate(element => {
        const style = getComputedStyle(element);
        return element.clientWidth - parseFloat(style.paddingLeft) - parseFloat(style.paddingRight);
      });
      const expected = Math.min(available, max);
      await expect(form).toBeVisible();
      expect((await form.boundingBox())!.width).toBeCloseTo(expected, 0);
      for (const field of fields) {
        await expect(form.locator(field)).toBeVisible();
        expect((await form.locator(field).boundingBox())!.width).toBeCloseTo(expected, 0);
      }
      expect(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth)).toBe(true);
    }
  }
});

for (const width of [320, 390, 900, 1440]) {
  test(`repository navigation, menus and file finder at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height: 1000 });
    await login(page);
    for (const [path, active] of [
      ['', 'Code'], ['/issues?assigned=me', 'Issues'], ['/merge-requests?mine=author', 'Pull requests'],
      ['/pipelines?tab=events', 'Actions'], ['/releases', 'Code'], ['/settings/variables', 'Settings'],
    ]) {
      await page.goto('/alice/demo' + path);
      await expect(page.locator('.repository-tabs a[aria-current]')).toHaveAccessibleName(active);
      await expect(page.locator('.repository-tabs a .nav-label')).toHaveText(['Code', 'Issues', 'Pull requests', 'Actions', 'Settings']);
      await expect(page.locator('#app-sidebar')).toHaveCount(path ? 1 : 0);
      expect(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth)).toBe(true);
    }
    await page.goto('/alice/demo');
    await expect(page.locator('.readme-preview')).toContainText('README.md');
    await page.keyboard.press('t');
    await expect(page.locator('[data-file-query]')).toBeFocused();
    const panel = (await page.locator('.file-finder-panel').boundingBox())!;
    expect(panel.x).toBeGreaterThanOrEqual(20);
    expect(panel.x + panel.width).toBeLessThanOrEqual(width - 20);
    expect(panel.y).toBeGreaterThanOrEqual(0);
    expect(panel.y + panel.height).toBeLessThanOrEqual(1000);
    await page.locator('[data-file-query]').fill('README');
    await expect(page.locator('[data-file-result]:visible')).toHaveCount(1);
    await page.keyboard.press('t');
    await expect(page.locator('[data-file-query]')).toHaveValue('READMEt');
    await page.keyboard.press('Escape');
    await expect(page.locator('[data-file-finder]')).not.toHaveAttribute('open', '');
    await expect(page.locator('[data-file-finder] > summary')).toBeFocused();
    await expect(page.locator('#app-sidebar, [data-sidebar-open], [data-sidebar-collapse]')).toHaveCount(0);
    await page.locator('.global-navigation > summary').click();
    await expect(page.locator('.global-navigation nav')).toBeVisible();
    await expect(page.locator('.global-navigation nav .nav-label').first()).toBeVisible();
    await page.keyboard.press('Escape');
    await expect(page.locator('.global-navigation > summary')).toBeFocused();
    await page.locator('.repository-tabs').getByRole('link', { name: 'Issues', exact: true }).click();
    await expect(page.locator('#app-sidebar')).toHaveCount(1);
    if (width <= 900) {
      await page.getByRole('button', { name: 'Open navigation', exact: true }).click();
      await expect(page.locator('#app-sidebar')).toHaveAttribute('aria-modal', 'true');
      await page.keyboard.press('Escape');
      await expect(page.getByRole('button', { name: 'Open navigation', exact: true })).toBeFocused();
    }
  });
}

test('latest commit Actions status opens its workflow list and links to run details', async ({ page }) => {
  await login(page);
  await page.goto('/alice/demo');
  await expect(page.locator('html')).toHaveAttribute('data-hydrated', 'true');
  const subject = page.locator('.commit-subject');
  const trigger = page.locator('.commit-actions > summary');
  const panel = page.locator('.commit-actions-panel');
  await expect(trigger).toHaveAccessibleName('Actions · Failed · 1 of 2 passed');
  for (const width of [320, 601, 1280]) {
    await page.setViewportSize({ width, height: 900 });
    const messageBounds = (await subject.boundingBox())!;
    const triggerBounds = (await trigger.boundingBox())!;
    const gap = triggerBounds.x - (messageBounds.x + messageBounds.width);
    expect(gap).toBeGreaterThanOrEqual(0);
    expect(gap).toBeLessThanOrEqual(8);
    expect(Math.abs(triggerBounds.y + triggerBounds.height / 2 - (messageBounds.y + messageBounds.height / 2))).toBeLessThan(1);
    await trigger.focus();
    await page.keyboard.press('Enter');
    await expect(panel).toBeVisible();
    await expect(panel.getByRole('link', { name: 'Build and package Passed' })).toBeVisible();
    const bounds = (await panel.boundingBox())!;
    expect(bounds.x).toBeGreaterThanOrEqual(0);
    expect(bounds.x + bounds.width).toBeLessThanOrEqual(width);
    const triggerCenter = triggerBounds.x + triggerBounds.width / 2;
    expect(triggerCenter).toBeGreaterThanOrEqual(bounds.x);
    expect(triggerCenter).toBeLessThanOrEqual(bounds.x + bounds.width);
    await page.keyboard.press('Escape');
    await expect(panel).toBeHidden();
    await expect(trigger).toBeFocused();
  }
  await trigger.click();
  await page.locator('h1').click();
  await expect(panel).toBeHidden();
  await trigger.click();
  await panel.getByRole('link', { name: 'Lint Failed' }).click();
  await expect(page).toHaveURL(/\/alice\/demo\/pipelines\/2$/);
  await expect(page.getByRole('heading', { name: 'Lint', exact: true })).toBeVisible();
  await page.locator('.repository-tabs').getByRole('link', { name: 'Actions', exact: true }).click();
  const status = page.getByRole('combobox', { name: 'Status', exact: true });
  await page.getByLabel('Branch', { exact: true }).fill('master');
  await status.selectOption('success');
  await page.getByRole('button', { name: 'Filter', exact: true }).click();
  const sidebar = page.locator('#app-sidebar');
  const views = page.getByRole('navigation', { name: 'Actions views', exact: true });
  const workflows = sidebar.getByRole('navigation', { name: 'Workflows in this view', exact: true });
  await expect(workflows.getByRole('link')).toHaveText(['Build and package']);
  await expect(views.getByRole('link')).toHaveText(['Runs', 'Trigger events', 'Variables']);
  await expect(sidebar.getByRole('link')).toHaveText(['All workflows', 'Build and package']);
  await workflows.getByRole('link', { name: 'Build and package', exact: true }).click();
  await expect(page.getByLabel('Workflow file', { exact: true })).toHaveValue('.github/workflows/build.yml');
  await expect(page.getByLabel('Branch', { exact: true })).toHaveValue('master');
  await expect(status).toHaveValue('success');
  expect(Object.fromEntries(new URL(page.url()).searchParams)).toEqual({
    tab: 'runs', workflow: '.github/workflows/build.yml', status: 'success', branch: 'master',
  });
  const actions = page.getByRole('navigation', { name: 'Repository navigation' })
    .getByRole('link', { name: 'Actions', exact: true });
  const currentView = views.locator('[aria-current="page"]');
  const manage = page.getByRole('link', { name: 'Manage variables', exact: true });
  for (const width of [1280, 320]) {
    await page.setViewportSize({ width, height: 900 });
    await views.getByRole('link', { name: 'Trigger events', exact: true }).click();
    await expect(currentView).toHaveText('Trigger events');
    await expect(sidebar.getByRole('link')).toHaveCount(0);
    if (width === 1280) await expect(sidebar).toBeVisible();

    await views.getByRole('link', { name: 'Variables', exact: true }).click();
    await expect(page).toHaveURL(/\/alice\/demo\/pipelines\?tab=variables$/);
    await expect(currentView).toHaveText('Variables');
    await expect(actions).toHaveAttribute('aria-current', 'page');
    await expect(sidebar).toHaveCount(0);
    await expect(page.getByRole('button', { name: 'Open navigation', exact: true })).toHaveCount(0);
    const variables = page.getByRole('list', { name: 'Repository variables' });
    await expect(variables.getByRole('heading', { name: 'REGION', exact: true })).toBeVisible();
    await expect(variables.locator('code')).toHaveJSProperty(
      'textContent', 'eu-west-1\n  <region> & edge\n' + 'x'.repeat(256),
    );
    await expect(variables.locator('time')).toHaveAttribute('datetime', '2026-11-19T12:00:00Z');
    await expect(manage).toHaveAttribute('href', '/alice/demo/settings/variables');
    expect(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth)).toBe(true);

    await views.getByRole('link', { name: 'Runs', exact: true }).click();
    await expect(currentView).toHaveText('Runs');
    if (width === 320) {
      await page.getByRole('button', { name: 'Open navigation', exact: true }).click();
    }
    await workflows.getByRole('link', { name: 'Lint', exact: true }).click();
    await expect(page.getByLabel('Workflow file', { exact: true })).toHaveValue('.github/workflows/lint.yml');
    await expect(page.getByRole('link', { name: '#2 · Lint', exact: true })).toBeVisible();
  }
});

test('file finder follows its trigger through resizing and scrolling with a long file list', async ({ page }) => {
  await login(page);
  await page.goto('/alice/demo?rev=moondiff-paged-base');
  await page.keyboard.press('t');
  const finder = page.locator('[data-file-finder]');
  const panel = finder.locator('.file-finder-panel');
  const query = finder.locator('[data-file-query]');
  await expect(query).toBeFocused();
  await expect(finder.locator('[data-file-result]')).toHaveCount(107);
  for (const [width, height] of [[2560, 1000], [1440, 700], [900, 700], [390, 700], [320, 360], [390, 360]]) {
    await page.setViewportSize({ width, height });
    const trigger = (await finder.locator('summary').boundingBox())!;
    const bounds = (await panel.boundingBox())!;
    expect(bounds.x).toBeGreaterThanOrEqual(20);
    expect(bounds.x + bounds.width).toBeLessThanOrEqual(width - 20);
    expect(bounds.y).toBeGreaterThanOrEqual(6);
    expect(bounds.y + bounds.height).toBeLessThanOrEqual(height - 6);
    expect(bounds.y >= trigger.y + trigger.height || bounds.y + bounds.height <= trigger.y).toBe(true);
    await query.click();
    await expect(finder.locator('[data-file-result]').first()).toBeInViewport();
    expect(await panel.evaluate(element => element.scrollHeight > element.clientHeight)).toBe(true);
    await panel.evaluate(element => { element.scrollTop = element.scrollHeight; });
    await expect(finder.locator('[data-file-result]').last()).toBeInViewport();
    await panel.evaluate(element => { element.scrollTop = 0; });
  }
  await page.setViewportSize({ width: 1440, height: 700 });
  // The panel stays attached to the moving trigger. Scrolling may legitimately flip
  // it to the other side once a fallback remembered from a smaller viewport stops fitting.
  const gapToTrigger = async () => {
    const trigger = (await finder.locator('summary').boundingBox())!;
    const bounds = (await panel.boundingBox())!;
    return Math.round(bounds.y >= trigger.y + trigger.height
      ? bounds.y - (trigger.y + trigger.height)
      : trigger.y - (bounds.y + bounds.height));
  };
  expect(await gapToTrigger()).toBe(6);
  const triggerBefore = (await finder.locator('summary').boundingBox())!;
  await page.evaluate(() => window.scrollBy(0, 30));
  await expect.poll(async () => Math.round((await finder.locator('summary').boundingBox())!.y)).toBe(Math.round(triggerBefore.y - 30));
  await expect.poll(gapToTrigger).toBe(6);
  await page.locator('h1').click();
  await expect(finder).not.toHaveAttribute('open', '');
});

test('title search shortcut and URL filters survive history navigation', async ({ page }) => {
  await login(page);
  await page.goto('/alice/demo/issues?status=closed&assigned=me&q=missing');
  await page.keyboard.press('/');
  await expect(page.locator('[name=q]')).toBeFocused();
  await page.keyboard.press('t');
  await expect(page.locator('[name=q]')).toHaveValue('t');
  await page.getByRole('button', { name: 'Filter', exact: true }).click();
  await expect(page).toHaveURL(/status=closed.*q=t.*assigned=me/);
  await expect(page.locator('html')).not.toHaveAttribute('aria-busy', 'true');
  await page.locator('.repository-tabs').getByRole('link', { name: 'Code', exact: true }).click();
  await expect(page).toHaveURL(/alice\/demo$/);
  await expect(page.locator('html')).not.toHaveAttribute('aria-busy', 'true');
  await page.goBack();
  await expect(page.locator('[name=q]')).toHaveValue('t');
  await expect(page.locator('[name=assigned]')).toHaveValue('me');
});

test('Markdown preview and code preserve exact clipboard contents and line links', async ({ page }) => {
  await login(page);
  await page.context().grantPermissions(['clipboard-read', 'clipboard-write']);
  await page.goto('/alice/demo/blob/master/README.md');
  await expect(page.locator('[data-file-preview]')).toBeVisible();
  await expect(page.locator('[data-file-code]')).toBeHidden();
  const source = await page.locator('[data-file-source]').textContent();
  await page.getByRole('button', { name: 'Copy text', exact: true }).click();
  expect(await page.evaluate(() => navigator.clipboard.readText())).toBe(source);
  await page.getByRole('button', { name: 'Copy path', exact: true }).click();
  expect(await page.evaluate(() => navigator.clipboard.readText())).toBe('README.md');
  await page.getByRole('button', { name: 'Code', exact: true }).click();
  await expect(page.locator('[data-file-code]')).toBeVisible();
  await expect(page.locator('.moonhub-file-view')).toBeVisible();
  await page.goto('/alice/demo/blob/master/README.md#L1');
  await expect(page.locator('[data-file-code]')).toBeVisible();
  await expect(page.locator('[data-file-preview]')).toBeHidden();
});

async function expectSourceLines(page: Page, start: number, end = start) {
  await expect(page.locator('[data-file-code]')).toBeVisible();
  await expect(page.locator('[data-file-preview]')).toBeHidden();
  await expect(page.getByRole('button', { name: 'Code', exact: true })).toHaveAttribute('aria-pressed', 'true');
  const lines = page.locator('moonhub-file-view [data-line][data-selected-line]');
  await expect.poll(() => lines.evaluateAll(nodes => nodes.map(node => Number(node.getAttribute('data-line')))))
    .toEqual(Array.from({ length: end - start + 1 }, (_, i) => start + i));
  await expect(lines.first()).toBeInViewport();
  await expect(lines.last()).toBeInViewport();
}

for (const width of [390, 1440]) {
  test(`Preview source links reveal, select and scroll code without requests at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height: 900 });
    await login(page);
    await page.goto('/alice/demo/blob/preview-line-links/line-links.md');
    await expect(page.locator('html')).toHaveAttribute('data-hydrated', 'true');
    await expect(page.locator('.moonhub-file-view')).toBeAttached();
    const url = page.url();
    const requests: string[] = [];
    page.on('request', request => {
      if (request.isNavigationRequest() || request.headers()['accept'] === 'application/vnd.moonhub.page+json') requests.push(request.url());
    });
    await page.evaluate(() => {
      (window as any).uxDocument = document;
      (window as any).uxHashChanges = [];
      window.addEventListener('hashchange', event => (window as any).uxHashChanges.push([event.oldURL, event.newURL]));
    });
    const changes: string[][] = [];
    for (const [label, hash, start, end] of [
      ['Near source', '#L2', 2, 2],
      ['Distant source', '#L180', 180, 180],
      ['Source range', '#L180-L183', 180, 183],
    ] as const) {
      // Repeat the same fragment after manually returning to Preview.
      for (let click = 0; click < 2; click++) {
        await page.getByRole('button', { name: 'Preview', exact: true }).click();
        await expect(page.locator('[data-file-code]')).toBeHidden();
        const oldURL = page.url();
        await page.locator('[data-file-preview]').getByRole('link', { name: label, exact: true }).click();
        await expect(page).toHaveURL(url + hash);
        await expectSourceLines(page, start, end);
        changes.push([oldURL, url + hash]);
      }
    }
    expect(await page.evaluate(() => (window as any).uxHashChanges)).toEqual(changes);
    expect(await page.evaluate(() => (window as any).uxDocument === document)).toBe(true);
    expect(requests).toEqual([]);
  });
}

test('direct source URLs, native hash history and ordinary anchors retain the document', async ({ page }) => {
  await login(page);
  for (const [hash, start, end] of [['#L180', 180, 180], ['#L180-L183', 180, 183], ['#L2', 2, 2]] as const) {
    await page.goto('/alice/demo/blob/preview-line-links/line-links.md' + hash);
    await expectSourceLines(page, start, end);
  }
  const url = page.url().split('#')[0];
  const requests: string[] = [];
  page.on('request', request => {
    if (request.isNavigationRequest() || request.headers()['accept'] === 'application/vnd.moonhub.page+json') requests.push(request.url());
  });
  await page.evaluate(() => {
    (window as any).uxDocument = document;
    (window as any).uxHashChanges = [];
    window.addEventListener('hashchange', event => (window as any).uxHashChanges.push([event.oldURL, event.newURL, event.isTrusted]));
  });
  await page.getByRole('button', { name: 'Preview', exact: true }).click();
  await page.locator('[data-file-preview]').getByRole('link', { name: 'Distant source', exact: true }).click();
  await expectSourceLines(page, 180);
  await page.getByRole('button', { name: 'Preview', exact: true }).click();
  await page.goBack();
  await expect(page).toHaveURL(url + '#L2');
  await expectSourceLines(page, 2);
  await page.getByRole('button', { name: 'Preview', exact: true }).click();
  await page.goForward();
  await expect(page).toHaveURL(url + '#L180');
  await expectSourceLines(page, 180);
  expect(await page.evaluate(() => (window as any).uxHashChanges)).toEqual([
    [url + '#L2', url + '#L180', false],
    [url + '#L180', url + '#L2', true],
    [url + '#L2', url + '#L180', true],
  ]);
  await page.getByRole('button', { name: 'Preview', exact: true }).click();
  await page.locator('[data-file-preview]').getByRole('link', { name: 'Back to top', exact: true }).click();
  await expect(page).toHaveURL(url + '#main-content');
  await expect(page.locator('[data-file-preview]')).toBeVisible();
  await expect(page.locator('[data-file-code]')).toBeHidden();
  await expect(page.locator('#main-content')).toBeFocused();
  await expect(page.locator('#main-content')).toBeInViewport();
  expect(await page.evaluate(() => (window as any).uxDocument === document)).toBe(true);
  expect(requests).toEqual([]);
});

test('pull request creation and review use existing fields, SHA comparisons and independent references', async ({ page }) => {
  await login(page);
  await page.goto('/alice/demo/issues/new');
  await page.getByLabel('Title', { exact: true }).fill('Issue for pull request association');
  await page.getByRole('button', { name: 'Create issue', exact: true }).click();
  await expect(page).toHaveURL(/issues\/\d+$/);
  const issueURL = new URL(page.url());
  const issueNumber = issueURL.pathname.split('/').at(-1)!;
  await page.goto('/alice/demo/merge-requests/new');
  expect(await page.locator('.mr-branch-fields select').evaluateAll(fields => fields.map(field => field.getAttribute('name')))).toEqual(['target', 'source']);
  await page.getByLabel('Base branch', { exact: true }).selectOption('moondiff-base');
  await page.getByLabel('Compare branch', { exact: true }).selectOption('review-feature');
  await page.getByLabel('Title', { exact: true }).fill('Repository UX review');
  await fillMarkdown(page, 'textarea[name=description]', 'Review !1 and #1 independently.');
  await page.getByLabel('Related issue number (optional)', { exact: true }).fill(issueNumber);
  await page.getByRole('combobox', { name: 'Creation mode', exact: true }).selectOption('on');
  await page.getByRole('button', { name: 'Create pull request', exact: true }).click();
  await expect(page).toHaveURL(/merge-requests\/\d+$/);
  const pullRequestURL = new URL(page.url());
  await page.goto(issueURL.href);
  const related = page.getByRole('complementary', { name: 'Issue details' }).getByRole('link', { name: /Repository UX review$/ });
  await expect(related).toHaveAttribute('href', pullRequestURL.pathname);
  await related.click();
  await expect(page).toHaveURL(pullRequestURL.href);
  const pullRequestBadge = page.locator('.mr-branch-row > span.status-badge[data-state][data-tone=neutral]:first-child');
  await expect(pullRequestBadge).toHaveText('Draft');
  await expect(page.locator('.mr-tabs a')).toHaveText(['Conversation 0', 'Commits 1', 'Checks', 'Files changed 1']);
  const mergeBox = page.getByRole('region', { name: 'Merge status' });
  await expect(mergeBox.getByRole('heading', { name: 'Draft pull request', exact: true })).toBeVisible();
  await expect(mergeBox.getByRole('button', { name: 'Ready for review', exact: true })).toBeVisible();
  await expect(page.locator('.mr-sidebar .mr-reviewers')).toBeVisible();
  await page.getByRole('link', { name: 'View checks', exact: true }).click();
  await expect(page).toHaveURL(/tab=checks&base_sha=[a-f0-9]{40}&head_sha=[a-f0-9]{40}&target=[^&]+#pr-checks$/);
  await expect(page.getByRole('region', { name: 'Checks', exact: true })).toBeVisible();
  await expect(page.locator('.mr-tabs .pr-tab-count')).toHaveText(['0', '1', '1']);
  // The checks anchor already displays a composer. Wait for its replacement
  // before editing so a late navigation cannot tear down the targeted editor.
  await page.getByRole('link', { name: /^Conversation/ }).click();
  await expect(page).toHaveURL(/tab=discussion&base_sha=[a-f0-9]{40}&head_sha=[a-f0-9]{40}&target=[^&]+$/);
  await expect(page.locator('html')).not.toHaveAttribute('aria-busy', 'true');
  await expect(page.locator('.review-composer .CodeMirror')).toBeVisible();
  await fillMarkdown(page, '.mr-review-form textarea[name=body]', 'Draft review survives tab navigation');
  await page.getByRole('link', { name: /^Files changed(?: \d+)?$/ }).click();
  await expect(page.locator('dialog#mr-review-form')).not.toBeVisible();
  await expect(page.locator('.structured-toolbar')).toHaveCount(1);
  await expect(page.getByRole('button', { name: 'Token', exact: true })).toHaveAttribute('aria-pressed', 'true');
  await page.getByRole('link', { name: /^Conversation(?: \d+)?$/ }).click();
  const composer = page.locator('.review-composer');
  await expect(composer.locator('textarea[name=body]')).toHaveValue('Draft review survives tab navigation');
  await expect(composer.locator('select')).toHaveCount(0);
  const submitReview = composer.getByRole('button', { name: 'Comment', exact: true });
  await fillMarkdown(page, '.mr-review-form textarea[name=body]', 'A single conversation comment');
  await submitReview.click();
  await expect(page.locator('.mr-tabs .pr-tab-count')).toHaveText(['1', '1', '1']);
  await expect(page.locator('.pr-conversation-timeline .discussion-comment > .mr-comment')).toHaveText(['A single conversation comment']);
  await page.locator('.mr-feedback-card .inline-comment-menu > summary').click();
  if (process.env.MOONHUB_SCREENSHOT_DIR) await page.screenshot({ path: process.env.MOONHUB_SCREENSHOT_DIR + '/timeline-menu.png' });
  await page.getByRole('button', { name: 'Delete comment', exact: true }).click();
  await expect(page.locator('.mr-tabs .pr-tab-count')).toHaveText(['0', '1', '1']);
  await expect(page.locator('.pr-conversation-timeline')).toContainText('Comment deleted.');
  for (const width of [1440, 390, 320]) {
    await page.setViewportSize({ width, height: 1000 });
    const badgeBox = (await pullRequestBadge.boundingBox())!;
    const summaryBox = (await page.locator('.mr-branch-summary').boundingBox())!;
    if (width > 600) {
      expect(badgeBox.x).toBeLessThan(summaryBox.x);
    } else {
      expect(summaryBox.y).toBeGreaterThanOrEqual(badgeBox.y + badgeBox.height - 1);
    }
    await expect(page.locator('.mr-sidebar h2')).toHaveText(['Reviewers', 'Assignee', 'Notifications', 'Related issue']);
    await expect(page.locator('a.back-link, [data-copy-reference]')).toHaveCount(0);
    expect(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth)).toBe(true);
  }
  await page.getByRole('button', { name: 'Close pull request', exact: true }).click();
  await expect(pullRequestBadge).toHaveText('Closed');
  await page.getByRole('button', { name: 'Reopen pull request', exact: true }).click();
  await expect(pullRequestBadge).toHaveText('Draft');
  const notifications = page.getByRole('region', { name: 'Notifications' });
  await notifications.getByRole('button', { name: 'Unsubscribe from updates', exact: true }).click();
  await expect(notifications.getByRole('button', { name: 'Subscribe to updates', exact: true })).toBeVisible();
  await page.getByRole('button', { name: 'Close pull request', exact: true }).click();
  await expect(pullRequestBadge).toHaveText('Closed');
  await page.locator('.repository-tabs').getByRole('link', { name: /Pull requests/ }).click();
  await expect(page).toHaveURL(/merge-requests$/);
  const statusTabs = page.getByRole('navigation', { name: 'Pull request status' });
  const search = page.getByRole('searchbox', { name: 'Search', exact: true });
  const sort = page.getByRole('combobox', { name: 'Sort', exact: true });
  await search.fill('review-feature');
  await sort.selectOption('updated');
  await page.getByRole('button', { name: 'Filter', exact: true }).click();
  await expect(statusTabs.getByRole('link')).toHaveText(['open 0', 'merged 0', 'closed 1']);
  await statusTabs.getByRole('link', { name: 'closed 1' }).click();
  await expect(statusTabs.getByRole('link', { name: 'closed 1' })).toHaveAttribute('aria-current', 'page');
  await expect(search).toHaveValue('review-feature');
  await expect(sort).toHaveValue('updated');
  await expect(page.getByRole('link', { name: 'Repository UX review', exact: true })).toBeVisible();
});

test('release cards render safe Markdown and keep native asset lists collapsible', async ({ page }) => {
  await login(page);
  await page.goto('/alice/demo/releases/new');
  const tag = `ux-${Date.now()}`;
  await page.getByLabel('Version tag', { exact: true }).fill(tag);
  await page.getByLabel('Title', { exact: true }).fill('UX release');
  await page.getByLabel('Release notes', { exact: true }).fill('## Changes\n\n**Ready**\n\n<script>window.releaseExecuted=true</script>');
  await page.getByRole('button', { name: 'Create draft', exact: true }).click();
  await expect(page).toHaveURL(/releases\/\d+$/);
  await expect(page.locator('.release-notes strong')).toHaveText('Ready');
  expect(await page.evaluate(() => (window as any).releaseExecuted)).toBeUndefined();
  await page.locator('.release-assets > summary').click();
  await expect(page.locator('.release-assets ul')).toBeHidden();
  await page.getByRole('button', { name: 'Publish release', exact: true }).click();
  await expect(page.locator('.page-heading > span.status-badge[data-state=published][data-tone=passed]')).toHaveText('Published');
  await page.locator('main').getByRole('link', { name: 'Releases', exact: true }).click();
  await expect(page.locator('.release-row').filter({ hasText: tag }).locator('strong')).toHaveText('Ready');
  await page.locator('.repository-tabs').getByRole('link', { name: 'Code', exact: true }).click();
  const summary = page.locator('.repository-releases');
  await expect(summary.getByRole('link', { name: 'UX release', exact: true })).toBeVisible();
  await expect(summary).toContainText(tag);
  await expect(summary.locator('span.status-badge.latest-release[data-state=latest][data-tone=passed]')).toHaveText('Latest');
  await expect(summary.locator('time')).toHaveAttribute('datetime', /T.*Z$/);
  await summary.getByRole('link', { name: 'UX release', exact: true }).click();
  await expect(page.locator('.repository-releases')).toHaveCount(0);
});

test('repository code controls and native line anchors work without JavaScript', async ({ page, browser }) => {
  await login(page);
  const context = await browser.newContext({ javaScriptEnabled: false, storageState: await page.context().storageState() });
  const native = await context.newPage();
  await native.goto(new URL('/alice/demo', page.url()).href);
  await expect(native.locator('#app-sidebar, [data-sidebar-open], [data-sidebar-collapse]')).toHaveCount(0);
  await native.locator('[data-file-finder] > summary').click();
  for (const width of [320, 390, 900, 1440]) {
    await native.setViewportSize({ width, height: 1000 });
    await expect(native.locator('.repository-releases')).toBeVisible();
    const panel = (await native.locator('.file-finder-panel').boundingBox())!;
    expect(panel.x).toBeGreaterThanOrEqual(20);
    expect(panel.x + panel.width).toBeLessThanOrEqual(width - 20);
    expect(await native.evaluate(() => document.documentElement.scrollWidth <= innerWidth)).toBe(true);
    if (width <= 900) {
      const rail = (await native.locator('.repository-releases').boundingBox())!;
      const readme = (await native.locator('.readme-preview').boundingBox())!;
      expect(rail.y).toBeGreaterThan(readme.y + readme.height);
    }
  }
  await native.locator('[data-file-finder] > summary').click();
  const history = native.locator('.commit-history');
  const summary = native.locator('.global-navigation > summary');
  const scrim = native.locator('.global-navigation > .global-navigation-scrim');
  await summary.click();
  await expect(scrim).toBeVisible();
  await expect(native.locator('html')).toHaveCSS('overflow', 'hidden');
  const link = (await history.boundingBox())!;
  await scrim.click({ position: { x: link.x + link.width / 2, y: link.y + link.height / 2 } });
  await expect(native).toHaveURL(/\/alice\/demo$/);
  await summary.click();
  await expect(scrim).toBeHidden();
  await expect(native.locator('html')).not.toHaveCSS('overflow', 'hidden');
  await history.click();
  await expect(native.locator('main')).toContainText('Commits');
  for (const width of [1280, 1440, 320]) {
    await native.setViewportSize({ width, height: 900 });
    const summary = native.locator('.repo-clone > summary');
    const clone = native.locator('.repo-clone-panel');
    await summary.click();
    await expect(clone.getByLabel('Clone with SSH')).toHaveValue('ssh://git@ssh.example.test:2222/alice/demo.git');
    const panel = (await clone.boundingBox())!;
    expect(panel.x).toBeGreaterThanOrEqual(20);
    expect(panel.x + panel.width).toBeLessThanOrEqual(width - 20);
    expect(panel.y).toBeGreaterThanOrEqual(0);
    expect(panel.y + panel.height).toBeLessThanOrEqual(900);
    await summary.click();
    await expect(clone).toBeHidden();
  }
  await native.goBack();
  await native.locator('[data-file-finder] > summary').click();
  await native.getByRole('searchbox', { name: 'Find a file' }).fill('readme');
  await native.getByRole('button', { name: 'Search files', exact: true }).click();
  await native.locator('[data-file-result]').getByRole('link', { name: 'README.md', exact: true }).click();
  await expect(native.locator('[data-file-preview]')).toBeVisible();
  await native.getByRole('link', { name: 'Line 1', exact: true }).click();
  await expect(native).toHaveURL(/#L1$/);
  await native.locator('.global-navigation > summary').click();
  await expect(native.locator('.global-navigation nav')).toBeVisible();
  await native.locator('.global-navigation > summary').click();
  await expect(native.locator('.global-navigation nav')).toBeHidden();
  await context.close();
});

for (const width of [320, 390, 900, 1440]) {
  test(`Code commit links and root release summary at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height: 1000 });
    await login(page);
    await page.goto('/alice/demo');
    await expect(page.locator('[data-sidebar-open], #app-sidebar')).toHaveCount(0);
    await expect(page.locator('.code-toolbar').getByRole('link', { name: 'History', exact: true })).toHaveCount(0);
    const summary = page.locator('.commit-summary');
    const history = summary.getByRole('link', { name: '1 commit', exact: true });
    await expect(history).toHaveAttribute('href', '/alice/demo/commits?rev=master');
    const links = await summary.locator('a[href*="/commit/"]').evaluateAll(links => links.map(a => a.getAttribute('href')));
    expect(links).toHaveLength(2);
    expect(links[0]).toBe(links[1]);
    expect(links[0]).toMatch(/\/commit\/[a-f0-9]{40}$/);
    const summaryBounds = (await summary.boundingBox())!, historyBounds = (await history.boundingBox())!;
    expect(historyBounds.x + historyBounds.width).toBeCloseTo(summaryBounds.x + summaryBounds.width - 17, 0);
    expect(historyBounds.y).toBeLessThan((await page.locator('.file-table').boundingBox())!.y);
    const release = page.locator('.repository-releases');
    await expect(release.getByRole('link', { name: 'View all releases' })).toHaveAttribute('href', '/alice/demo/releases');
    const rail = (await release.boundingBox())!, main = (await page.locator('.repository-files').boundingBox())!;
    if (width > 900) {
      expect(rail.width).toBe(296);
      expect(rail.x - main.x - main.width).toBe(32);
    } else {
      expect(rail.y).toBeGreaterThan((await page.locator('.readme-preview').boundingBox())!.y + (await page.locator('.readme-preview').boundingBox())!.height);
    }
    await history.click();
    await expect(page).toHaveURL(/commits\?rev=master$/);
    await expect(page.locator('.repository-releases, #app-sidebar')).toHaveCount(0);
    // The URL can change before the SPA finishes mounting the new page.
    await expect(page.locator('html')).not.toHaveAttribute('aria-busy');
    await page.goBack();
    await expect(page).toHaveURL('/alice/demo');
    await expect(release).toBeVisible();
    // The branch has a slash and a same-named tag pointing at a different commit.
    for (const [label, chosen, count] of [
      ['Branch: feature/context', 'refs/heads/feature/context', '2 commits'],
      ['Tag: feature/context', 'refs/tags/feature/context', '1 commit'],
    ]) {
      await page.locator('.branch-picker > summary').click();
      const choice = page.locator('.branch-picker-panel').getByRole('link', { name: label, exact: true });
      await expect(choice).toHaveAttribute('href', '/alice/demo?rev=' + chosen);
      await choice.click();
      await expect(page.locator('.branch-picker > summary')).toHaveText(label);
      await expect(page.locator('.commit-history')).toHaveAttribute('href', '/alice/demo/commits?rev=' + chosen);
      await expect(page.locator('.commit-history')).toHaveText(count);
      const commit = (await summary.locator('.commit-subject').getAttribute('href'))!;
      expect(commit).toMatch(/^\/alice\/demo\/commit\/[a-f0-9]{40}$/);
      expect(commit === links[0]).toBe(chosen === 'refs/tags/feature/context');
      await expect(release).toHaveCount(1);
      await page.locator('.commit-history').click();
      await expect(page).toHaveURL('/alice/demo/commits?rev=' + chosen);
      await expect(page.locator('.branch-picker > summary')).toHaveText(label);
      await expect(page.locator('main tbody tr a.path').first()).toHaveAttribute('href', commit);
      await expect(page.locator('html')).not.toHaveAttribute('aria-busy');
      await page.goBack();
      await expect(page).toHaveURL('/alice/demo?rev=' + chosen);
      await expect(release).toBeVisible();
    }
    await page.goto('/alice/demo/tree/master/src');
    await expect(release).toHaveCount(0);
    await expect(page.locator('.commit-history')).toHaveAttribute('href', '/alice/demo/commits?rev=master');
    await page.goto('/alice/demo/blob/master/README.md');
    await expect(page.locator('.directory-navigation')).toBeVisible();
    await expect(page.getByRole('link', { name: 'History', exact: true })).toBeVisible();
    await expect(release).toHaveCount(0);
    await page.goto('/alice/empty');
    await expect(page.locator('.commit-summary')).toContainText('No commits yet.');
    await expect(page.locator('.commit-history')).toHaveText('0 commits');
    await expect(page.locator('.repository-releases')).toBeVisible();
    await expect(page.locator('.repo-clone > summary')).toBeVisible();
    await expect(page.locator('.branch-picker, .file-finder, .file-table')).toHaveCount(0);
    const firstPush = page.locator('.repository-first-push');
    await expect(firstPush.getByRole('link', { name: 'SSH keys' })).toHaveAttribute('href', '/-/settings/ssh-keys');
    await expect(firstPush.locator('code')).toHaveText("git push -- 'ssh://git@ssh.example.test:2222/alice/empty.git' 'HEAD:refs/heads/master'");
    await expect(page.locator('a[href*="/empty/commit/"]')).toHaveCount(0);
    await page.locator('.commit-history').click();
    await expect(page.locator('main')).toContainText('No commits.');
    expect(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth)).toBe(true);
  });
}

test('Code and feature sidebars preserve SPA history, collapse preference and drawer focus across Settings', async ({ page }) => {
  await login(page);
  const root = page.locator('html');
  const tabs = page.locator('.repository-tabs');
  const sidebar = page.locator('#app-sidebar');
  const expand = page.getByRole('button', { name: 'Expand sidebar', exact: true });
  await page.goto('/alice/demo/issues');
  await page.getByRole('button', { name: 'Collapse sidebar', exact: true }).click();
  await page.evaluate(() => { (window as any).uxDocument = document; });
  await tabs.getByRole('link', { name: 'Code', exact: true }).click();
  await expect(sidebar).toHaveCount(0);
  await expect(root).toHaveAttribute('data-ui-ready', 'true');
  await expect(root).not.toHaveAttribute('data-sidebar-collapsed');
  expect(await page.evaluate(() => localStorage.getItem('moonhub.sidebar'))).toBe('collapsed');
  await expect(page.locator('main')).toBeFocused();
  await page.locator('.global-navigation > summary').click();
  await expect(page.locator('main')).toHaveAttribute('inert', '');
  await page.keyboard.press('Shift+Tab');
  await expect(page.locator('.global-navigation > summary')).toBeFocused();
  await page.keyboard.press('Shift+Tab');
  await expect(page.locator('.global-navigation nav a').last()).toBeFocused();
  await page.keyboard.press('Escape');
  await expect(page.locator('main')).not.toHaveAttribute('inert');
  await expect(page.locator('.global-navigation > summary')).toBeFocused();
  await page.keyboard.press('/');
  await expect(page.locator('.global-navigation > summary')).toBeFocused();
  await page.keyboard.press('t');
  await expect(page.locator('[data-file-query]')).toBeFocused();
  await page.keyboard.press('Escape');
  await page.goBack();
  await expect(expand).toBeVisible();
  await page.goForward();
  await expect(sidebar).toHaveCount(0);
  await tabs.getByRole('link', { name: 'Issues', exact: true }).click();
  await expect(expand).toBeVisible();
  await tabs.getByRole('link', { name: 'Settings', exact: true }).click();
  const configuration = sidebar.getByRole('link', { name: 'Actions configuration', exact: true });
  await expect(configuration.locator('.nav-label')).toBeVisible();
  await expect(sidebar.locator('[data-sidebar-collapse]')).toHaveCount(0);
  await expect(root).not.toHaveAttribute('data-sidebar-collapsed');
  await configuration.click();
  await expect(page).toHaveURL('/alice/demo/pipelines?tab=settings');
  await expect(page.getByLabel('Run push workflows', { exact: true })).toBeVisible();
  await expect(sidebar.locator('[data-sidebar-collapse]')).toHaveCount(0);
  await sidebar.getByRole('link', { name: 'Secrets and variables', exact: true }).click();
  await page.getByRole('navigation', { name: 'Secrets and variables', exact: true }).getByRole('link', { name: 'Variables', exact: true }).click();
  await expect(page).toHaveURL('/alice/demo/settings/variables');
  await expect(page.getByRole('heading', { name: 'Repository variables', exact: true })).toBeVisible();
  await expect(sidebar.locator('[data-sidebar-collapse]')).toHaveCount(0);
  await expect(root).not.toHaveAttribute('data-sidebar-collapsed');
  await tabs.getByRole('link', { name: 'Issues', exact: true }).click();
  await expect(expand).toBeVisible();
  await page.goBack();
  await expect(page.getByRole('heading', { name: 'Repository variables', exact: true })).toBeVisible();
  await expect(root).not.toHaveAttribute('data-sidebar-collapsed');
  await page.goForward();
  await expect(expand).toBeVisible();
  expect(await page.evaluate(() => (window as any).uxDocument === document)).toBe(true);

  // Pause the module to observe the inline preference script's first paint.
  let loadShell!: () => void;
  const shellReady = new Promise<void>(resolve => { loadShell = resolve; });
  const shellAsset = '**/assets/app-shell-*.mjs';
  await page.route(shellAsset, async route => { await shellReady; await route.continue(); });
  try {
    await page.goto('/alice/demo/pipelines?tab=settings', { waitUntil: 'commit' });
    await expect(page.getByLabel('Run push workflows', { exact: true })).toBeVisible();
    await expect(root).not.toHaveAttribute('data-ui-ready');
    await expect(root).not.toHaveAttribute('data-sidebar-collapsed');
    await expect(configuration.locator('.nav-label')).toBeVisible();
  } finally {
    loadShell();
  }
  await expect(root).toHaveAttribute('data-ui-ready', 'true');
  await expect(root).not.toHaveAttribute('data-sidebar-collapsed');
  expect(await page.evaluate(() => localStorage.getItem('moonhub.sidebar'))).toBe('collapsed');
});


test('deployment environment settings preserve reviewers and escape public configuration', async ({ page }) => {
  await login(page);
  await page.goto('/alice/demo/settings/environments');
  const create = page.locator('form').filter({ has: page.getByRole('button', { name: 'Add environment', exact: true }) });
  await create.getByLabel('Name', { exact: true }).fill('browser-deployment');
  await create.getByLabel('Reviewers (usernames, separated by commas)').fill('alice');
  await create.getByRole('button', { name: 'Add environment', exact: true }).click();
  const target = page.locator('article').filter({ has: page.getByRole('heading', { name: 'browser-deployment', exact: true }) });
  await expect(target).toContainText('Reviewers: alice');
  const variable = target.locator('form').filter({ has: page.getByRole('button', { name: 'Add variable', exact: true }) });
  await variable.getByLabel('Name', { exact: true }).fill('REGION');
  await variable.getByLabel('Value', { exact: true }).fill('<script>window.badDeployment = true</script>');
  await variable.getByRole('button', { name: 'Add variable', exact: true }).click();
  await expect(target.getByRole('textbox', { name: 'REGION', exact: true })).toHaveValue('<script>window.badDeployment = true</script>');
  expect(await page.evaluate(() => (window as any).badDeployment)).toBeUndefined();
  await target.getByRole('button', { name: 'Delete environment', exact: true }).click();
  await expect(target).toHaveCount(0);
});

test('run reports display both summaries and escaped annotations independently of success', async ({ page }) => {
  await login(page);
  await page.goto('/alice/demo/pipelines/1');
  const reports = page.getByRole('region', { name: 'Job reports' });
  await expect(reports).toBeVisible();
  await expect(reports.getByRole('heading', { name: 'First summary', exact: true })).toBeVisible();
  await expect(reports.getByRole('heading', { name: 'Second summary', exact: true })).toBeVisible();
  const error = reports.locator('[data-annotation-severity=error]');
  await expect(error).toContainText('first');
  await expect(error).toContainText('src/main.mbt');
  await expect(error).toContainText('line 12–14');
  await expect(error).toContainText('column 2–5');
  await expect(error).toContainText('<img src=x onerror=alert(1)>');
  await expect(error.locator('img,script')).toHaveCount(0);
  await expect(reports.locator('a[href^="javascript:"]')).toHaveCount(0);
  expect(await page.evaluate(() => (globalThis as any).reportUnsafe)).toBeUndefined();
  await expect(page.locator('[data-job-state]')).toHaveText('Success');
  await page.reload();
  await expect(reports.getByRole('heading', { name: 'Second summary', exact: true })).toBeVisible();
});

test('branch protection groups checks, uses a full-width editor row across narrow and tablet widths, and singularizes 1 approval', async ({ page }) => {
  await login(page);
  await page.setViewportSize({ width: 375, height: 740 });
  await page.goto('/alice/demo/settings/branches');

  const singleApprovalRule = page.locator('li.mr-branch-rule').filter({
    has: page.locator('.mr-rule-summary strong', { hasText: /^pr-ux-base$/ }),
  });
  await expect(singleApprovalRule).toContainText('1 approval required');
  await expect(singleApprovalRule).not.toContainText('1 approvals required');

  const checksRule = page.locator('li.mr-branch-rule').filter({
    has: page.locator('.mr-rule-summary strong', { hasText: /^pr-ux-checks-base$/ }),
  });
  await expect(checksRule).toContainText('0 approvals required');
  await expect(checksRule.locator('.mr-rule-summary')).toContainText('.github/workflows/review-check.yml');

  const editSummary = checksRule.locator('details.mr-edit > summary');
  const collapsedBox = (await editSummary.boundingBox())!;
  expect(collapsedBox.width).toBeGreaterThanOrEqual(45);
  expect(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth)).toBe(true);

  await editSummary.click();
  const editForm = checksRule.locator('details.mr-edit > form');
  await expect(editForm).toBeVisible();

  for (const [width, height] of [[375, 740], [768, 900], [871, 900]] as const) {
    await page.setViewportSize({ width, height });
    const ruleBox = (await checksRule.boundingBox())!;
    const summaryBox = (await checksRule.locator('.mr-rule-summary').boundingBox())!;
    const formBox = (await editForm.boundingBox())!;
    expect(Math.abs(formBox.x - summaryBox.x)).toBeLessThanOrEqual(2);
    expect(formBox.width).toBeGreaterThanOrEqual(ruleBox.width - 10);
    expect(formBox.height).toBeLessThan(1650);
    const branchInput = (await editForm.locator('input[name=branch]').boundingBox())!;
    const approvalsSelect = (await editForm.locator('select[name=approvals]').boundingBox())!;
    const checkbox = (await editForm.locator('input[name=allow_self_approval]').boundingBox())!;
    expect(branchInput.width).toBeGreaterThanOrEqual(formBox.width - 2);
    expect(approvalsSelect.width).toBeGreaterThanOrEqual(formBox.width - 2);
    expect(checkbox.width).toBeGreaterThanOrEqual(14);
    expect(checkbox.height).toBeGreaterThanOrEqual(14);
    expect(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth)).toBe(true);
  }
});

test('horizontally scrollable tab strips reveal the active tab on load and navigation without shifting vertical scroll', async ({ page }) => {
  await login(page);
  await page.setViewportSize({ width: 375, height: 740 });

  async function expectActiveTabVisible(stripSelector: string, expectedText: string) {
    const strip = page.locator(stripSelector);
    const active = strip.locator('[aria-current]');
    await expect(active).toContainText(expectedText);
    await expect.poll(async () => strip.evaluate(el => {
      const current = el.querySelector<HTMLElement>('[aria-current]');
      if (!current) return false;
      const s = el.getBoundingClientRect();
      const a = current.getBoundingClientRect();
      return a.left >= s.left - 1 && a.right <= s.right + 1 && a.left >= 0 && a.right <= window.innerWidth;
    })).toBe(true);
  }

  await page.goto('/-/notifications?filter=all');
  await expect(page.locator('html')).toHaveAttribute('data-hydrated', 'true');
  await expectActiveTabVisible('.page-tabs', 'All notifications');
  expect(await page.evaluate(() => window.scrollY)).toBe(0);

  await page.goto('/alice/demo/settings/branches');
  await expect(page.locator('html')).toHaveAttribute('data-hydrated', 'true');
  await expectActiveTabVisible('.repository-tabs', 'Settings');
  expect(await page.evaluate(() => window.scrollY)).toBe(0);

  // Preserves vertical scroll position when revealing the active tab.
  await page.evaluate(() => {
    window.scrollTo(0, 200);
    const strip = document.querySelector<HTMLElement>('.repository-tabs')!;
    strip.scrollLeft = 0;
    window.dispatchEvent(new Event('resize'));
  });
  await expectActiveTabVisible('.repository-tabs', 'Settings');
  expect(await page.evaluate(() => window.scrollY)).toBe(200);

  // Reveals active tab after SPA navigation to another section and back.
  await page.goto('/alice/demo/pipelines?tab=variables');
  await expect(page.locator('html')).toHaveAttribute('data-hydrated', 'true');
  await page.getByRole('link', { name: 'Manage variables', exact: true }).click();
  await expect(page).toHaveURL('/alice/demo/settings/variables');
  await expectActiveTabVisible('.repository-tabs', 'Settings');

  await page.getByRole('navigation', { name: 'Breadcrumb', exact: true }).getByRole('link', { name: 'demo', exact: true }).click();
  await expect(page).toHaveURL('/alice/demo');
  await expectActiveTabVisible('.repository-tabs', 'Code');
});

test('branch switching preserves current directory or explains root fallback and file finder singularizes 1 match', async ({ page }) => {
  await login(page);
  await page.goto('/alice/public/tree/master/src');
  await expect(page.locator('html')).toHaveAttribute('data-hydrated', 'true');
  await page.locator('.branch-picker > summary').click();
  await page.locator('.branch-picker-panel').getByRole('link', { name: 'Branch: feature/breadcrumbs', exact: true }).click();
  await expect(page).toHaveURL('/alice/public/tree/feature/breadcrumbs/src');
  await expect(page.locator('.branch-picker > summary')).toHaveText('Branch: feature/breadcrumbs');
  await expect(page.getByRole('navigation', { name: 'File path', exact: true })).toContainText('src');
  await expect(page.locator('.file-table')).toContainText('a-very-long-directory-name-for-narrow-mobile-navigation');

  await page.locator('.file-table').getByRole('link', { name: 'a-very-long-directory-name-for-narrow-mobile-navigation', exact: true }).click();
  await expect(page).toHaveURL('/alice/public/tree/feature/breadcrumbs/src/a-very-long-directory-name-for-narrow-mobile-navigation');
  await page.locator('.branch-picker > summary').click();
  await page.locator('.branch-picker-panel').getByRole('link', { name: 'Branch: master', exact: true }).click();
  await expect(page.locator('.branch-picker > summary')).toHaveText('Branch: master');
  await expect(page.getByRole('navigation', { name: 'File path', exact: true })).toHaveCount(0);
  await expect(page.locator('.file-table')).toContainText('README.md');
  const notice = page.locator('.repository-files > .settings-notice');
  await expect(notice).toBeVisible();
  await expect(notice).toContainText('Showing repository root because directory');
  await expect(notice).toContainText('src/a-very-long-directory-name-for-narrow-mobile-navigation');
  await expect(notice).toContainText('master');

  await page.goto('/alice/public');
  await expect(page.locator('html')).toHaveAttribute('data-hydrated', 'true');
  await page.locator('[data-file-finder] > summary').click();
  const query = page.locator('[data-file-query]');
  const count = page.locator('[data-file-count]');
  await expect(count).toHaveText('2 matching files');
  await query.fill('README');
  await expect(count).toHaveText('1 matching file');
  await query.fill('does-not-exist');
  await expect(count).toHaveText('0 matching files');
});

test('custom elements code-split blob views from structured diff and lazy-load across SPA navigation', async ({ page }) => {
  const requested: string[] = [];
  page.on('request', req => {
    const pathname = new URL(req.url()).pathname;
    if (pathname.startsWith('/assets/')) requested.push(pathname);
  });

  await login(page);
  // 1. Blob view mounts <moonhub-file-view> without loading structured-diff.
  await page.goto('/alice/demo/blob/moondiff-feature/main.mbt');
  await expect(page.locator('html')).toHaveAttribute('data-hydrated', 'true');
  await expect(page.locator('moonhub-file-view .moonhub-code-view')).toBeVisible();
  expect(requested.some(p => /\/assets\/code-view-elements-.*\.mjs$/.test(p))).toBe(true);
  expect(requested.some(p => /\/assets\/structured-diff-.*\.mjs$/.test(p))).toBe(false);

  // 2. SPA navigation from Blob to History and Commit Diff lazily loads structured-diff.
  await page.getByRole('link', { name: 'History', exact: true }).click();
  await expect(page).toHaveURL(/\/alice\/demo\/commits/);
  await page.locator('a[href*="/alice/demo/commit/"]').first().click();
  await expect(page.locator('moonhub-structured-diff .workspace-toolbar')).toBeVisible();
  expect(requested.some(p => /\/assets\/structured-diff-.*\.mjs$/.test(p))).toBe(true);

  // 3. Direct Commit Diff load mounts structured-diff without downloading code-view-elements.
  const directCommitUrl = page.url();
  requested.length = 0;
  await page.goto(directCommitUrl);
  await expect(page.locator('moonhub-structured-diff .workspace-toolbar')).toBeVisible();
  expect(requested.some(p => /\/assets\/structured-diff-.*\.mjs$/.test(p))).toBe(true);
  expect(requested.some(p => /\/assets\/code-view-elements-.*\.mjs$/.test(p))).toBe(false);
});

test('navigation drawer, PR header/list, headings, toolbar, commits, filters and file rows stay vertically aligned across viewports', async ({ page }) => {
  await login(page);
  const centerY = (box: { y: number; height: number }) => box.y + box.height / 2;
  const expectAligned = (a: { y: number; height: number }, b: { y: number; height: number }, label: string) => {
    expect(Math.abs(centerY(a) - centerY(b)), label).toBeLessThanOrEqual(1);
  };

  // 1. Global navigation drawer stability & shared header center line + collapsed home header / repo tabs intact.
  async function assertDrawerAlignment(width: number, requireVisible: boolean) {
    await page.setViewportSize({ width, height: 900 });
    const trigger = page.locator('.global-navigation > summary');
    if (requireVisible) {
      await expect(trigger).toBeVisible();
    } else if (!(await trigger.isVisible())) {
      return;
    }
    const closed = (await trigger.boundingBox())!;
    if (width <= 600) expect(closed.height).toBeGreaterThanOrEqual(44);
    await trigger.click();
    const drawer = page.locator('.global-navigation-panel');
    await expect(drawer).toBeVisible();
    const open = (await trigger.boundingBox())!;
    expect(Math.abs(open.x - closed.x), `drawer trigger x @${width}`).toBeLessThanOrEqual(1);
    expectAligned(open, closed, `drawer trigger y @${width}`);
    const brand = drawer.locator('> .brand');
    const brandLabel = brand.locator('> span').last();
    await expect(brand.locator('.brand-mark [data-icon="moon"]')).toBeVisible();
    await expect(brandLabel).toHaveText('moonhub');
    expectAligned((await brand.locator('.brand-mark').boundingBox())!, open, `drawer mark @${width}`);
    expectAligned((await brandLabel.boundingBox())!, open, `drawer label @${width}`);
    await page.keyboard.press('Escape');
    await expect(trigger).toBeFocused();
    const afterEscape = (await trigger.boundingBox())!;
    expect(Math.abs(afterEscape.x - closed.x), `drawer trigger x after Escape @${width}`).toBeLessThanOrEqual(1);
    expectAligned(afterEscape, closed, `drawer trigger y after Escape @${width}`);
  }
  await page.goto('/');
  await expect(page.locator('html')).toHaveAttribute('data-hydrated', 'true');
  for (const width of [1280, 1024, 768, 390]) {
    await assertDrawerAlignment(width, width > 900);
  }
  await page.setViewportSize({ width: 1280, height: 900 });
  const collapse = page.locator('[data-sidebar-collapse]');
  await collapse.click();
  await expect(page.locator('html')).toHaveAttribute('data-sidebar-collapsed', 'true');
  expectAligned(
    (await page.locator('.global-navigation > summary').boundingBox())!,
    (await page.locator('.brand-area .brand-mark').boundingBox())!,
    'collapsed home header trigger vs brand',
  );
  await collapse.click();
  await expect(page.locator('html')).not.toHaveAttribute('data-sidebar-collapsed', 'true');

  // 2. Code toolbar, repository global drawer (390/500/501 px), desktop file table & repo tab alignment.
  await page.goto('/alice/public');
  await expect(page.locator('html')).toHaveAttribute('data-hydrated', 'true');
  await expect(page.locator('.file-table .file-row-commit-title').first()).toBeVisible();
  for (const width of [390, 500, 501, 768, 1280]) {
    await assertDrawerAlignment(width, true);
  }
  for (const width of [1280, 1024, 768, 390]) {
    await page.setViewportSize({ width, height: 900 });
    const branch = (await page.locator('.code-toolbar .branch-picker > summary').boundingBox())!;
    const finder = (await page.locator('.code-toolbar .file-finder > summary').boundingBox())!;
    const code = (await page.locator('.code-toolbar .repo-clone > summary').boundingBox())!;
    expectAligned(branch, code, `code toolbar branch vs code @${width}`);
    if (width === 390) {
      expect(branch.height).toBeGreaterThanOrEqual(44);
      expect(code.height).toBeGreaterThanOrEqual(44);
      expect(finder.height).toBeGreaterThanOrEqual(44);
      expect(finder.y).toBeGreaterThanOrEqual(Math.max(branch.y + branch.height, code.y + code.height) - 1);
    } else {
      expectAligned(branch, finder, `code toolbar branch vs finder @${width}`);
      const rows = page.locator('.file-table tbody tr');
      const rowCount = await rows.count();
      expect(rowCount).toBeGreaterThan(0);
      for (let i = 0; i < rowCount; i++) {
        const row = rows.nth(i);
        const link = (await row.locator('.file-link').boundingBox())!;
        const icon = (await row.locator('.file-link .ui-icon').boundingBox())!;
        const commit = (await row.locator('.file-row-commit-title').boundingBox())!;
        const time = (await row.locator('.file-row-commit time').boundingBox())!;
        if (link.height <= 26) {
          expectAligned(link, commit, `file row ${i} link vs commit @${width}`);
          expectAligned(icon, commit, `file row ${i} icon vs commit @${width}`);
          expectAligned(time, commit, `file row ${i} time vs commit @${width}`);
        }
      }
    }
    expect(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth)).toBe(true);
  }
  await page.setViewportSize({ width: 1280, height: 900 });
  const prTab = page.locator('.repository-tabs a[href="/alice/public/merge-requests"]');
  expectAligned((await prTab.locator('.ui-icon').boundingBox())!, (await prTab.locator('.count-badge').boundingBox())!, 'repo tab icon vs count');

  // 3. Commit history across narrow, breakpoint (760/761) and desktop widths (no overlap or clipped authors).
  await page.goto('/alice/demo/commits?rev=file-history');
  await expect(page.locator('html')).toHaveAttribute('data-hydrated', 'true');
  for (const width of [1280, 1035, 1024, 761, 760, 390, 320]) {
    await page.setViewportSize({ width, height: 900 });
    const rows = page.locator('.commits-table tbody tr');
    const rowCount = await rows.count();
    expect(rowCount).toBeGreaterThan(0);
    const row = rows.first();
    const idLink = row.locator('.commit-id-cell a');
    await expect(idLink).toHaveText(/^[0-9a-f]{7}$/);
    await expect(idLink).toHaveAttribute('title', /^[0-9a-f]{40}$/);
    const dateCell = row.locator('.commit-date-cell');
    await expect(dateCell).toHaveText(/^\d{4}-\d{2}-\d{2}$/);
    const idBox = (await idLink.boundingBox())!;
    expect(idBox.height, `commit id single-line @${width}`).toBeLessThanOrEqual(24);
    const layoutCheck = await rows.evaluateAll(allRows => {
      const textRects = (el: Element) => {
        const range = document.createRange();
        range.selectNodeContents(el);
        return [...range.getClientRects()]
          .filter(r => r.width > 0.5 && r.height > 0.5)
          .map(r => ({ left: r.left, right: r.right, top: r.top, bottom: r.bottom }));
      };
      const overlaps: string[] = [];
      let clippedAuthors = 0;
      let multilineDates = 0;
      for (const [idx, tr] of allRows.entries()) {
        const idEl = tr.querySelector<HTMLElement>('.commit-id-cell a')!;
        const authorEl = tr.querySelector<HTMLElement>('.commit-author-cell')!;
        const dateEl = tr.querySelector<HTMLElement>('.commit-date-cell')!;
        const dateBoxes = textRects(dateEl);
        const distinctDateLines = dateBoxes.filter((r, i) => i === 0 || Math.abs(r.top - dateBoxes[i - 1].top) > 4);
        if (distinctDateLines.length !== 1) multilineDates++;
        if (authorEl.textContent?.trim()) {
          const authorBox = authorEl.getBoundingClientRect();
          if (authorBox.width < 20 || authorEl.scrollWidth > authorEl.clientWidth + 1) clippedAuthors++;
        }
        const cells: [string, ReturnType<typeof textRects>][] = [
          ['id', textRects(idEl)],
          ['author', textRects(authorEl)],
          ['date', dateBoxes],
        ];
        for (let i = 0; i < cells.length; i++) {
          for (let j = i + 1; j < cells.length; j++) {
            for (const a of cells[i][1]) {
              for (const b of cells[j][1]) {
                const sameLine = Math.min(a.bottom, b.bottom) - Math.max(a.top, b.top) > 2;
                const intersectX = Math.min(a.right, b.right) - Math.max(a.left, b.left) > 1;
                if (sameLine && intersectX) overlaps.push(`row ${idx}: ${cells[i][0]} vs ${cells[j][0]}`);
              }
            }
          }
        }
      }
      return { overlaps, clippedAuthors, multilineDates };
    });
    expect(layoutCheck.multilineDates, `commit date single-line @${width}`).toBe(0);
    expect(layoutCheck.clippedAuthors, `commit author readable @${width}`).toBe(0);
    expect(layoutCheck.overlaps, `commit metadata non-overlapping @${width}`).toEqual([]);
    if (width >= 1024) {
      const rowBox = (await row.boundingBox())!;
      expect(rowBox.height, `short commit row height @${width}`).toBeLessThan(60);
    }
    expect(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth)).toBe(true);
  }

  // 4. Desktop & mobile PR header alignment (Conversation and Commits).
  for (const url of ['/alice/public/merge-requests/1', '/alice/public/merge-requests/1?tab=commits']) {
    await page.goto(url);
    await expect(page.locator('html')).toHaveAttribute('data-hydrated', 'true');
    for (const width of [1280, 1024, 768, 390]) {
      await page.setViewportSize({ width, height: 900 });
      const badge = (await page.locator('.mr-branch-row > .status-badge').boundingBox())!;
      const summary = (await page.locator('.mr-branch-row .mr-branch-summary').boundingBox())!;
      const copyBtn = (await page.locator('.mr-branch-row .mr-branch-reference .icon-button').first().boundingBox())!;
      const codeEl = (await page.locator('.mr-branch-row .mr-branch-reference code').first().boundingBox())!;
      expectAligned(codeEl, copyBtn, `PR branch code vs copy ${url} @${width}`);
      if (width === 390) {
        expect(summary.y).toBeGreaterThanOrEqual(badge.y + badge.height - 1);
        expect(copyBtn.height).toBeGreaterThanOrEqual(44);
      } else if (summary.height <= 40) {
        expectAligned(badge, copyBtn, `PR badge vs copy ${url} @${width}`);
      }
      expect(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth)).toBe(true);
    }
  }

  // 5. Multiline PR list alignment (1-, 2- and 3-line titles against first line).
  await page.goto('/alice/public/merge-requests');
  await expect(page.locator('html')).toHaveAttribute('data-hydrated', 'true');
  for (const width of [390, 768, 1024, 1280]) {
    await page.setViewportSize({ width, height: 900 });
    const titleRow = page.locator('.mr-list-title').first();
    for (const [label, sample] of [
      ['1-line', 'Short title'],
      ['2-line', 'Medium pull request title that wraps onto a second line cleanly when needed ' + 'segment '.repeat(width <= 390 ? 4 : 18)],
      ['3-line', 'Long pull request title that wraps cleanly across three full lines at every viewport width ' + 'extra '.repeat(width <= 390 ? 12 : 42)],
    ] as const) {
      const metrics = await titleRow.evaluate((row, text) => {
        const link = row.querySelector('a')!;
        const icon = link.querySelector('.ui-icon')!;
        const badge = row.querySelector('.status-badge')!;
        const textNode = [...link.childNodes].find(n => n.nodeType === Node.TEXT_NODE)!;
        textNode.textContent = text;
        const range = document.createRange();
        range.selectNodeContents(textNode);
        const rects = [...range.getClientRects()].filter(r => r.width > 0 && r.height > 0);
        const distinctLines = rects.filter((r, i) => i === 0 || Math.abs(r.top - rects[i - 1].top) > 4);
        const firstLine = distinctLines[0];
        const iconRect = icon.getBoundingClientRect();
        const badgeRect = badge.getBoundingClientRect();
        return {
          lines: distinctLines.length,
          firstCenter: firstLine.top + firstLine.height / 2,
          iconCenter: iconRect.top + iconRect.height / 2,
          badgeCenter: badgeRect.top + badgeRect.height / 2,
        };
      }, sample);
      if (label === '1-line') expect(metrics.lines).toBe(1);
      if (label === '2-line') expect(metrics.lines).toBeGreaterThanOrEqual(2);
      if (label === '3-line') expect(metrics.lines).toBeGreaterThanOrEqual(3);
      expect(Math.abs(metrics.iconCenter - metrics.firstCenter), `PR list ${label} icon vs line 1 @${width}`).toBeLessThanOrEqual(1);
      expect(Math.abs(metrics.badgeCenter - metrics.firstCenter), `PR list ${label} badge vs line 1 @${width}`).toBeLessThanOrEqual(1);
      expect(Math.abs(metrics.iconCenter - metrics.badgeCenter), `PR list ${label} icon vs badge @${width}`).toBeLessThanOrEqual(1);
    }
  }

  // 6. List headings at 390 px & desktop filters on Issues, Pull requests, Actions and Teams.
  for (const { url, hasFilters } of [
    { url: '/alice/demo/issues', hasFilters: true },
    { url: '/alice/demo/merge-requests', hasFilters: true },
    { url: '/alice/demo/pipelines', hasFilters: true },
    { url: '/-/orgs', hasFilters: false },
  ]) {
    await page.goto(url);
    await expect(page.locator('html')).toHaveAttribute('data-hydrated', 'true');
    await page.setViewportSize({ width: 390, height: 900 });
    const heading = page.locator('.mr-page-heading, .page-heading').first();
    const h1 = (await heading.locator('h1').boundingBox())!;
    const action = (await heading.locator('.button-link').first().boundingBox())!;
    expect(action.height, `${url} primary action touch target`).toBeGreaterThanOrEqual(44);
    if (Math.abs(h1.y - action.y) < action.height) {
      expectAligned(h1, action, `${url} heading vs action @390`);
    }
    if (hasFilters) {
      const reset390 = (await page.locator('.list-filters > a').boundingBox())!;
      expect(reset390.height, `${url} reset touch target @390`).toBeGreaterThanOrEqual(44);
      for (const width of [1280, 1024, 768]) {
        await page.setViewportSize({ width, height: 900 });
        const filterBtn = (await page.locator('.list-filters > button[type=submit]').boundingBox())!;
        const resetLink = (await page.locator('.list-filters > a').boundingBox())!;
        expectAligned(filterBtn, resetLink, `${url} filter vs reset @${width}`);
        const control = (await page.locator('.list-filters :is(input:not([type=hidden]), select)').last().boundingBox())!;
        if (Math.abs(control.y - filterBtn.y) < 12) {
          expectAligned(control, filterBtn, `${url} input vs filter @${width}`);
        }
      }
    }
  }
});
