import test from 'node:test';
import assert from 'node:assert/strict';
import http from 'node:http';
import { spawn } from 'node:child_process';
import { Readable } from 'node:stream';
import { createHash } from 'node:crypto';
import { fileURLToPath } from 'node:url';
import { createStore } from './backend.mjs';

const hash = value => createHash('sha256').update(value).digest('hex');
const location = { type: 's3', bucket: 'moonhub-test', region: 'us-west-2', prefix: 'private/ci' };
function fixture() {
  const objects = new Map(), uploads = new Map(), calls = [];
  let failPart = false, deleteFailure = false;
  const client = {
    destroy() {},
    async send(command) {
      const x = command.input, type = command.constructor.name;
      calls.push({ type, ...x });
      if (type === 'PutObjectCommand') { if (x.IfNoneMatch === '*' && objects.has(x.Key)) throw Error('PreconditionFailed');objects.set(x.Key, Buffer.from(x.Body));return {}; }
      if (type === 'HeadObjectCommand') {
        if (!objects.has(x.Key)) { const error = Error('NotFound');error.name = 'NotFound';throw error; }
        return { ContentLength: objects.get(x.Key).length };
      }
      if (type === 'GetObjectCommand') {
        const bytes = objects.get(x.Key);if (!bytes) throw Error('NoSuchKey');
        return { ContentLength: bytes.length, Body: Readable.from((function* () {
          for (let i = 0; i < bytes.length; i += 65536) yield bytes.subarray(i, i + 65536);
        })()) };
      }
      if (type === 'CreateMultipartUploadCommand') { uploads.set('u', { key: x.Key, parts: new Map() });return { UploadId: 'u' }; }
      if (type === 'UploadPartCommand') {
        if (failPart) throw Error('Injected upload failure');
        uploads.get(x.UploadId).parts.set(x.PartNumber, Buffer.from(x.Body));return { ETag: String(x.PartNumber) };
      }
      if (type === 'CompleteMultipartUploadCommand') {
        if (x.IfNoneMatch === '*' && objects.has(x.Key)) throw Error('PreconditionFailed');
        const upload = uploads.get(x.UploadId);
        const parts = x.MultipartUpload.Parts.map(p => upload.parts.get(p.PartNumber));
        for (const part of parts.slice(0, -1)) assert.ok(part.length >= 5 * 1024 * 1024);
        objects.set(x.Key, Buffer.concat(parts));uploads.delete(x.UploadId);return {};
      }
      if (type === 'AbortMultipartUploadCommand') { uploads.delete(x.UploadId);return {}; }
      if (type === 'DeleteObjectCommand') { objects.delete(x.Key);return {}; }
      if (type === 'ListMultipartUploadsCommand') {
        return { Uploads: [...uploads].filter(([, u]) => u.key.startsWith(x.Prefix)).map(([UploadId, u]) => ({ Key: u.key, UploadId })) };
      }
      if (type === 'ListObjectsV2Command') return { Contents: [...objects.keys()].filter(k => k.startsWith(x.Prefix)).slice(0, x.MaxKeys).map(Key => ({ Key })) };
      if (type === 'DeleteObjectsCommand') {
        if (deleteFailure) return { Errors: [{ Code: 'AccessDenied' }] };
        for (const { Key } of x.Delete.Objects) objects.delete(Key);return {};
      }
      if (type === 'GetObjectCommand') {
        if (!objects.has(x.Key)) {
          const err = Error('NotFound');
          err.name = 'NotFound';
          throw err;
        }
        const body = objects.get(x.Key).body;
        let slice = body;
        if (x.Range) {
          const m = /^bytes=(\d+)-(\d+)$/.exec(x.Range);
          if (!m) throw Error('BadRange');
          slice = body.subarray(Number(m[1]), Number(m[2]) + 1);
        }
        return {
          ContentLength: slice.length,
          Body: {
            async *[Symbol.asyncIterator]() { yield slice; },
            destroy() {},
          },
        };
      }
      throw Error('Unexpected command ' + type);
    },
  };
  return { store: createStore(location, { client }), objects, uploads, calls,
    failPart: value => { failPart = value; }, failDelete: value => { deleteFailure = value; } };
}

test('repackages arbitrary ordered blocks into valid S3 parts without changing bytes', async () => {
  const f = fixture();
  const inputs = [Buffer.from('end'), Buffer.alloc(9 * 1024 * 1024 + 23, 42), Buffer.from('start')];
  for (let i = 0; i < inputs.length; i++) await f.store.put(`run/block-${i}`, inputs[i]);
  const parts = [2, 1, 0].map(i => ({ key: `run/block-${i}`, size: String(inputs[i].length), digest: hash(inputs[i]) }));
  const expected = Buffer.concat([inputs[2], inputs[1], inputs[0]]);
  const info = await f.store.compose('run/archive-one', parts);
  assert.deepEqual(info, { size: String(expected.length), digest: 'sha256:' + hash(expected) });
  assert.deepEqual(f.objects.get('private/ci/run/archive-one'), expected);
  assert.equal(f.calls.filter(x => x.type === 'UploadPartCommand').length, 2);
  assert.equal(f.uploads.size, 0);
});

test('digest and length mismatch aborts finalization without publishing an object', async () => {
  const f = fixture();await f.store.put('run/block', Buffer.from('data'));
  for (const part of [
    { key: 'run/block', size: '4', digest: '0'.repeat(64) },
    { key: 'run/block', size: '5', digest: hash('data') },
  ]) {
    await assert.rejects(f.store.compose('run/archive-bad', [part]));
    assert.equal(f.uploads.size, 0);
    assert.equal(f.objects.has('private/ci/run/archive-bad'), false);
  }
});

test('failed multipart write aborts and a fresh generation can retry', async () => {
  const f = fixture();await f.store.put('run/block', Buffer.from('data'));
  const parts = [{ key: 'run/block', size: '4', digest: hash('data') }];
  f.failPart(true);await assert.rejects(f.store.compose('run/archive-failed', parts));
  assert.equal(f.uploads.size, 0);
  f.failPart(false);assert.equal((await f.store.compose('run/archive-retry', parts)).digest, 'sha256:' + hash('data'));
});

test('immutable archive collisions preserve the already published object', async () => {
  const f = fixture();
  await f.store.put('run/block', Buffer.from('data'));
  await f.store.put('run/archive', Buffer.from('existing'));
  await assert.rejects(f.store.compose('run/archive', [{ key: 'run/block', size: '4', digest: hash('data') }]));
  assert.deepEqual(f.objects.get('private/ci/run/archive'), Buffer.from('existing'));
  assert.equal(f.uploads.size, 0);
});

test('namespace cleanup aborts multipart uploads and retries partial deletion failures', async () => {
  const f = fixture();await f.store.put('run/block', Buffer.from('data'));
  await f.store.put('another/keep', Buffer.from('keep'));
  f.uploads.set('pending', { key: 'private/ci/run/archive-pending', parts: new Map() });
  f.failDelete(true);await assert.rejects(f.store.removeNamespace('run'));
  assert.equal(f.uploads.size, 0);assert.equal(f.objects.size, 2);
  f.failDelete(false);await f.store.removeNamespace('run');await f.store.removeNamespace('run');
  assert.deepEqual([...f.objects.keys()], ['private/ci/another/keep']);
});

test('object keys cannot escape their configured prefix or combine different namespaces', async () => {
  const f = fixture();
  for (const key of ['../escape', '/absolute', 'run/a/b', 'run/../escape', 'run/a?x']) await assert.rejects(f.store.put(key, Buffer.from('x')));
  await assert.rejects(f.store.compose('run/archive', [{ key: 'other/block', size: '1', digest: hash('x') }]));
  assert.equal(f.calls.length, 0);
  assert.throws(() => createStore({ ...location, endpoint: 'http://example.com' }));
  assert.throws(() => createStore({ ...location, prefix: '../escape' }));
});

test('putCas, head, and SigV4 presignPut/presignGet enforce digests and support path-style endpoints', async () => {
  const objects = new Map();
  const client = {
    destroy() {},
    async send(command) {
      const x = command.input, type = command.constructor.name;
      if (type === 'PutObjectCommand') {
        if (x.IfNoneMatch === '*' && objects.has(x.Key)) {
          const err = Error('PreconditionFailed');
          err.name = 'PreconditionFailed';
          throw err;
        }
        objects.set(x.Key, { body: Buffer.from(x.Body), checksum: x.ChecksumSHA256 });
        return {};
      }
      if (type === 'HeadObjectCommand') {
        if (!objects.has(x.Key)) {
          const err = Error('NotFound');
          err.name = 'NotFound';
          throw err;
        }
        const entry = objects.get(x.Key);
        return { ContentLength: entry.body.length, ChecksumSHA256: entry.checksum };
      }
      if (type === 'GetObjectCommand') {
        if (!objects.has(x.Key)) {
          const err = Error('NotFound');
          err.name = 'NotFound';
          throw err;
        }
        const body = objects.get(x.Key).body;
        let slice = body;
        if (x.Range) {
          const m = /^bytes=(\d+)-(\d+)$/.exec(x.Range);
          if (!m) throw Error('BadRange');
          slice = body.subarray(Number(m[1]), Number(m[2]) + 1);
        }
        return {
          ContentLength: slice.length,
          Body: {
            async *[Symbol.asyncIterator]() { yield slice; },
            destroy() {},
          },
        };
      }
      throw Error('Unexpected command ' + type);
    },
  };
  const creds = { accessKeyId: 'AKIAEXAMPLE', secretAccessKey: 'SECRET' };
  const store = createStore(location, { client, credentials: creds });
  const emptySha = hash(Buffer.alloc(0));
  await store.putCas(`cas/${emptySha}`, Buffer.alloc(0), emptySha);
  await store.putCas(`cas/${emptySha}`, Buffer.alloc(0), emptySha); // idempotent
  assert.deepEqual(await store.head(`cas/${emptySha}`), { exists: true, size: '0', sha256: emptySha });
  assert.deepEqual(await store.head('cas/' + '0'.repeat(64)), { exists: false });
  await assert.rejects(store.putCas(`cas/${emptySha}`, Buffer.from('bad'), emptySha));

  const putReq = await store.presignPut(`cas/${emptySha}`, '0', emptySha, 600);
  assert.ok(putReq.url.startsWith(`https://moonhub-test.s3.us-west-2.amazonaws.com/private/ci/cas/${emptySha}?`));
  assert.ok(putReq.url.includes('X-Amz-Algorithm=AWS4-HMAC-SHA256'));
  assert.ok(putReq.url.includes('X-Amz-Expires=600'));
  assert.equal(putReq.headers['Content-Length'], '0');
  assert.equal(putReq.headers['x-amz-checksum-sha256'], Buffer.from(emptySha, 'hex').toString('base64'));

  const getReq = await store.presignGet(`cas/${emptySha}`, 300);
  assert.ok(getReq.url.startsWith(`https://moonhub-test.s3.us-west-2.amazonaws.com/private/ci/cas/${emptySha}?`));
  assert.ok(getReq.url.includes('X-Amz-Expires=300'));

  const localStore = createStore(
    { ...location, endpoint: 'http://127.0.0.1:9000', force_path_style: true },
    { client, credentials: creds },
  );
  const localPut = await localStore.presignPut(`cas/${emptySha}`, '0', emptySha, 900);
  assert.ok(localPut.url.startsWith(`http://127.0.0.1:9000/moonhub-test/private/ci/cas/${emptySha}?`));

  const blob = Buffer.from('0123456789abcdef');
  const blobSha = hash(blob);
  await store.putCas(`cas/${blobSha}`, blob, blobSha);
  const rangeBody = await store.readRange(`cas/${blobSha}`, '4', '6');
  const chunks = [];
  for await (const c of rangeBody) chunks.push(c);
  assert.deepEqual(Buffer.concat(chunks), Buffer.from('456789'));
});


test('concurrent compose preserves part order under out-of-order uploads and bounds in-flight buffers', async () => {
  const objects = new Map();
  const uploads = new Map();
  let activeUploads = 0;
  let peakUploads = 0;
  const completionOrder = [];
  const client = {
    destroy() {},
    async send(command, { abortSignal } = {}) {
      if (abortSignal?.aborted) throw Error('Aborted');
      const x = command.input, type = command.constructor.name;
      if (type === 'PutObjectCommand') { objects.set(x.Key, Buffer.from(x.Body)); return {}; }
      if (type === 'HeadObjectCommand') {
        if (!objects.has(x.Key)) { const err = Error('NotFound'); err.name = 'NotFound'; throw err; }
        return { ContentLength: objects.get(x.Key).length };
      }
      if (type === 'GetObjectCommand') {
        const bytes = objects.get(x.Key);
        return {
          ContentLength: bytes.length,
          Body: Readable.from((function* () {
            for (let i = 0; i < bytes.length; i += 256 * 1024) yield bytes.subarray(i, i + 256 * 1024);
          })()),
        };
      }
      if (type === 'CreateMultipartUploadCommand') { uploads.set('u1', { key: x.Key, parts: new Map() }); return { UploadId: 'u1' }; }
      if (type === 'UploadPartCommand') {
        activeUploads++;
        peakUploads = Math.max(peakUploads, activeUploads);
        try {
          // Make earlier parts slower than later parts so uploads finish out of order.
          const delayMs = x.PartNumber === 1 ? 60 : x.PartNumber === 2 ? 30 : 5;
          await new Promise(resolve => setTimeout(resolve, delayMs));
          uploads.get(x.UploadId).parts.set(x.PartNumber, Buffer.from(x.Body));
          completionOrder.push(x.PartNumber);
          return { ETag: `"part-${x.PartNumber}"` };
        } finally {
          activeUploads--;
        }
      }
      if (type === 'CompleteMultipartUploadCommand') {
        const upload = uploads.get(x.UploadId);
        const orderedNumbers = x.MultipartUpload.Parts.map(p => p.PartNumber);
        assert.deepEqual(orderedNumbers, [1, 2, 3, 4]);
        objects.set(x.Key, Buffer.concat(orderedNumbers.map(n => upload.parts.get(n))));
        uploads.delete(x.UploadId);
        return {};
      }
      if (type === 'AbortMultipartUploadCommand') { uploads.delete(x.UploadId); return {}; }
      throw Error('Unexpected command ' + type);
    },
  };
  const store = createStore(location, { client, composeConcurrency: 2 });
  const blocks = [0x11, 0x22, 0x33, 0x44].map(byte => Buffer.alloc(8 * 1024 * 1024, byte));
  const parts = [];
  for (let i = 0; i < blocks.length; i++) {
    await store.put(`conc/block-${i}`, blocks[i]);
    parts.push({ key: `conc/block-${i}`, size: String(blocks[i].length), digest: hash(blocks[i]) });
  }
  const expected = Buffer.concat(blocks);
  const info = await store.compose('conc/archive', parts);
  assert.deepEqual(info, { size: String(expected.length), digest: 'sha256:' + hash(expected) });
  assert.deepEqual(objects.get('private/ci/conc/archive'), expected);
  assert.equal(uploads.size, 0);
  assert.ok(peakUploads <= 2, `peakUploads=${peakUploads} exceeded composeConcurrency=2`);
  assert.equal(peakUploads, 2, 'expected concurrent uploads to overlap');
  assert.notDeepEqual(completionOrder, [1, 2, 3, 4], 'expected out-of-order upload completion');
});

test('concurrent compose aborts in-flight uploads and cleans up on error or external cancellation', async () => {
  const makeFixture = ({ failPart2 = false } = {}) => {
    const objects = new Map();
    const uploads = new Map();
    let abortedSignals = 0;
    let abortCalls = 0;
    const client = {
      destroy() {},
      async send(command, { abortSignal } = {}) {
        const x = command.input, type = command.constructor.name;
        if (type === 'PutObjectCommand') { objects.set(x.Key, Buffer.from(x.Body)); return {}; }
        if (type === 'HeadObjectCommand') {
          if (!objects.has(x.Key)) { const err = Error('NotFound'); err.name = 'NotFound'; throw err; }
          return { ContentLength: objects.get(x.Key).length };
        }
        if (type === 'GetObjectCommand') {
          const bytes = objects.get(x.Key);
          return { ContentLength: bytes.length, Body: Readable.from([bytes]) };
        }
        if (type === 'CreateMultipartUploadCommand') { uploads.set('u1', { key: x.Key }); return { UploadId: 'u1' }; }
        if (type === 'UploadPartCommand') {
          if (failPart2 && x.PartNumber === 2) {
            await new Promise(resolve => setTimeout(resolve, 10));
            throw Error('InjectedPart2Failure');
          }
          await new Promise((resolve, reject) => {
            const timer = setTimeout(resolve, 200);
            abortSignal?.addEventListener('abort', () => {
              clearTimeout(timer);
              abortedSignals++;
              reject(Error('Aborted'));
            }, { once: true });
          });
          return { ETag: `"p${x.PartNumber}"` };
        }
        if (type === 'AbortMultipartUploadCommand') {
          abortCalls++;
          uploads.delete(x.UploadId);
          return {};
        }
        throw Error('Unexpected command ' + type);
      },
    };
    return { objects, uploads, client, stats: () => ({ abortedSignals, abortCalls }) };
  };

  // Case 1: Part 2 upload fails while Part 1 is still in flight.
  const f1 = makeFixture({ failPart2: true });
  const store1 = createStore(location, { client: f1.client, composeConcurrency: 3 });
  const block = Buffer.alloc(8 * 1024 * 1024, 0x55);
  await store1.put('err/b0', block);
  await store1.put('err/b1', block);
  await store1.put('err/b2', block);
  const parts = [0, 1, 2].map(i => ({ key: `err/b${i}`, size: String(block.length), digest: hash(block) }));
  await assert.rejects(store1.compose('err/out', parts));
  assert.equal(f1.uploads.size, 0);
  assert.equal(f1.stats().abortCalls, 1);
  assert.ok(f1.stats().abortedSignals >= 1);

  // Case 2: External AbortSignal cancels compose mid-upload.
  const f2 = makeFixture();
  const ac = new AbortController();
  const store2 = createStore(location, { client: f2.client, signal: ac.signal, composeConcurrency: 2 });
  await store2.put('cancel/b0', block);
  await store2.put('cancel/b1', block);
  setTimeout(() => ac.abort(), 25);
  await assert.rejects(store2.compose('cancel/out', [
    { key: 'cancel/b0', size: String(block.length), digest: hash(block) },
    { key: 'cancel/b1', size: String(block.length), digest: hash(block) },
  ]));
  assert.equal(f2.uploads.size, 0);
  assert.equal(f2.stats().abortCalls, 1);
});

test('long-lived store refreshes dynamic credentials on subsequent operations', async () => {
  let version = 1;
  const credsProvider = async () => ({
    accessKeyId: `AKIAVERSION${version}`,
    secretAccessKey: `SECRET${version}`,
    sessionToken: `TOKEN${version}`,
  });
  const client = { destroy() {}, async send() { return {}; } };
  const store = createStore(location, { client, credentials: credsProvider, closeClient: false });
  const first = await store.presignGet('ns/obj', 300);
  assert.ok(first.url.includes('AKIAVERSION1'));
  assert.ok(first.url.includes('TOKEN1'));
  version = 2;
  const second = await store.presignGet('ns/obj', 300);
  assert.ok(second.url.includes('AKIAVERSION2'));
  assert.ok(second.url.includes('TOKEN2'));
  store.close();
});

test('persistent bridge --pool reuses process and S3Client across requests with prefix isolation', async () => {
  const objects = new Map();
  const uploads = new Map();
  let uploadSeq = 1;
  const server = http.createServer(async (req, res) => {
    const chunks = [];
    for await (const c of req) chunks.push(c);
    const body = Buffer.concat(chunks);
    const url = new URL(req.url, 'http://127.0.0.1');
    const key = decodeURIComponent(url.pathname.slice(1));
    const q = url.searchParams;
    if (req.method === 'POST' && q.has('uploads')) {
      const id = `u${uploadSeq++}`;
      uploads.set(id, { key, parts: new Map() });
      res.writeHead(200, { 'Content-Type': 'application/xml' });
      res.end(`<InitiateMultipartUploadResult><Bucket>moonhub-test</Bucket><Key>${key}</Key><UploadId>${id}</UploadId></InitiateMultipartUploadResult>`);
      return;
    }
    if (req.method === 'PUT' && q.has('uploadId') && q.has('partNumber')) {
      uploads.get(q.get('uploadId')).parts.set(Number(q.get('partNumber')), body);
      res.writeHead(200, { ETag: `"p${q.get('partNumber')}"` });
      res.end();
      return;
    }
    if (req.method === 'POST' && q.has('uploadId')) {
      const up = uploads.get(q.get('uploadId'));
      const full = Buffer.concat([...up.parts.entries()].sort((a, b) => a[0] - b[0]).map(([, b]) => b));
      objects.set(up.key, full);
      uploads.delete(q.get('uploadId'));
      res.writeHead(200, { 'Content-Type': 'application/xml' });
      res.end(`<CompleteMultipartUploadResult><Bucket>moonhub-test</Bucket><Key>${up.key}</Key><ETag>"done"</ETag></CompleteMultipartUploadResult>`);
      return;
    }
    if (req.method === 'DELETE' && q.has('uploadId')) {
      uploads.delete(q.get('uploadId'));
      res.writeHead(204);
      res.end();
      return;
    }
    if (req.method === 'PUT') {
      if (req.headers['if-none-match'] === '*' && objects.has(key)) { res.writeHead(412); res.end(); return; }
      objects.set(key, body);
      res.writeHead(200, { ETag: '"ok"' });
      res.end();
      return;
    }
    if (req.method === 'HEAD') {
      const obj = objects.get(key);
      if (!obj) { res.writeHead(404); res.end(); return; }
      res.writeHead(200, { 'Content-Length': String(obj.length) });
      res.end();
      return;
    }
    if (req.method === 'GET') {
      const obj = objects.get(key);
      if (!obj) { res.writeHead(404); res.end(); return; }
      let slice = obj;
      if (req.headers.range) {
        const m = /^bytes=(\d+)-(\d+)$/.exec(req.headers.range);
        slice = obj.subarray(Number(m[1]), Number(m[2]) + 1);
      }
      res.writeHead(200, { 'Content-Length': String(slice.length) });
      res.end(slice);
      return;
    }
    if (req.method === 'DELETE') {
      objects.delete(key);
      res.writeHead(204);
      res.end();
      return;
    }
    res.writeHead(400);
    res.end();
  });
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  const { port } = server.address();
  const locA = { type: 's3', bucket: 'moonhub-test', region: 'us-west-2', prefix: 'tenant-a', endpoint: `http://127.0.0.1:${port}`, force_path_style: true };
  const locB = { ...locA, prefix: 'tenant-b' };

  const bridgePath = fileURLToPath(new URL('./bridge.mjs', import.meta.url));
  const child = spawn(process.execPath, [bridgePath, '--pool'], {
    env: { ...process.env, AWS_ACCESS_KEY_ID: 'test', AWS_SECRET_ACCESS_KEY: 'test' },
    stdio: ['pipe', 'pipe', 'pipe'],
  });
  let buf = Buffer.alloc(0);
  const iter = child.stdout[Symbol.asyncIterator]();
  const readLine = async () => {
    for (;;) {
      const i = buf.indexOf(10);
      if (i >= 0) { const line = buf.subarray(0, i); buf = buf.subarray(i + 1); return JSON.parse(line.toString('utf8')); }
      const { done, value } = await iter.next();
      if (done) throw Error('UnexpectedEOF');
      buf = buf.length ? Buffer.concat([buf, value]) : Buffer.from(value);
    }
  };
  const readExact = async n => {
    while (buf.length < n) {
      const { done, value } = await iter.next();
      if (done) throw Error('UnexpectedEOF');
      buf = buf.length ? Buffer.concat([buf, value]) : Buffer.from(value);
    }
    const out = buf.subarray(0, n);
    buf = buf.subarray(n);
    return out;
  };
  const call = async (operation, loc, request, body = Buffer.alloc(0)) => {
    child.stdin.write(JSON.stringify({ version: 1, operation, location: loc, request, body_size: body.length }) + '\n');
    if (body.length) child.stdin.write(body);
    return readLine();
  };

  try {
    assert.deepEqual(await call('verify', locA, {}), { ok: true, result: { version: 1 } });
    const data = Buffer.from('hello pooled bridge');
    assert.deepEqual(await call('put', locA, { key: 'ns/item', size: data.length }, data), { ok: true, result: {} });
    // Conditional collision returns clean error without terminating worker.
    assert.deepEqual(await call('put', locA, { key: 'ns/item', size: data.length }, data), { ok: false, error: 'Unavailable' });
    // Prefix isolation on the same pooled worker.
    assert.deepEqual(await call('head', locB, { key: 'ns/item' }), { ok: true, result: { exists: false } });
    assert.deepEqual(await call('head', locA, { key: 'ns/item' }), { ok: true, result: { exists: true, size: String(data.length) } });
    // Streaming read + trailer frame.
    const readHeader = await call('read', locA, { key: 'ns/item', size: String(data.length) });
    assert.deepEqual(readHeader, { ok: true, size: String(data.length) });
    assert.deepEqual(await readExact(data.length), data);
    assert.deepEqual(await readLine(), { ok: true });
    // Range read + trailer frame.
    const rangeHeader = await call('read_range', locA, { key: 'ns/item', offset: '6', length: 6 });
    assert.deepEqual(rangeHeader, { ok: true, size: '6' });
    assert.deepEqual(await readExact(6), Buffer.from('pooled'));
    assert.deepEqual(await readLine(), { ok: true });
    // Digest validation failure keeps worker alive.
    assert.deepEqual(
      await call('put_cas', locA, { key: 'cas/' + '0'.repeat(64), size: 3, sha256: '0'.repeat(64) }, Buffer.from('bad')),
      { ok: false, error: 'IntegrityFailure' },
    );
    // Compose works after prior errors on the same worker.
    const comp = await call('compose', locA, { key: 'ns/composed', parts: [{ key: 'ns/item', size: String(data.length), digest: hash(data) }] });
    assert.deepEqual(comp, { ok: true, result: { size: String(data.length), digest: 'sha256:' + hash(data) } });
    assert.equal(uploads.size, 0);
    // Clean shutdown on stdin EOF.
    child.stdin.end();
    const exitCode = await new Promise(resolve => child.once('close', resolve));
    assert.equal(exitCode, 0);
  } finally {
    child.kill('SIGTERM');
    server.close();
  }
});
