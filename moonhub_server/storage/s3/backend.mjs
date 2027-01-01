import {
  S3Client, PutObjectCommand, GetObjectCommand, HeadObjectCommand, DeleteObjectCommand,
  CreateMultipartUploadCommand, UploadPartCommand, CompleteMultipartUploadCommand,
  AbortMultipartUploadCommand, ListMultipartUploadsCommand,
  ListObjectsV2Command, DeleteObjectsCommand,
} from '@aws-sdk/client-s3';
import { SignatureV4 } from '@smithy/signature-v4';
import { createHash, createHmac } from 'node:crypto';

class NodeSha256 {
  constructor(secret) {
    this.hash = secret ? createHmac('sha256', secret) : createHash('sha256');
  }
  update(data) {
    this.hash.update(data);
  }
  digest() {
    return Promise.resolve(new Uint8Array(this.hash.digest()));
  }
}

const partBytes = 8 * 1024 * 1024;
const maximumBytes = 2 * 1024 * 1024 * 1024;
const defaultComposeConcurrency = 3;
const maxComposeConcurrency = 6;
const validSegment = s => typeof s === 'string' && /^[A-Za-z0-9_-]+$/.test(s);

function resolveComposeConcurrency(option) {
  const raw = option ?? Number(process.env.MOONHUB_S3_COMPOSE_CONCURRENCY ?? defaultComposeConcurrency);
  if (!Number.isFinite(raw)) return defaultComposeConcurrency;
  return Math.min(maxComposeConcurrency, Math.max(1, Math.trunc(raw)));
}

function combineSignals(a, b) {
  if (!a) return b;
  if (!b) return a;
  if (typeof AbortSignal.any === 'function') return AbortSignal.any([a, b]);
  const controller = new AbortController();
  const abort = () => controller.abort();
  if (a.aborted || b.aborted) {
    controller.abort();
    return controller.signal;
  }
  a.addEventListener('abort', abort, { once: true });
  b.addEventListener('abort', abort, { once: true });
  return controller.signal;
}

function validateLocation(location) {
  if (location?.type !== 's3' || !/^[a-z0-9.-]{3,63}$/.test(location.bucket ?? '') ||
      !/^[A-Za-z0-9-]{1,64}$/.test(location.region ?? '') ||
      !location.prefix?.split('/').every(validSegment)) throw Error('InvalidConfiguration');
  if (location.endpoint) {
    const endpoint = new URL(location.endpoint);
    if (endpoint.username || endpoint.password || endpoint.search || endpoint.hash ||
        (endpoint.protocol !== 'https:' && !(endpoint.protocol === 'http:' && endpoint.hostname === '127.0.0.1'))) {
      throw Error('InvalidConfiguration');
    }
  }
}

export function createS3Client(location) {
  validateLocation(location);
  return new S3Client({
    region: location.region,
    endpoint: location.endpoint,
    forcePathStyle: location.force_path_style ?? false,
    maxAttempts: 3,
    requestHandler: { connectionTimeout: 5000, requestTimeout: 30000 },
  });
}

export function createStore(
  location,
  { signal, client, credentials, closeClient = true, composeConcurrency } = {},
) {
  validateLocation(location);
  client ??= createS3Client(location);
  const Bucket = location.bucket;
  const uploadConcurrency = resolveComposeConcurrency(composeConcurrency);
  const send = (command, overrideSignal = signal) =>
    client.send(command, overrideSignal ? { abortSignal: overrideSignal } : {});
  const key = value => {
    if (typeof value !== 'string' || value.length > 256 || value.split('/').length !== 2 ||
        !value.split('/').every(validSegment)) throw Error('InvalidKey');
    return `${location.prefix}/${value}`;
  };
  const read = async (value, size, overrideSignal = signal) => {
    const response = await send(new GetObjectCommand({ Bucket, Key: key(value) }), overrideSignal);
    if (response.ContentLength !== Number(size)) {
      response.Body?.destroy();
      throw Error('IntegrityFailure');
    }
    return response.Body;
  };
  const readRange = async (value, offset, length) => {
    const start = Number(offset);
    const len = Number(length);
    if (!Number.isSafeInteger(start) || start < 0 || !Number.isSafeInteger(len) || len < 1 || len > 67108864) {
      throw Error('IntegrityFailure');
    }
    const end = start + len - 1;
    const response = await send(new GetObjectCommand({ Bucket, Key: key(value), Range: `bytes=${start}-${end}` }));
    if (response.ContentLength !== len) {
      response.Body?.destroy();
      throw Error('IntegrityFailure');
    }
    return response.Body;
  };
  const presignTarget = fullKey => {
    const encodedKey = fullKey.split('/').map(encodeURIComponent).join('/');
    if (location.endpoint) {
      const base = new URL(location.endpoint);
      const basePath = base.pathname.replace(/\/+$/, '');
      const hostname = location.force_path_style ? base.hostname : `${Bucket}.${base.hostname}`;
      const path = location.force_path_style
        ? `${basePath}/${encodeURIComponent(Bucket)}/${encodedKey}`
        : `${basePath}/${encodedKey}`;
      return {
        protocol: base.protocol,
        hostname,
        port: base.port ? Number(base.port) : undefined,
        path,
        hostHeader: base.port ? `${hostname}:${base.port}` : hostname,
      };
    }
    if (location.force_path_style) {
      const hostname = `s3.${location.region}.amazonaws.com`;
      return { protocol: 'https:', hostname, path: `/${encodeURIComponent(Bucket)}/${encodedKey}`, hostHeader: hostname };
    }
    const hostname = `${Bucket}.s3.${location.region}.amazonaws.com`;
    return { protocol: 'https:', hostname, path: `/${encodedKey}`, hostHeader: hostname };
  };
  const presign = async ({ method, fullKey, headers = {}, expiresIn = 900, unhoistableHeaders = [] }) => {
    const ttl = Number(expiresIn);
    if (!Number.isSafeInteger(ttl) || ttl < 60 || ttl > 3600) throw Error('IntegrityFailure');
    const resolvedCreds = typeof credentials === 'function'
      ? await credentials()
      : credentials ?? (await client.config.credentials());
    const target = presignTarget(fullKey);
    const signer = new SignatureV4({
      credentials: resolvedCreds,
      region: location.region,
      service: 's3',
      sha256: NodeSha256,
      uriEscapePath: false,
    });
    const signed = await signer.presign({
      method,
      protocol: target.protocol,
      hostname: target.hostname,
      port: target.port,
      path: target.path,
      headers: { host: target.hostHeader, ...headers },
    }, {
      expiresIn: ttl,
      unhoistableHeaders: new Set(unhoistableHeaders),
    });
    const query = new URLSearchParams();
    for (const [k, v] of Object.entries(signed.query ?? {})) {
      if (Array.isArray(v)) for (const item of v) query.append(k, String(item));
      else if (v != null) query.append(k, String(v));
    }
    const portPart = signed.port ? `:${signed.port}` : '';
    return { url: `${signed.protocol}//${signed.hostname}${portPart}${signed.path}?${query.toString()}`, expires_in: ttl };
  };
  return {
    close: () => { if (closeClient) client.destroy(); },
    async put(value, bytes) {
      if (!Buffer.isBuffer(bytes) || !bytes.length || bytes.length > 128 * 1024 * 1024) throw Error('IntegrityFailure');
      await send(new PutObjectCommand({ Bucket, Key: key(value), Body: bytes, ContentLength: bytes.length, IfNoneMatch: "*" }));
    },
    async putCas(value, bytes, expectedSha256) {
      if (!Buffer.isBuffer(bytes) || bytes.length > 128 * 1024 * 1024 || !/^[0-9a-f]{64}$/.test(expectedSha256 ?? '')) {
        throw Error('IntegrityFailure');
      }
      const actual = createHash('sha256').update(bytes).digest('hex');
      if (actual !== expectedSha256) throw Error('IntegrityFailure');
      const Key = key(value);
      const ChecksumSHA256 = Buffer.from(expectedSha256, 'hex').toString('base64');
      try {
        await send(new PutObjectCommand({
          Bucket, Key, Body: bytes, ContentLength: bytes.length, ChecksumSHA256, IfNoneMatch: '*',
        }));
      } catch (error) {
        if (error.$metadata?.httpStatusCode === 412 || error.name === 'PreconditionFailed' || error.message === 'PreconditionFailed') {
          const existing = await this.head(value);
          if (existing.exists && Number(existing.size) === bytes.length) return {};
        }
        throw error;
      }
      return {};
    },
    async head(value) {
      const Key = key(value);
      try {
        const response = await send(new HeadObjectCommand({ Bucket, Key, ChecksumMode: 'ENABLED' }));
        const sha256 = typeof response.ChecksumSHA256 === 'string' && response.ChecksumSHA256.length > 0
          ? Buffer.from(response.ChecksumSHA256, 'base64').toString('hex')
          : undefined;
        return {
          exists: true,
          size: String(response.ContentLength ?? 0),
          ...(sha256 && /^[0-9a-f]{64}$/.test(sha256) ? { sha256 } : {}),
        };
      } catch (error) {
        if (error.$metadata?.httpStatusCode === 404 || error.name === 'NotFound' || error.name === 'NoSuchKey') {
          return { exists: false };
        }
        throw error;
      }
    },
    async presignPut(value, size, sha256Hex, expiresIn = 900) {
      const length = Number(size);
      if (!Number.isSafeInteger(length) || length < 0 || !/^[0-9a-f]{64}$/.test(sha256Hex ?? '')) {
        throw Error('IntegrityFailure');
      }
      const checksumB64 = Buffer.from(sha256Hex, 'hex').toString('base64');
      const signed = await presign({
        method: 'PUT',
        fullKey: key(value),
        headers: {
          'content-length': String(length),
          'x-amz-checksum-sha256': checksumB64,
        },
        expiresIn,
        unhoistableHeaders: ['content-length', 'x-amz-checksum-sha256'],
      });
      return {
        url: signed.url,
        headers: {
          'Content-Length': String(length),
          'x-amz-checksum-sha256': checksumB64,
        },
        expires_in: signed.expires_in,
      };
    },
    async presignGet(value, expiresIn = 900) {
      const signed = await presign({
        method: 'GET',
        fullKey: key(value),
        expiresIn,
      });
      return { url: signed.url, headers: {}, expires_in: signed.expires_in };
    },
    read,
    readRange,
    async compose(value, parts) {
      const Key = key(value);
      if (!Array.isArray(parts) || !parts.length || parts.length > 256) throw Error('InvalidKey');
      let expectedTotal = 0;
      for (const part of parts) {
        key(part.key);
        const size = Number(part.size);
        if (part.key.split('/')[0] !== value.split('/')[0] || !Number.isSafeInteger(size) || size < 1 ||
            size > 128 * 1024 * 1024 || !/^[0-9a-f]{64}$/.test(part.digest)) throw Error('IntegrityFailure');
        expectedTotal += size;
      }
      if (expectedTotal > maximumBytes) throw Error('IntegrityFailure');
      // Generation keys are allocated uniquely by Pipeline. This explicit check
      // also protects retries on compatible services that ignore conditional
      // multipart completion; AWS additionally enforces If-None-Match below.
      let exists = true;
      try { await send(new HeadObjectCommand({ Bucket, Key })); }
      catch (error) {
        if (error.$metadata?.httpStatusCode !== 404 && error.name !== 'NotFound') throw error;
        exists = false;
      }
      if (exists) throw Error('PreconditionFailed');
      const { UploadId } = await send(new CreateMultipartUploadCommand({ Bucket, Key }));
      let success = false;
      const composeAbort = new AbortController();
      const composeSignal = combineSignals(signal, composeAbort.signal);
      const inFlight = new Set();
      let prefetched = null;
      const destroyPrefetched = async () => {
        if (!prefetched) return;
        const pending = prefetched;
        prefetched = null;
        try {
          const stream = await pending;
          stream?.destroy?.();
        } catch {}
      };
      try {
        const completed = [];
        const fullHash = createHash('sha256');
        let nextPartNumber = 1;
        let firstUploadError = null;
        const scheduleUpload = async body => {
          if (firstUploadError) throw firstUploadError;
          while (inFlight.size >= uploadConcurrency) {
            await Promise.race(inFlight);
            if (firstUploadError) throw firstUploadError;
          }
          const PartNumber = nextPartNumber++;
          const task = (async () => {
            const response = await send(
              new UploadPartCommand({ Bucket, Key, UploadId, PartNumber, Body: body, ContentLength: body.length }),
              composeSignal,
            );
            completed[PartNumber - 1] = { PartNumber, ETag: response.ETag };
          })().catch(err => {
            if (!firstUploadError) {
              firstUploadError = err;
              composeAbort.abort();
            }
          });
          inFlight.add(task);
          task.finally(() => inFlight.delete(task));
        };
        let buffer = Buffer.allocUnsafe(partBytes), used = 0, total = 0;
        // Repack the ordered stream into bounded 8 MiB parts without a disk spool,
        // overlapping bounded part uploads and 1-ahead source part reads while
        // preserving exact part numbers and byte order.
        for (let i = 0; i < parts.length; i++) {
          if (firstUploadError) throw firstUploadError;
          if (composeSignal.aborted) throw Error('Aborted');
          const part = parts[i];
          const bodyPromise = prefetched ?? read(part.key, part.size, composeSignal);
          prefetched = null;
          if (i + 1 < parts.length) {
            const nextPart = parts[i + 1];
            prefetched = read(nextPart.key, nextPart.size, composeSignal);
            // Prevent unhandledRejection if the current part fails before awaiting prefetched.
            prefetched.catch(() => {});
          }
          const body = await bodyPromise;
          const hash = createHash('sha256');
          let length = 0;
          try {
            for await (const chunk of body) {
              if (firstUploadError) throw firstUploadError;
              if (composeSignal.aborted) throw Error('Aborted');
              length += chunk.length;
              if (length > Number(part.size)) throw Error('IntegrityFailure');
              hash.update(chunk); fullHash.update(chunk); total += chunk.length;
              for (let offset = 0; offset < chunk.length;) {
                const copied = Math.min(partBytes - used, chunk.length - offset);
                chunk.copy(buffer, used, offset, offset + copied);
                used += copied; offset += copied;
                if (used === partBytes) {
                  const fullBuffer = buffer;
                  used = 0;
                  await scheduleUpload(fullBuffer);
                  buffer = Buffer.allocUnsafe(partBytes);
                }
              }
            }
          } finally { body.destroy(); }
          if (length !== Number(part.size) || hash.digest('hex') !== part.digest) throw Error('IntegrityFailure');
        }
        if (used) await scheduleUpload(buffer.subarray(0, used));
        if (inFlight.size) await Promise.all(inFlight);
        if (firstUploadError) throw firstUploadError;
        if (total !== expectedTotal) throw Error('IntegrityFailure');
        await send(
          new CompleteMultipartUploadCommand({ Bucket, Key, UploadId, IfNoneMatch: '*', MultipartUpload: { Parts: completed } }),
          composeSignal,
        );
        success = true;
        return { size: String(total), digest: `sha256:${fullHash.digest('hex')}` };
      } finally {
        if (!success) {
          composeAbort.abort();
          await Promise.allSettled([...inFlight]);
          await destroyPrefetched();
          // A durable application deletion intent and the bucket's incomplete
          // upload lifecycle rule cover a crash or an unsuccessful abort.
          await client.send(new AbortMultipartUploadCommand({ Bucket, Key, UploadId })).catch(() => {});
        }
      }
    },
    async remove(value) {
      const Key = key(value);
      let KeyMarker, UploadIdMarker;
      do {
        const page = await send(new ListMultipartUploadsCommand({ Bucket, Prefix: Key, KeyMarker, UploadIdMarker }));
        for (const upload of page.Uploads ?? []) {
          if (upload.Key === Key) await send(new AbortMultipartUploadCommand({ Bucket, Key, UploadId: upload.UploadId }));
        }
        KeyMarker = page.IsTruncated ? page.NextKeyMarker : undefined;
        UploadIdMarker = page.IsTruncated ? page.NextUploadIdMarker : undefined;
      } while (KeyMarker);
      await send(new DeleteObjectCommand({ Bucket, Key }));
    },
    async removeNamespace(value) {
      if (!validSegment(value)) throw Error('InvalidKey');
      const Prefix = `${location.prefix}/${value}/`;
      // Abort uploads as well as deleting objects. Neither operation alone
      // releases all storage after a killed multipart finalization.
      let KeyMarker, UploadIdMarker;
      do {
        const page = await send(new ListMultipartUploadsCommand({ Bucket, Prefix, KeyMarker, UploadIdMarker }));
        for (const upload of page.Uploads ?? []) {
          await send(new AbortMultipartUploadCommand({ Bucket, Key: upload.Key, UploadId: upload.UploadId }));
        }
        KeyMarker = page.IsTruncated ? page.NextKeyMarker : undefined;
        UploadIdMarker = page.IsTruncated ? page.NextUploadIdMarker : undefined;
      } while (KeyMarker);
      for (;;) {
        const page = await send(new ListObjectsV2Command({ Bucket, Prefix, MaxKeys: 1000 }));
        if (!page.Contents?.length) break;
        const command = new DeleteObjectsCommand({ Bucket, Delete: { Objects: page.Contents.map(({ Key }) => ({ Key })), Quiet: true } });
        // Some S3-compatible servers require Content-MD5 for multi-delete even
        // when the SDK also sends a flexible checksum. Hash the SDK's exact XML.
        command.middlewareStack.add(next => async args => {
          args.request.headers['content-md5'] = createHash('md5').update(args.request.body).digest('base64');
          return next(args);
        }, { step: 'build', name: 'multiDeleteMd5' });
        const result = await send(command);
        if (result.Errors?.length) throw Error('DeletionFailure');
      }
    },
  };
}
