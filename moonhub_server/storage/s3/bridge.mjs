import { createS3Client, createStore } from './backend.mjs';
import { once } from 'node:events';

const MAX_HEADER_BYTES = 65536;
const MAX_BODY_BYTES = 128 * 1024 * 1024;
const MAX_CACHED_CLIENTS = 16;

const cancellation = new AbortController();
process.once('SIGTERM', () => cancellation.abort());
process.once('SIGINT', () => cancellation.abort());
const write = async data => {
  if (!process.stdout.write(data)) await once(process.stdout, 'drain');
};

class ProtocolError extends Error {}

function classifyError(error) {
  if (
    error?.message === 'InvalidConfiguration' ||
    error?.message === 'InvalidKey' ||
    error?.message === 'IntegrityFailure'
  ) {
    return error.message;
  }
  return 'Unavailable';
}

function clientCacheKey(location) {
  return JSON.stringify([
    location.bucket ?? '',
    location.region ?? '',
    location.endpoint ?? '',
    Boolean(location.force_path_style),
  ]);
}

function createClientCache() {
  const clients = new Map();
  return {
    get(location) {
      const key = clientCacheKey(location);
      let client = clients.get(key);
      if (client) {
        clients.delete(key);
        clients.set(key, client);
        return client;
      }
      client = createS3Client(location);
      if (clients.size >= MAX_CACHED_CLIENTS) {
        const oldestKey = clients.keys().next().value;
        const oldest = clients.get(oldestKey);
        clients.delete(oldestKey);
        oldest?.destroy();
      }
      clients.set(key, client);
      return client;
    },
    closeAll() {
      for (const client of clients.values()) client.destroy();
      clients.clear();
    },
  };
}

class FrameReader {
  constructor(stream) {
    this.iter = stream[Symbol.asyncIterator]();
    this.pending = Buffer.alloc(0);
    this.eof = false;
  }
  async pull() {
    if (this.eof) return false;
    const { done, value } = await this.iter.next();
    if (done) {
      this.eof = true;
      return false;
    }
    this.pending = this.pending.length ? Buffer.concat([this.pending, value]) : Buffer.from(value);
    return true;
  }
  async readLine(maxBytes) {
    const chunks = [];
    let total = 0;
    for (;;) {
      if (!this.pending.length) {
        const ok = await this.pull();
        if (!ok) {
          if (total === 0) return null;
          throw new ProtocolError('TruncatedHeader');
        }
      }
      const boundary = this.pending.indexOf(10);
      if (boundary >= 0) {
        const piece = this.pending.subarray(0, boundary);
        if (total + piece.length > maxBytes) throw new ProtocolError('HeaderTooLarge');
        chunks.push(piece);
        this.pending = this.pending.subarray(boundary + 1);
        return chunks.length === 1 ? chunks[0] : Buffer.concat(chunks, total + piece.length);
      }
      if (total + this.pending.length > maxBytes) throw new ProtocolError('HeaderTooLarge');
      chunks.push(this.pending);
      total += this.pending.length;
      this.pending = Buffer.alloc(0);
    }
  }
  async readExact(size) {
    if (size === 0) return Buffer.alloc(0);
    const out = Buffer.allocUnsafe(size);
    let offset = 0;
    while (offset < size) {
      if (!this.pending.length) {
        const ok = await this.pull();
        if (!ok) throw new ProtocolError('TruncatedBody');
      }
      const take = Math.min(size - offset, this.pending.length);
      this.pending.copy(out, offset, 0, take);
      offset += take;
      this.pending = this.pending.subarray(take);
    }
    return out;
  }
}

async function runOneShot() {
  const input = process.stdin[Symbol.asyncIterator]();
  let header = Buffer.alloc(0), rest = Buffer.alloc(0);
  for (;;) {
    const { done, value } = await input.next();
    if (done) throw Error('InvalidRequest');
    const boundary = value.indexOf(10);
    const prefix = boundary < 0 ? value : value.subarray(0, boundary);
    if (header.length + prefix.length > MAX_HEADER_BYTES) throw Error('InvalidRequest');
    header = Buffer.concat([header, prefix]);
    if (boundary >= 0) { rest = value.subarray(boundary + 1); break; }
  }
  const request = JSON.parse(header.toString('utf8'));
  if (request.version !== 1 || !request.request || !request.location) throw Error('InvalidRequest');
  const store = createStore(request.location, { signal: cancellation.signal });
  try {
    const { operation, request: args } = request;
    let result = {};
    if (operation === 'verify') { result = { version: 1 }; }
    else if (operation === 'put') {
      if (!Number.isSafeInteger(args.size) || args.size < 1 || args.size > MAX_BODY_BYTES) throw Error('InvalidRequest');
      const bytes = Buffer.allocUnsafe(args.size); let offset = 0;
      const accept = chunk => {
        if (offset + chunk.length > bytes.length) throw Error('InvalidRequest');
        chunk.copy(bytes, offset); offset += chunk.length;
      };
      accept(rest);
      for (;;) { const next = await input.next(); if (next.done) break; accept(next.value); }
      if (offset !== bytes.length) throw Error('InvalidRequest');
      await store.put(args.key, bytes);
    } else if (operation === 'put_cas') {
      if (!Number.isSafeInteger(args.size) || args.size < 0 || args.size > MAX_BODY_BYTES) throw Error('InvalidRequest');
      const bytes = Buffer.allocUnsafe(args.size); let offset = 0;
      const accept = chunk => {
        if (offset + chunk.length > bytes.length) throw Error('InvalidRequest');
        chunk.copy(bytes, offset); offset += chunk.length;
      };
      accept(rest);
      for (;;) { const next = await input.next(); if (next.done) break; accept(next.value); }
      if (offset !== bytes.length) throw Error('InvalidRequest');
      result = await store.putCas(args.key, bytes, args.sha256);
    } else if (operation === 'head') { result = await store.head(args.key); }
    else if (operation === 'presign_put') { result = await store.presignPut(args.key, args.size, args.sha256, args.expires_in); }
    else if (operation === 'presign_get') { result = await store.presignGet(args.key, args.expires_in); }
    else if (operation === 'compose') { result = await store.compose(args.key, args.parts); }
    else if (operation === 'remove') { await store.remove(args.key); }
    else if (operation === 'remove_namespace') { await store.removeNamespace(args.key); }
    else if (operation === 'read') {
      const body = await store.read(args.key, args.size);
      try {
        await write(JSON.stringify({ ok: true }) + '\n');
        for await (const chunk of body) await write(chunk);
      } finally { body.destroy(); }
      return;
    } else if (operation === 'read_range') {
      const body = await store.readRange(args.key, args.offset, args.length);
      try {
        await write(JSON.stringify({ ok: true }) + '\n');
        for await (const chunk of body) await write(chunk);
      } finally { body.destroy(); }
      return;
    } else throw Error('InvalidOperation');
    await write(JSON.stringify(result));
  } finally { store.close(); }
}

async function runPool() {
  const reader = new FrameReader(process.stdin);
  const cache = createClientCache();
  try {
    for (;;) {
      if (cancellation.signal.aborted) break;
      const line = await reader.readLine(MAX_HEADER_BYTES);
      if (line === null) break;
      let request;
      try {
        request = JSON.parse(line.toString('utf8'));
      } catch {
        throw new ProtocolError('InvalidJson');
      }
      if (request?.version !== 1 || !request.request || !request.location || typeof request.operation !== 'string') {
        throw new ProtocolError('InvalidRequest');
      }
      const { operation, request: args } = request;
      const bodySize = request.body_size ?? 0;
      if (!Number.isSafeInteger(bodySize) || bodySize < 0 || bodySize > MAX_BODY_BYTES) {
        throw new ProtocolError('InvalidBodySize');
      }
      if (operation === 'put') {
        if (!Number.isSafeInteger(args.size) || args.size < 1 || args.size !== bodySize) {
          throw new ProtocolError('InvalidPutSize');
        }
      } else if (operation === 'put_cas') {
        if (!Number.isSafeInteger(args.size) || args.size < 0 || args.size !== bodySize) {
          throw new ProtocolError('InvalidPutCasSize');
        }
      } else if (bodySize !== 0) {
        throw new ProtocolError('UnexpectedBody');
      }
      const bodyBytes = await reader.readExact(bodySize);

      if (operation === 'verify') {
        try {
          cache.get(request.location);
          await write(JSON.stringify({ ok: true, result: { version: 1 } }) + '\n');
        } catch (error) {
          await write(JSON.stringify({ ok: false, error: classifyError(error) }) + '\n');
        }
        continue;
      }

      let store;
      try {
        const client = cache.get(request.location);
        store = createStore(request.location, {
          signal: cancellation.signal,
          client,
          closeClient: false,
        });
      } catch (error) {
        await write(JSON.stringify({ ok: false, error: classifyError(error) }) + '\n');
        continue;
      }

      try {
        if (operation === 'read' || operation === 'read_range') {
          const expectedSize = operation === 'read' ? Number(args.size) : Number(args.length);
          if (!Number.isSafeInteger(expectedSize) || expectedSize < 0) {
            await write(JSON.stringify({ ok: false, error: 'IntegrityFailure' }) + '\n');
            continue;
          }
          let body;
          try {
            body = operation === 'read'
              ? await store.read(args.key, args.size)
              : await store.readRange(args.key, args.offset, args.length);
          } catch (error) {
            await write(JSON.stringify({ ok: false, error: classifyError(error) }) + '\n');
            continue;
          }
          // Once the streaming header is written, any mid-stream mismatch or error
          // aborts this worker so framing can never desynchronize across requests.
          let sent = 0;
          try {
            await write(JSON.stringify({ ok: true, size: String(expectedSize) }) + '\n');
            for await (const chunk of body) {
              sent += chunk.length;
              if (sent > expectedSize) throw new ProtocolError('StreamOverflow');
              await write(chunk);
            }
          } finally {
            body.destroy();
          }
          if (sent !== expectedSize) throw new ProtocolError('StreamTruncated');
          await write(JSON.stringify({ ok: true }) + '\n');
          continue;
        }

        let result = {};
        if (operation === 'put') { await store.put(args.key, bodyBytes); }
        else if (operation === 'put_cas') { result = await store.putCas(args.key, bodyBytes, args.sha256); }
        else if (operation === 'head') { result = await store.head(args.key); }
        else if (operation === 'presign_put') { result = await store.presignPut(args.key, args.size, args.sha256, args.expires_in); }
        else if (operation === 'presign_get') { result = await store.presignGet(args.key, args.expires_in); }
        else if (operation === 'compose') { result = await store.compose(args.key, args.parts); }
        else if (operation === 'remove') { await store.remove(args.key); }
        else if (operation === 'remove_namespace') { await store.removeNamespace(args.key); }
        else {
          await write(JSON.stringify({ ok: false, error: 'Unavailable' }) + '\n');
          continue;
        }
        await write(JSON.stringify({ ok: true, result }) + '\n');
      } catch (error) {
        if (error instanceof ProtocolError) throw error;
        await write(JSON.stringify({ ok: false, error: classifyError(error) }) + '\n');
      } finally {
        store.close();
      }
    }
  } finally {
    cache.closeAll();
  }
}

const main = process.argv.includes('--pool') ? runPool : runOneShot;
main().catch(() => {
  // Do not disclose provider diagnostics, object names, signed URLs or credentials.
  process.stderr.write('S3 storage operation failed\n');
  process.exitCode = 1;
});
