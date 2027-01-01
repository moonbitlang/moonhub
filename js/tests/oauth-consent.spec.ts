import { test, expect } from '@playwright/test';
import { createHash } from 'node:crypto';
import http from 'node:http';

function startCallbackServer(port: number): Promise<{ server: http.Server; received: URL[]; close: () => Promise<void> }> {
  const received: URL[] = [];
  const server = http.createServer((req, res) => {
    const url = new URL(req.url ?? '/', `http://127.0.0.1:${port}`);
    received.push(url);
    res.writeHead(200, { 'Content-Type': 'text/html; charset=utf-8' });
    res.end(`<!doctype html><html><body><h1>Callback received</h1><pre id="callback-query">${url.search}</pre></body></html>`);
  });
  return new Promise((resolve, reject) => {
    server.once('error', reject);
    server.listen(port, '127.0.0.1', () => {
      resolve({
        server,
        received,
        close: () => new Promise(done => server.close(() => done())),
      });
    });
  });
}

test('OAuth consent returns across origins after sign-in, supports Deny, and spaces Approve and Deny', async ({ page, request, baseURL }) => {
  const callbackPort = Number(process.env.MOONHUB_OAUTH_CALLBACK_PORT ?? '18093');
  const redirectURI = `http://127.0.0.1:${callbackPort}/callback`;
  const callback = await startCallbackServer(callbackPort);
  const errors: string[] = [];
  page.on('pageerror', error => errors.push(error.message));

  try {
    const verifier = 'browser-pkce-verifier-0123456789abcdefghijklmnopqrstuvwxyz';
    const challenge = createHash('sha256').update(verifier).digest('base64url');
    const approveState = 'state-approve-cross-origin-123';
    const authorizeParams = (state: string) => new URLSearchParams({
      response_type: 'code',
      client_id: 'browser-oauth-client',
      redirect_uri: redirectURI,
      scope: 'openid profile teams:read',
      state,
      code_challenge: challenge,
      code_challenge_method: 'S256',
    });

    // 1. Start initially signed out, sign in, and land on the consent page with its own CSP.
    await page.goto(`/-/oauth/authorize?${authorizeParams(approveState).toString()}`);
    await expect(page).toHaveURL(/\/-\/login\?next=/);
    await page.locator('[name=name_key]').fill('alice');
    await page.locator('[name=password]').fill('browser-test-password');
    await page.getByRole('button', { name: 'Sign in', exact: true }).click();

    await expect(page.getByRole('heading', { name: 'Authorize Browser OAuth App', exact: true })).toBeVisible();
    const approve = page.getByRole('button', { name: 'Approve', exact: true });
    const deny = page.getByRole('button', { name: 'Deny', exact: true });

    // 2. Verify Approve and Deny retain a visible gap across mobile, side-panel, and desktop widths.
    for (const width of [390, 775, 1280]) {
      await page.setViewportSize({ width, height: 800 });
      const approveBox = (await approve.boundingBox())!;
      const denyBox = (await deny.boundingBox())!;
      expect(denyBox.x - (approveBox.x + approveBox.width)).toBeGreaterThanOrEqual(8);
    }

    // 3. Approve must navigate directly to the cross-origin callback without a second submission.
    await approve.click();
    await expect(page).toHaveURL(new RegExp(`^http://127\\.0\\.0\\.1:${callbackPort}/callback\\?`));
    await expect(page.getByRole('heading', { name: 'Callback received', exact: true })).toBeVisible();

    const returned = new URL(page.url());
    expect(returned.searchParams.get('state')).toBe(approveState);
    const code = returned.searchParams.get('code');
    expect(code).toBeTruthy();

    const tokenRes = await request.post(`${baseURL}/-/oauth/token`, {
      form: {
        grant_type: 'authorization_code',
        client_id: 'browser-oauth-client',
        code: code!,
        redirect_uri: redirectURI,
        code_verifier: verifier,
      },
    });
    expect(tokenRes.status()).toBe(200);
    const tokenBody = await tokenRes.json() as { access_token?: string; id_token?: string };
    expect(tokenBody.access_token).toBeTruthy();
    expect(tokenBody.id_token).toBeTruthy();

    // 4. Deny returns access_denied and the original state across origins.
    const denyState = 'state-deny-cross-origin-456';
    await page.goto(`/-/oauth/authorize?${authorizeParams(denyState).toString()}`);
    await expect(page.getByRole('heading', { name: 'Authorize Browser OAuth App', exact: true })).toBeVisible();
    await page.getByRole('button', { name: 'Deny', exact: true }).click();
    await expect(page).toHaveURL(new RegExp(`^http://127\\.0\\.0\\.1:${callbackPort}/callback\\?`));
    const denied = new URL(page.url());
    expect(denied.searchParams.get('error')).toBe('access_denied');
    expect(denied.searchParams.get('state')).toBe(denyState);

    // 5. Unrelated authenticated pages retain strict form-action 'self'.
    const profileRes = await page.goto('/-/settings/profile');
    expect(profileRes?.headers()['content-security-policy']).toContain("form-action 'self';");
    expect(errors).toEqual([]);
  } finally {
    await callback.close();
  }
});
