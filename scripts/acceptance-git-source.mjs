import assert from 'node:assert/strict';
import { execFileSync, spawn } from 'node:child_process';
import { pipeline } from 'node:stream/promises';
import { randomBytes } from 'node:crypto';

// The native Git HTTP tests cover authorization and pinning. The acceptance
// controllers use an already shallow fixture to exercise the real Git client.
export function acceptanceGitSource(repository, gitDir) {
  const token = randomBytes(32).toString('hex');
  const route = `/-/ci-source/1/${repository}.git/`;
  const credentials = Buffer.from(`x-access-token:${token}`).toString('base64');
  const env = { ...process.env, GIT_PROTOCOL: 'version=0' };
  const args = ['-c', `safe.directory=${gitDir}`, 'upload-pack'];
  let fetches = 0;
  return {
    token,
    get fetches() { return fetches; },
    async serve(req, res) {
      if (!req.url.startsWith(route)) return false;
      assert.equal(req.headers.authorization, `Basic ${credentials}`);
      if (req.method === 'GET') {
        assert.equal(req.url, route + 'info/refs?service=git-upload-pack');
        const refs = execFileSync('git', [...args, '--http-backend-info-refs', gitDir], { env });
        res.writeHead(200, { 'Content-Type': 'application/x-git-upload-pack-advertisement' });
        res.end(Buffer.concat([Buffer.from('001e# service=git-upload-pack\n0000'), refs]));
      } else {
        assert.equal(req.method, 'POST');
        assert.equal(req.url, route + 'git-upload-pack');
        assert.equal(req.headers['content-type'], 'application/x-git-upload-pack-request');
        fetches++;
        const child = spawn('git', [...args, '--stateless-rpc', gitDir], { env, stdio: ['pipe', 'pipe', 'inherit'] });
        const exit = new Promise((resolve, reject) => {
          child.once('error', reject);
          child.once('close', resolve);
        });
        res.writeHead(200, { 'Content-Type': 'application/x-git-upload-pack-result' });
        try {
          const [, , code] = await Promise.all([pipeline(req, child.stdin), pipeline(child.stdout, res), exit]);
          assert.equal(code, 0, 'fixture git upload-pack failed');
        } finally {
          if (child.exitCode === null) child.kill();
        }
      }
      return true;
    },
  };
}
