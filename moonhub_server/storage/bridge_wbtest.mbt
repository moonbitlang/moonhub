///|
fn store_with_pool(store : Store, pool : S3BridgePool) -> Store {
  { ..store, pool: Some(pool), }
}

///|
fn test_s3_store(
  helper : String,
  prefix : String,
  pool : S3BridgePool,
) -> Store raise {
  let config = Config::parse(
    {
      "artifacts": "remote",
      "caches": "remote",
      "backends": {
        "remote": {
          "type": "s3",
          "bucket": "demo-bucket",
          "region": "us-west-2",
          "prefix": prefix,
        },
      },
    },
    node="node",
    helper~,
  )
  store_with_pool(config.resolve(config.artifacts, legacy_root=""), pool)
}

///|
let mock_pool_bridge_script : String =
  #|import { createHash } from 'node:crypto';
  #|import { once } from 'node:events';
  #|
  #|if (!process.argv.includes('--pool')) process.exit(2);
  #|const write = async d => { if (!process.stdout.write(d)) await once(process.stdout, 'drain'); };
  #|const objects = new Map();
  #|const iter = process.stdin[Symbol.asyncIterator]();
  #|let pending = Buffer.alloc(0);
  #|async function pull() {
  #|  const { done, value } = await iter.next();
  #|  if (done) return false;
  #|  pending = pending.length ? Buffer.concat([pending, value]) : Buffer.from(value);
  #|  return true;
  #|}
  #|async function readLine() {
  #|  for (;;) {
  #|    const i = pending.indexOf(10);
  #|    if (i >= 0) {
  #|      const line = pending.subarray(0, i);
  #|      pending = pending.subarray(i + 1);
  #|      return line;
  #|    }
  #|    if (!(await pull())) return pending.length ? pending : null;
  #|  }
  #|}
  #|async function readExact(n) {
  #|  if (n === 0) return Buffer.alloc(0);
  #|  const out = Buffer.allocUnsafe(n);
  #|  let off = 0;
  #|  while (off < n) {
  #|    if (!pending.length && !(await pull())) process.exit(1);
  #|    const take = Math.min(n - off, pending.length);
  #|    pending.copy(out, off, 0, take);
  #|    off += take;
  #|    pending = pending.subarray(take);
  #|  }
  #|  return out;
  #|}
  #|for (;;) {
  #|  const raw = await readLine();
  #|  if (raw === null) break;
  #|  const req = JSON.parse(raw.toString('utf8'));
  #|  const body = await readExact(req.body_size ?? 0);
  #|  const { operation, location, request: args } = req;
  #|  const fullKey = `${location.bucket}/${location.prefix}/${args.key ?? ''}`;
  #|  if (args.key === 'fault/crash') process.exit(1);
  #|  if (args.key === 'fault/hang') {
  #|    await new Promise(resolve => setTimeout(resolve, 60000));
  #|  }
  #|  if (args.key === 'fault/slow') {
  #|    await new Promise(resolve => setTimeout(resolve, 150));
  #|    await write(JSON.stringify({ ok: true, result: { exists: false } }) + '\n');
  #|    continue;
  #|  }
  #|  if (operation === 'verify') {
  #|    await write(JSON.stringify({ ok: true, result: { version: 1 } }) + '\n');
  #|  } else if (operation === 'put') {
  #|    if (objects.has(fullKey)) {
  #|      await write(JSON.stringify({ ok: false, error: 'Unavailable' }) + '\n');
  #|    } else {
  #|      objects.set(fullKey, body);
  #|      await write(JSON.stringify({ ok: true, result: {} }) + '\n');
  #|    }
  #|  } else if (operation === 'put_cas') {
  #|    const actual = createHash('sha256').update(body).digest('hex');
  #|    if (actual !== args.sha256) {
  #|      await write(JSON.stringify({ ok: false, error: 'IntegrityFailure' }) + '\n');
  #|    } else {
  #|      objects.set(fullKey, body);
  #|      await write(JSON.stringify({ ok: true, result: {} }) + '\n');
  #|    }
  #|  } else if (operation === 'head') {
  #|    const val = objects.get(fullKey);
  #|    if (!val) {
  #|      await write(JSON.stringify({ ok: true, result: { exists: false } }) + '\n');
  #|    } else {
  #|      const sha256 = createHash('sha256').update(val).digest('hex');
  #|      await write(JSON.stringify({ ok: true, result: { exists: true, size: String(val.length), sha256 } }) + '\n');
  #|    }
  #|  } else if (operation === 'read') {
  #|    const val = objects.get(fullKey);
  #|    if (!val || val.length !== Number(args.size)) {
  #|      await write(JSON.stringify({ ok: false, error: 'IntegrityFailure' }) + '\n');
  #|      continue;
  #|    }
  #|    await write(JSON.stringify({ ok: true, size: String(val.length) }) + '\n');
  #|    for (let i = 0; i < val.length; i += 3) await write(val.subarray(i, i + 3));
  #|    await write(JSON.stringify({ ok: true }) + '\n');
  #|  } else if (operation === 'read_range') {
  #|    const val = objects.get(fullKey);
  #|    const off = Number(args.offset);
  #|    const len = Number(args.length);
  #|    if (!val || off + len > val.length) {
  #|      await write(JSON.stringify({ ok: false, error: 'IntegrityFailure' }) + '\n');
  #|      continue;
  #|    }
  #|    await write(JSON.stringify({ ok: true, size: String(len) }) + '\n');
  #|    await write(val.subarray(off, off + len));
  #|    await write(JSON.stringify({ ok: true }) + '\n');
  #|  } else if (operation === 'compose') {
  #|    if (objects.has(fullKey)) {
  #|      await write(JSON.stringify({ ok: false, error: 'Unavailable' }) + '\n');
  #|      continue;
  #|    }
  #|    const bufs = [];
  #|    let bad = false;
  #|    for (const p of args.parts) {
  #|      const pk = `${location.bucket}/${location.prefix}/${p.key}`;
  #|      const b = objects.get(pk);
  #|      if (!b || b.length !== Number(p.size) || createHash('sha256').update(b).digest('hex') !== p.digest) {
  #|        bad = true;
  #|        break;
  #|      }
  #|      bufs.push(b);
  #|    }
  #|    if (bad) {
  #|      await write(JSON.stringify({ ok: false, error: 'IntegrityFailure' }) + '\n');
  #|    } else {
  #|      const combined = Buffer.concat(bufs);
  #|      objects.set(fullKey, combined);
  #|      const digest = 'sha256:' + createHash('sha256').update(combined).digest('hex');
  #|      await write(JSON.stringify({ ok: true, result: { size: String(combined.length), digest } }) + '\n');
  #|    }
  #|  } else if (operation === 'remove') {
  #|    objects.delete(fullKey);
  #|    await write(JSON.stringify({ ok: true, result: {} }) + '\n');
  #|  } else if (operation === 'remove_namespace') {
  #|    const prefix = `${location.bucket}/${location.prefix}/${args.key}/`;
  #|    for (const k of [...objects.keys()]) if (k.startsWith(prefix)) objects.delete(k);
  #|    await write(JSON.stringify({ ok: true, result: {} }) + '\n');
  #|  } else {
  #|    await write(JSON.stringify({ ok: false, error: 'Unavailable' }) + '\n');
  #|  }
  #|}
  #|

///|
test "bridge requests preserve numeric upload size and decimal read and part sizes" {
  let store = resolve(
    "{\"type\":\"s3\",\"bucket\":\"demo\",\"region\":\"us-east-1\",\"prefix\":\"old\"}",
    legacy_root="",
  )
  let header : BridgeHeader = {
    version: 1,
    operation: "verify",
    location: store.descriptor,
    request: Verify,
  }
  assert_true(
    ToJson::to_json(header)
    is {
      "request": Object(empty),
      "location": { "type": "s3", "prefix": "old", .. },
      ..
    } &&
    empty.is_empty(),
  )
  assert_eq(
    ToJson::to_json((Put({ key: "a/b", size: 42, }) : BridgeRequest)),
    ({ "key": "a/b", "size": 42 } : Json),
  )
  assert_eq(
    ToJson::to_json((Read({ key: "a/b", size: "42", }) : BridgeRequest)),
    ({ "key": "a/b", "size": "42" } : Json),
  )
  let request : BridgeRequest = Compose({
    key: "a/c",
    parts: [{ key: "a/b", size: "42", digest: "d", }],
  })
  assert_true(
    ToJson::to_json(request)
    is {
      "parts": Array([{ "size": "42", "digest": "d", "key": "a/b", .. }]),
      ..
    },
  )
}

///|
async test "S3 bridge pool reuses workers, isolates prefixes, and preserves conditional and digest semantics" {
  let dir = @fs.tmpdir(prefix="moonhub-s3-pool-")
  defer @fs.rmdir(dir, recursive=true)
  let helper = dir + "/mock-bridge.mjs"
  @fs.write_file(helper, mock_pool_bridge_script)
  @async.with_task_group(group => {
    let pool = S3BridgePool::new(
      group,
      workers=1,
      max_pending=4,
      timeout_ms=5000,
    )
    defer pool.close()
    let store_a = test_s3_store(helper, "prefix_a", pool)
    let store_b = test_s3_store(helper, "prefix_b", pool)
    let hash = bytes => @crypto.bytes_to_hex_string(@crypto.sha256(bytes))

    store_a.put("ns/one", b"hello ")
    store_a.put("ns/two", b"world!")
    // Prefix isolation on the same reused worker.
    assert_eq(store_b.head("ns/one"), None)
    assert_eq(
      store_a.head("ns/one"),
      Some({ size: 6L, sha256: Some(hash(b"hello ")), }),
    )
    // Conditional write collision fails without killing the worker.
    let spawns_before = pool.worker_spawns
    try store_a.put("ns/one", b"overwrite") catch {
      Unavailable => ()
      err => raise err
    } noraise {
      _ => fail("overwrote existing object")
    }
    assert_eq(pool.worker_spawns, spawns_before)

    // Compose preserves order and validates digests.
    let composed = store_a.compose("ns/all", [
      { key: "ns/one", size: 6L, digest: hash(b"hello "), },
      { key: "ns/two", size: 6L, digest: hash(b"world!"), },
    ])
    assert_eq(composed.size, 12L)
    assert_eq(composed.digest, "sha256:" + hash(b"hello world!"))
    assert_eq(storage_test_read(store_a, "ns/all", 12L), b"hello world!")
    assert_eq(store_a.read_range("ns/all", 6L, 5), b"world")

    // Empty 0-byte CAS upload + streaming read works cleanly across frame boundaries.
    let empty_sha = hash(b"")
    ignore(store_a.put_stream("cas/" + empty_sha, 0L, empty_sha, () => None))
    assert_eq(storage_test_read(store_a, "cas/" + empty_sha, 0L), b"")
    assert_eq(
      store_a.head("cas/" + empty_sha),
      Some({ size: 0L, sha256: Some(empty_sha), }),
    )

    // Digest mismatch on compose keeps worker healthy.
    try
      ignore(
        store_a.compose("ns/bad", [
          { key: "ns/one", size: 6L, digest: "0".repeat(64), },
        ]),
      )
    catch {
      IntegrityFailure => ()
      err => raise err
    } noraise {
      _ => fail("accepted bad digest")
    }
    assert_eq(pool.worker_spawns, 1L)
    assert_true(pool.worker_reuses >= 10L)
  })
}

///|
async test "S3 bridge pool recovers from worker crash, timeout, cancellation, and enforces overload bounds" {
  let dir = @fs.tmpdir(prefix="moonhub-s3-pool-faults-")
  defer @fs.rmdir(dir, recursive=true)
  let helper = dir + "/mock-bridge.mjs"
  @fs.write_file(helper, mock_pool_bridge_script)
  @async.with_task_group(group => {
    let pool = S3BridgePool::new(
      group,
      workers=1,
      max_pending=1,
      max_calls=10,
      timeout_ms=250,
    )
    defer pool.close()
    let store = test_s3_store(helper, "faults", pool)

    // Warm up one worker.
    assert_eq(store.head("ok/missing"), None)
    assert_eq(pool.worker_spawns, 1L)

    // 1. Worker crash discards the dead process and subsequent request spawns a fresh one.
    try ignore(store.head("fault/crash")) catch {
      Unavailable => ()
      err => raise err
    } noraise {
      _ => fail("crashed worker did not fail request")
    }
    assert_eq(store.head("ok/after-crash"), None)
    assert_true(pool.worker_spawns >= 2L)

    // 2. Request timeout kills stalled worker and next request succeeds cleanly.
    try ignore(store.head("fault/hang")) catch {
      Unavailable => ()
      err => raise err
    } noraise {
      _ => fail("hung worker did not time out")
    }
    assert_eq(store.head("ok/after-timeout"), None)

    // 3. Cancellation terminates stalled worker cleanly and leaves pool usable.
    let cancelled = try {
      @async.with_timeout(50, () => ignore(store.head("fault/hang")))
      false
    } catch {
      @async.TimeoutError => true
      err => raise err
    }
    assert_true(cancelled)
    assert_eq(store.head("ok/after-cancel"), None)

    // 4. Overload protection rejects callers beyond max_pending with Unavailable.
    let overload_rejected = Ref(false)
    @async.with_task_group(inner => {
      inner.spawn_bg(() => ignore(store.head("fault/slow")))
      @async.sleep(20)
      try ignore(store.head("ok/excess")) catch {
        Unavailable => overload_rejected.val = true
        err => raise err
      } noraise {
        _ => ()
      }
    })
    assert_true(overload_rejected.val)
  })
}
