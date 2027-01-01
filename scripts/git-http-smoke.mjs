import assert from 'node:assert/strict';
import { execFile } from 'node:child_process';
import { randomBytes } from 'node:crypto';
import { once } from 'node:events';
import fs from 'node:fs/promises';
import http from 'node:http';
import https from 'node:https';
import os from 'node:os';
import path from 'node:path';
import { promisify } from 'node:util';
import { gzipSync } from 'node:zlib';
import { verifyPullRefs } from './fixtures/pull-refs.cjs';

const run = promisify(execFile);
process.stdin.setEncoding('utf8');
let input = '';
for await (const chunk of process.stdin) input += chunk;
const config = JSON.parse(input);
const root = await fs.mkdtemp(path.join(os.tmpdir(), 'moonhub-git-http-'));
let proxy;
try {
  const caPath = path.join(root, 'cert.pem');
  const keyPath = path.join(root, 'key.pem');
  const opensslConfig = path.join(root, 'openssl.cnf');
  await fs.writeFile(opensslConfig, `[req]
distinguished_name = dn
x509_extensions = extensions
prompt = no
[dn]
CN = localhost
[extensions]
subjectAltName = IP:127.0.0.1
`);
  await run('openssl', [
    'req', '-x509', '-newkey', 'rsa:2048', '-sha256', '-nodes', '-days', '1',
    '-keyout', keyPath, '-out', caPath, '-config', opensslConfig,
  ]);
  const ca = await fs.readFile(caPath);
  const askpass = path.join(root, 'askpass');
  await fs.writeFile(askpass, [
    '#!/bin/sh',
    'case "$1" in',
    '  Username*) printf "%s\\n" "$TEST_GIT_USERNAME" ;;',
    '  Password*) printf "%s\\n" "$TEST_GIT_TOKEN" ;;',
    '  *) exit 1 ;;',
    'esac',
    '',
  ].join('\n'), { mode: 0o700 });

  let chunkedPush = false;
  proxy = https.createServer({ key: await fs.readFile(keyPath), cert: ca }, (req, res) => {
    if (req.url.endsWith('/git-receive-pack') && req.headers['transfer-encoding'] === 'chunked') {
      chunkedPush = true;
    }
    const upstream = http.request({
      host: '127.0.0.1', port: config.port, path: req.url, method: req.method, headers: req.headers,
    }, response => {
      res.writeHead(response.statusCode, response.headers);
      response.pipe(res);
    });
    upstream.on('error', error => res.destroy(error));
    res.on('close', () => upstream.destroy());
    req.pipe(upstream);
  });
  proxy.listen(0, '127.0.0.1');
  await once(proxy, 'listening');
  const base = `https://127.0.0.1:${proxy.address().port}/alice`;
  const privateRepo = `${base}/demo.git`;
  const privateRepoNoGit = `${base}/demo`;
  const publicRepo = `${base}/public.git`;
  const publicRepoNoGit = `${base}/public`;
  const emptyRepo = `${base}/empty-https.git`;
  const dottedRepoNoGit = `${base}/typst.mbt`;
  const dottedRepo = `${base}/typst.mbt.git`;

  async function git(args, token = '', { username = 'alice', reject = false } = {}) {
    try {
      const { stdout } = await run('git', [
        '-c', 'credential.helper=', '-c', 'core.hooksPath=/dev/null',
        '-c', 'user.name=Git HTTP fixture', '-c', 'user.email=fixture@example.test', ...args,
      ], {
        cwd: root, timeout: 30000,
        env: {
          ...process.env,
          HOME: root,
          LC_ALL: 'C',
          GIT_CONFIG_NOSYSTEM: '1',
          GIT_CONFIG_GLOBAL: '/dev/null',
          GIT_SSL_CAINFO: caPath,
          GIT_TERMINAL_PROMPT: '0',
          GIT_ASKPASS: token ? askpass : '/usr/bin/false',
          TEST_GIT_USERNAME: username,
          TEST_GIT_TOKEN: token,
        },
      });
      assert.equal(reject, false, 'Git accepted an unauthorized operation');
      return stdout.trim();
    } catch (error) {
      if (reject && Number.isInteger(error.code) && error.code !== 0) {
        return error.stderr.replaceAll(token || 'invalid-fixture-token', '[redacted]');
      }
      const message = String(error.stderr ?? error.message);
      throw new Error(message.replaceAll(token || 'invalid-fixture-token', '[redacted]'));
    }
  }

  await git(['-c', 'protocol.version=0', 'clone', '--quiet', publicRepo, 'public']);
  await git(['-c', 'protocol.version=0', 'clone', '--quiet', publicRepoNoGit, 'public-nogit']);
  const listed = await git(['-c', 'protocol.version=2', 'ls-remote', privateRepo], config.read);
  assert.match(listed, /refs\/heads\/master/);
  assert.doesNotMatch(listed, /refs\/moonhub\//);
  const listedNoGit = await git(['-c', 'protocol.version=2', 'ls-remote', privateRepoNoGit], config.read);
  assert.equal(listedNoGit, listed);
  await git(['ls-remote', privateRepo], '', { reject: true });
  await git(['ls-remote', privateRepoNoGit], '', { reject: true });
  await git(['ls-remote', privateRepo], config.outsider, { username: 'bob', reject: true });
  await git(['ls-remote', privateRepoNoGit], config.outsider, { username: 'bob', reject: true });
  await git(['ls-remote', privateRepo], config.read, { username: 'bob', reject: true });
  await git(['-c', 'protocol.version=2', 'clone', '--quiet', privateRepo, 'work'], config.read);
  await git(['-c', 'protocol.version=2', 'clone', '--quiet', privateRepoNoGit, 'work-nogit'], config.read);
  await git(['-C', 'work', 'push', dottedRepoNoGit, 'HEAD:refs/heads/main'], config.write);
  const dottedNoGit = await git(['ls-remote', dottedRepoNoGit, 'refs/heads/main']);
  const dottedWithGit = await git(['ls-remote', dottedRepo, 'refs/heads/main']);
  assert.match(dottedNoGit, /refs\/heads\/main/);
  assert.equal(dottedNoGit, dottedWithGit);

  async function post(url, body, headers) {
    return new Promise((resolve, reject) => {
      const request = https.request(url, {
        ca, method: 'POST', headers: { ...headers, 'Content-Length': body.length },
      }, async response => {
        try {
          const chunks = [];
          for await (const chunk of response) chunks.push(chunk);
          resolve({ status: response.statusCode, body: Buffer.concat(chunks).toString('utf8') });
        } catch (error) {
          reject(error);
        }
      });
      request.on('error', reject);
      request.end(body);
    });
  }
  const uploadHeaders = {
    'Git-Protocol': 'version=2',
    'Content-Type': 'application/x-git-upload-pack-request',
    'Content-Encoding': 'gzip',
    Authorization: 'Basic ' + Buffer.from(`alice:${config.read}`).toString('base64'),
  };
  const compressed = await post(
    `${privateRepo}/git-upload-pack`, gzipSync('0014command=ls-refs\n00010000'), uploadHeaders,
  );
  assert.equal(compressed.status, 200, compressed.body);
  assert.match(compressed.body, /refs\/heads\/master/);
  assert.doesNotMatch(compressed.body, /refs\/moonhub\//);
  const tooLarge = await post(
    `${privateRepo}/git-upload-pack`, gzipSync(Buffer.alloc(11 * 1024 * 1024)), uploadHeaders,
  );
  assert.equal(tooLarge.status, 413);
  const postWithoutCredentials = await post(`${privateRepo}/git-receive-pack`, Buffer.from('0000'), {
    'Content-Type': 'application/x-git-receive-pack-request',
  });
  assert.equal(postWithoutCredentials.status, 401);

  await git(['-C', 'work', 'push', emptyRepo, 'HEAD:refs/heads/main'], config.write);
  const initialized = await git(['ls-remote', emptyRepo, 'HEAD'], config.read);
  assert.equal(initialized, `${await git(['-C', 'work', 'rev-parse', 'HEAD'])}\tHEAD`);

  await fs.writeFile(path.join(root, 'work', 'pack.bin'), randomBytes(3 * 1024 * 1024));
  await git(['-C', 'work', 'add', 'pack.bin']);
  await git(['-C', 'work', 'commit', '-qm', 'HTTPS push fixture']);
  const featurePush = ['-C', 'work', '-c', 'http.postBuffer=65536', 'push', privateRepo,
    'HEAD:refs/heads/https-feature'];
  await git(featurePush, config.read, { reject: true });
  await git(featurePush, config.collaboration, { reject: true });
  await git(featurePush, config.outsider, { username: 'bob', reject: true });
  const protectedError = await git(
    ['-C', 'work', 'push', privateRepo, 'HEAD:refs/heads/master'], config.write, { reject: true },
  );
  assert.match(protectedError, /branch 'master' is protected/);
  await git(featurePush, config.write);
  assert.equal(chunkedPush, true);
  await git(['-C', 'work', '-c', 'protocol.version=2', 'fetch', 'origin'], config.read);
  const fetched = await git(['-C', 'work', 'rev-parse', 'origin/https-feature']);
  assert.equal(fetched, await git(['-C', 'work', 'rev-parse', 'HEAD']));
  await verifyPullRefs(config.gitDir,
    (...args) => git(['-C', 'work', ...args], config.read),
    spec => git(['-C', 'work', 'push', 'origin', spec], config.write, { reject: true }));
  const saved = await fs.readFile(path.join(root, 'work', '.git', 'config'), 'utf8');
  assert.equal(saved.includes(config.read) || saved.includes(config.write), false);
  console.log('GIT_HTTP_OK');
} finally {
  proxy?.closeAllConnections();
  proxy?.close();
  await fs.rm(root, { recursive: true, force: true });
}
