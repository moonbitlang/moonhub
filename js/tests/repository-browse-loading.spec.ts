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

    await page.goto(previewFileUrl);
    await expect(page.locator('moonhub-file-view pre[data-file-content]')).toBeVisible();
    await expect(page.locator('.file-toolbar [data-copy-path]')).toBeHidden();
    await expect(page.locator('.file-toolbar [data-copy-file]')).toBeHidden();
  });
});

const previewFileUrl = '/alice/public/blob/file-preview-stability/codegen/example.schema.json';

type PreviewFrameSample = {
  source: 'fallback' | 'viewer' | 'none';
  line1Top: number | null;
  line1Left: number | null;
  textLeft: number | null;
  toolbarHeight: number | null;
  copyButtonsVisible: boolean;
  uiEnhanced: boolean;
  highlighted: boolean;
  duplicateHeaders: number;
};

async function installPreviewFrameSampler(page: import('@playwright/test').Page) {
  await page.addInitScript(() => {
    const win = window as unknown as {
      __previewSamples?: PreviewFrameSample[];
      __resetPreviewSamples?: () => void;
    };
    const samples: PreviewFrameSample[] = [];
    let seenCode = false;
    win.__previewSamples = samples;
    win.__resetPreviewSamples = () => {
      samples.length = 0;
      seenCode = false;
    };

    function firstTextLeft(el: Element | null): number | null {
      if (!el) return null;
      const walker = document.createTreeWalker(el, NodeFilter.SHOW_TEXT);
      let node = walker.nextNode();
      while (node) {
        if (node.textContent && node.textContent.trim().length > 0) {
          const range = document.createRange();
          range.selectNodeContents(node);
          const rect = range.getBoundingClientRect();
          if (rect.width > 0 && rect.height > 0) return rect.left;
        }
        node = walker.nextNode();
      }
      return null;
    }

    function isVisibleElement(el: Element | null): el is HTMLElement {
      if (!(el instanceof HTMLElement)) return false;
      const style = getComputedStyle(el);
      if (style.display === 'none' || style.visibility === 'hidden' || style.opacity === '0') {
        return false;
      }
      const rect = el.getBoundingClientRect();
      return rect.width > 0 && rect.height > 0;
    }

    function sampleFrame() {
      const host = document.querySelector('moonhub-file-view');
      if (host) {
        const fallback = host.querySelector<HTMLElement>('pre[data-file-content]');
        const viewerMount = host.querySelector<HTMLElement>('.moonhub-file-view');
        const diffContainer = viewerMount?.querySelector('diffs-container');
        const shadow = diffContainer?.shadowRoot ?? null;
        const viewerLine1 = shadow?.querySelector<HTMLElement>('[data-line="1"]') ?? null;
        const fallbackLine1 = fallback?.querySelector<HTMLElement>('#L1 .code-line-text') ?? null;
        const duplicateHeaders = shadow?.querySelectorAll('[data-diffs-header]').length ?? 0;

        const viewerVisible =
          viewerMount != null &&
          isVisibleElement(viewerMount) &&
          viewerLine1 != null &&
          viewerLine1.getBoundingClientRect().height > 0;
        const fallbackVisible =
          fallback != null &&
          !fallback.hidden &&
          isVisibleElement(fallback) &&
          fallbackLine1 != null &&
          fallbackLine1.getBoundingClientRect().height > 0;

        const highlighted = Boolean(
          shadow?.querySelector('[data-line] span[style*="--diffs-token-light"]'),
        );

        let source: 'fallback' | 'viewer' | 'none' = 'none';
        let line1Top: number | null = null;
        let line1Left: number | null = null;
        let textLeft: number | null = null;

        if (viewerVisible && viewerLine1) {
          source = 'viewer';
          const rect = viewerLine1.getBoundingClientRect();
          line1Top = rect.top;
          line1Left = rect.left;
          textLeft = firstTextLeft(viewerLine1);
        } else if (fallbackVisible && fallbackLine1) {
          source = 'fallback';
          const rect = fallbackLine1.getBoundingClientRect();
          line1Top = rect.top;
          line1Left = rect.left;
          textLeft = firstTextLeft(fallbackLine1);
        }

        const toolbar = document.querySelector<HTMLElement>('.file-toolbar');
        const toolbarHeight = toolbar ? toolbar.getBoundingClientRect().height : null;
        const copyPath = toolbar?.querySelector<HTMLButtonElement>('[data-copy-path]') ?? null;
        const copyFile = toolbar?.querySelector<HTMLButtonElement>('[data-copy-file]') ?? null;
        const copyButtonsVisible =
          isVisibleElement(copyPath) && !copyPath.disabled &&
          isVisibleElement(copyFile) && !copyFile.disabled;
        const uiEnhanced = document.documentElement.hasAttribute('data-ui-enhanced');

        if (source !== 'none') seenCode = true;
        if (seenCode) {
          samples.push({
            source,
            line1Top,
            line1Left,
            textLeft,
            toolbarHeight,
            copyButtonsVisible,
            uiEnhanced,
            highlighted,
            duplicateHeaders,
          });
        }
      }
      requestAnimationFrame(sampleFrame);
    }
    requestAnimationFrame(sampleFrame);
  });
}

async function waitForHighlightedViewer(page: import('@playwright/test').Page) {
  await expect(page.locator('moonhub-file-view .moonhub-file-view')).toBeVisible();
  await expect
    .poll(() =>
      page.evaluate(() => {
        const shadow = document.querySelector('moonhub-file-view diffs-container')?.shadowRoot;
        return Boolean(shadow?.querySelector('[data-line] span[style*="--diffs-token-light"]'));
      }),
    )
    .toBe(true);
}

function assertStablePreviewFrames(
  samples: PreviewFrameSample[],
  requireFallback: boolean,
  requireCopyReveal = false,
) {
  expect(samples.length).toBeGreaterThan(0);
  if (requireFallback) {
    expect(samples.some(sample => sample.source === 'fallback')).toBe(true);
  }
  if (requireCopyReveal) {
    expect(samples.some(sample => !sample.copyButtonsVisible)).toBe(true);
    expect(samples.some(sample => sample.copyButtonsVisible)).toBe(true);
  }
  expect(samples.some(sample => sample.source === 'viewer')).toBe(true);
  expect(samples.some(sample => sample.highlighted)).toBe(true);
  expect(samples.filter(sample => sample.source === 'none')).toEqual([]);
  expect(samples.every(sample => sample.duplicateHeaders === 0)).toBe(true);

  const tops = samples.map(sample => sample.line1Top).filter((v): v is number => v !== null);
  const lefts = samples.map(sample => sample.textLeft ?? sample.line1Left).filter((v): v is number => v !== null);
  const toolbarHeights = samples.map(sample => sample.toolbarHeight).filter((v): v is number => v !== null);
  expect(tops.length).toBeGreaterThan(0);
  expect(lefts.length).toBeGreaterThan(0);
  expect(toolbarHeights.length).toBeGreaterThan(0);
  const verticalShift = Math.max(...tops) - Math.min(...tops);
  const horizontalShift = Math.max(...lefts) - Math.min(...lefts);
  const toolbarShift = Math.max(...toolbarHeights) - Math.min(...toolbarHeights);
  expect(toolbarShift).toBeLessThanOrEqual(1);
  expect(verticalShift).toBeLessThanOrEqual(1.5);
  expect(horizontalShift).toBeLessThanOrEqual(2);
}

test('file preview stays visible and stationary across reload and directory navigation with delayed assets', async ({ page }) => {
  await installPreviewFrameSampler(page);
  let delayedViewerRequests = 0;
  let delayedHighlightRequests = 0;

  await page.route('**/assets/**', async route => {
    const url = route.request().url();
    if (/\/assets\/code-view-elements-.*\.mjs$/.test(url)) {
      delayedViewerRequests++;
      await new Promise(resolve => setTimeout(resolve, 140));
    } else if (/\/assets\/(?:worker-portable-.*\.js|json-.*\.mjs|github-light-.*\.mjs)$/.test(url)) {
      delayedHighlightRequests++;
      await new Promise(resolve => setTimeout(resolve, 140));
    }
    await route.continue();
  });

  // 1. Initial load + direct reload with delayed viewer & highlighting assets.
  await page.goto(previewFileUrl);
  await waitForHighlightedViewer(page);
  const initialSamples = await page.evaluate(
    () => (window as unknown as { __previewSamples: PreviewFrameSample[] }).__previewSamples,
  );
  assertStablePreviewFrames(initialSamples, true);
  expect(delayedViewerRequests).toBeGreaterThan(0);
  expect(delayedHighlightRequests).toBeGreaterThan(0);

  await page.reload();
  await waitForHighlightedViewer(page);
  const reloadSamples = await page.evaluate(
    () => (window as unknown as { __previewSamples: PreviewFrameSample[] }).__previewSamples,
  );
  assertStablePreviewFrames(reloadSamples, true);

  // 2. Follow the codegen breadcrumb and reopen the file via in-app navigation.
  await page.locator('.file-breadcrumbs').getByRole('link', { name: 'codegen', exact: true }).click();
  await expect(page.locator('.file-table')).toContainText('example.schema.json');
  await page.evaluate(() => (window as unknown as { __resetPreviewSamples: () => void }).__resetPreviewSamples());
  await page.locator('.file-table').getByRole('link', { name: 'example.schema.json', exact: true }).click();
  await waitForHighlightedViewer(page);
  const navSamples = await page.evaluate(
    () => (window as unknown as { __previewSamples: PreviewFrameSample[] }).__previewSamples,
  );
  assertStablePreviewFrames(navSamples, false);

  // 3. Direct #L7 link still selects and keeps line 7 in viewport.
  await page.goto(`${previewFileUrl}#L7`);
  await waitForHighlightedViewer(page);
  const line7 = page.locator('moonhub-file-view [data-line="7"][data-selected-line]');
  await expect(line7).toHaveCount(1);
  await expect(line7).toBeInViewport();
});

test('narrow file preview reserves copy button space while app-shell loads', async ({ page }) => {
  await page.setViewportSize({ width: 390, height: 900 });
  await installPreviewFrameSampler(page);
  let delayedShellRequests = 0;

  await page.route('**/assets/**', async route => {
    const url = route.request().url();
    if (/\/assets\/app-shell-.*\.mjs$/.test(url)) {
      delayedShellRequests++;
      await new Promise(resolve => setTimeout(resolve, 180));
    } else if (/\/assets\/(?:code-view-elements-.*\.mjs|worker-portable-.*\.js|json-.*\.mjs|github-light-.*\.mjs)$/.test(url)) {
      await new Promise(resolve => setTimeout(resolve, 140));
    }
    await route.continue();
  });

  await page.goto(previewFileUrl);
  await waitForHighlightedViewer(page);
  await expect(page.getByRole('button', { name: 'Copy path', exact: true })).toBeVisible();
  await expect(page.getByRole('button', { name: 'Copy path', exact: true })).toBeEnabled();
  await expect(page.getByRole('button', { name: 'Copy text', exact: true })).toBeVisible();
  await expect(page.getByRole('button', { name: 'Copy text', exact: true })).toBeEnabled();
  expect(delayedShellRequests).toBeGreaterThan(0);

  const initialSamples = await page.evaluate(
    () => (window as unknown as { __previewSamples: PreviewFrameSample[] }).__previewSamples,
  );
  assertStablePreviewFrames(initialSamples, true, true);

  await page.reload();
  await waitForHighlightedViewer(page);
  await expect(page.getByRole('button', { name: 'Copy path', exact: true })).toBeEnabled();
  await expect(page.getByRole('button', { name: 'Copy text', exact: true })).toBeEnabled();
  const reloadSamples = await page.evaluate(
    () => (window as unknown as { __previewSamples: PreviewFrameSample[] }).__previewSamples,
  );
  assertStablePreviewFrames(reloadSamples, true, true);
});

test('narrow file toolbar gives the path its own row at 430px', async ({ page }) => {
  for (const width of [430, 415]) {
    await page.setViewportSize({ width, height: 900 });
    await page.goto(previewFileUrl);
    await waitForHighlightedViewer(page);

    const metrics = await page.locator('.file-toolbar').evaluate(toolbar => {
      const code = toolbar.querySelector<HTMLElement>(':scope > code');
      if (!code) throw new Error('Missing file toolbar path.');
      const range = document.createRange();
      range.selectNodeContents(code);
      const lineTops = new Set(
        Array.from(range.getClientRects())
          .filter(rect => rect.width > 0 && rect.height > 0)
          .map(rect => Math.round(rect.top)),
      );
      const toolbarRect = toolbar.getBoundingClientRect();
      const codeRect = code.getBoundingClientRect();
      const actions = Array.from(
        toolbar.querySelectorAll<HTMLElement>(':scope > :is(button, a)'),
      ).map(el => el.getBoundingClientRect());
      return {
        lineCount: lineTops.size,
        codeWidth: codeRect.width,
        codeBottom: codeRect.bottom,
        minActionTop: Math.min(...actions.map(rect => rect.top)),
        toolbarWidth: toolbarRect.width,
      };
    });

    expect(metrics.lineCount).toBeGreaterThanOrEqual(1);
    expect(metrics.lineCount).toBeLessThanOrEqual(2);
    expect(metrics.codeWidth).toBeGreaterThanOrEqual(metrics.toolbarWidth * 0.8);
    expect(metrics.minActionTop).toBeGreaterThanOrEqual(metrics.codeBottom - 1);
    await expect(page.locator('moonhub-file-view [data-line="1"]').first()).toBeInViewport();
  }
});

test('narrow file preview keeps toolbar geometry when delayed app-shell fails', async ({ page }) => {
  await page.setViewportSize({ width: 390, height: 900 });
  await installPreviewFrameSampler(page);
  let failedShellRequests = 0;
  let releaseShellFailure!: () => void;
  const shellFailureGate = new Promise<void>(resolve => {
    releaseShellFailure = resolve;
  });

  await page.route('**/assets/app-shell-*.mjs', async route => {
    failedShellRequests++;
    await shellFailureGate;
    await route.fulfill({ status: 503, contentType: 'text/plain', body: 'Service Unavailable' });
  });

  await page.goto(previewFileUrl, { waitUntil: 'commit' });
  await expect
    .poll(async () => {
      if (failedShellRequests === 0) return false;
      return page.evaluate(() => {
        const samples = (window as unknown as { __previewSamples?: PreviewFrameSample[] }).__previewSamples ?? [];
        return samples.some(sample => sample.source === 'fallback' && sample.uiEnhanced);
      });
    })
    .toBe(true);
  releaseShellFailure();

  await expect
    .poll(() => page.evaluate(() => document.documentElement.hasAttribute('data-ui-enhanced')))
    .toBe(false);
  await expect
    .poll(() => page.evaluate(() => document.documentElement.hasAttribute('data-file-toolbar-reserved')))
    .toBe(true);
  await page.evaluate(
    () => new Promise<void>(resolve => requestAnimationFrame(() => requestAnimationFrame(() => resolve()))),
  );

  const fallback = page.locator('moonhub-file-view pre[data-file-content]');
  await expect(fallback).toBeVisible();
  await expect(fallback).toContainText('"$schema"');
  await expect(fallback).toContainText('"name": { "type": "string" }');
  const copyPath = page.locator('.file-toolbar [data-copy-path]');
  const copyFile = page.locator('.file-toolbar [data-copy-file]');
  await expect(copyPath).toBeHidden();
  await expect(copyPath).toBeDisabled();
  await expect(copyFile).toBeHidden();
  await expect(copyFile).toBeDisabled();

  const samples = await page.evaluate(
    () => (window as unknown as { __previewSamples: PreviewFrameSample[] }).__previewSamples,
  );
  expect(samples.length).toBeGreaterThan(0);
  expect(samples.some(sample => sample.uiEnhanced)).toBe(true);
  expect(samples.some(sample => !sample.uiEnhanced)).toBe(true);
  expect(samples.every(sample => sample.source === 'fallback')).toBe(true);
  expect(samples.every(sample => !sample.copyButtonsVisible)).toBe(true);

  const tops = samples.map(sample => sample.line1Top).filter((v): v is number => v !== null);
  const lefts = samples.map(sample => sample.textLeft ?? sample.line1Left).filter((v): v is number => v !== null);
  const toolbarHeights = samples.map(sample => sample.toolbarHeight).filter((v): v is number => v !== null);
  expect(tops.length).toBeGreaterThan(0);
  expect(lefts.length).toBeGreaterThan(0);
  expect(toolbarHeights.length).toBeGreaterThan(0);
  expect(Math.max(...toolbarHeights) - Math.min(...toolbarHeights)).toBeLessThanOrEqual(1);
  expect(Math.max(...tops) - Math.min(...tops)).toBeLessThanOrEqual(1.5);
  expect(Math.max(...lefts) - Math.min(...lefts)).toBeLessThanOrEqual(2);

  const wrap = page.getByLabel('Wrap lines', { exact: true });
  await expect(wrap).toBeChecked();
  await wrap.uncheck();
  await expect(wrap).not.toBeChecked();
  await expect(fallback).toBeVisible();
});

test('file preview stays readable when the viewer bundle fails to load', async ({ page }) => {
  await page.route('**/assets/code-view-elements-*.mjs', route => route.abort('failed'));
  await page.goto(previewFileUrl);
  const fallback = page.locator('moonhub-file-view pre[data-file-content]');
  await expect(fallback).toBeVisible();
  await expect(fallback).toContainText('"$schema"');
  await expect(fallback).toContainText('"name": { "type": "string" }');
  const wrap = page.getByLabel('Wrap lines', { exact: true });
  await expect(wrap).toBeChecked();
  await wrap.uncheck();
  await expect(wrap).not.toBeChecked();
  await expect(fallback).toBeVisible();
});
