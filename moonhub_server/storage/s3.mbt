///|
priv enum BridgeRequest {
  Verify
  Read(ReadObject)
  ReadRange(ReadRangeObject)
  Put(PutObject)
  PutCas(PutCasObject)
  Compose(ComposeObject)
  Remove(ObjectKey)
  Head(ObjectKey)
  PresignPut(PresignPutObject)
  PresignGet(PresignGetObject)
}

///|
impl ToJson for BridgeRequest with fn to_json(self) {
  match self {
    Verify => {}
    Read(v) => ToJson::to_json(v)
    ReadRange(v) => ToJson::to_json(v)
    Put(v) => ToJson::to_json(v)
    PutCas(v) => ToJson::to_json(v)
    Compose(v) => ToJson::to_json(v)
    Remove(v) => ToJson::to_json(v)
    Head(v) => ToJson::to_json(v)
    PresignPut(v) => ToJson::to_json(v)
    PresignGet(v) => ToJson::to_json(v)
  }
}

///|
#derive(ToJson)
priv struct BridgeHeader {
  version : Int32
  operation : String
  location : Location
  request : BridgeRequest
}

///|
#derive(ToJson)
priv struct PoolBridgeHeader {
  version : Int32
  operation : String
  location : Location
  request : BridgeRequest
  body_size : Int32
}

///|
#derive(FromJson)
priv struct BridgeResponse {
  version : Int32?
  size : String?
  digest : String?
  exists : Bool?
  sha256 : String?
  url : String?
  headers : Map[String, String]?
  expires_in : Int32?
}

///|
#derive(FromJson)
priv struct PoolCommandReply {
  ok : Bool
  result : Json?
  error : String?
}

///|
#derive(FromJson)
priv struct PoolReadHeader {
  ok : Bool
  size : String?
  error : String?
}

///|
#derive(ToJson)
priv struct PutCasObject {
  key : String
  size : Int32
  sha256 : String
}

///|
#derive(ToJson)
priv struct PresignPutObject {
  key : String
  size : String
  sha256 : String
  expires_in : Int32
}

///|
#derive(ToJson)
priv struct PresignGetObject {
  key : String
  expires_in : Int32
}

///|
#derive(FromJson)
priv struct ReadResponse {
  ok : Bool
}

///|
#derive(ToJson)
priv struct ReadObject {
  key : String
  size : String
}

///|
#derive(ToJson)
priv struct ReadRangeObject {
  key : String
  offset : String
  length : Int32
}

///|
const DEFAULT_S3_BRIDGE_WORKERS : Int32 = 4

///|
const MAX_S3_BRIDGE_WORKERS : Int32 = 16

///|
const DEFAULT_S3_BRIDGE_MAX_CALLS : Int32 = 1024

///|
const DEFAULT_S3_BRIDGE_IDLE_TTL_MS : Int64 = 600000L

///|
const DEFAULT_S3_BRIDGE_TIMEOUT_MS : Int32 = 600000

///|
priv struct PooledS3Worker {
  writer : @process.WriteToProcess
  reader : @process.ReadFromProcess
  task : @async.Task[Int32]
  mut uses : Int32
  mut last_used_ms : Int64
}

///|
fn PooledS3Worker::close(self : PooledS3Worker) -> Unit {
  self.writer.close()
  self.reader.close()
  self.task.cancel()
}

///|
priv struct S3BridgePool {
  group : @async.TaskGroup[Unit]
  slots : @async.Semaphore
  max_idle : Int32
  max_pending : Int32
  max_calls : Int32
  idle_ttl_ms : Int64
  timeout_ms : Int32
  idle : Map[String, Array[PooledS3Worker]]
  mut pending : Int32
  mut worker_reuses : Int64
  mut worker_spawns : Int64
}

///|
let active_s3_bridge_pool : Ref[S3BridgePool?] = Ref(None)

///|
fn parse_s3_pool_limit(
  raw : String?,
  default_value : Int32,
  min_value : Int32,
  max_value : Int32,
) -> Int32 {
  match raw {
    Some(text) => {
      let trimmed = text.trim()
      if trimmed.is_empty() {
        default_value
      } else {
        let parsed = Some(@string.parse_int(trimmed)) catch { _ => None }
        match parsed {
          Some(v) if v < min_value => min_value
          Some(v) if v > max_value => max_value
          Some(v) => v
          None => default_value
        }
      }
    }
    None => default_value
  }
}

///|
fn S3BridgePool::new(
  group : @async.TaskGroup[Unit],
  workers? : Int32,
  max_pending? : Int32,
  max_calls? : Int32,
  idle_ttl_ms? : Int64,
  timeout_ms? : Int32,
) -> S3BridgePool {
  let count = match workers {
    Some(n) if n < 1 => 1
    Some(n) if n > MAX_S3_BRIDGE_WORKERS => MAX_S3_BRIDGE_WORKERS
    Some(n) => n
    None =>
      parse_s3_pool_limit(
        @env.get_env_var("MOONHUB_S3_BRIDGE_WORKERS"),
        DEFAULT_S3_BRIDGE_WORKERS,
        1,
        MAX_S3_BRIDGE_WORKERS,
      )
  }
  let queue_limit = match max_pending {
    Some(n) if n < count => count
    Some(n) => n
    None =>
      parse_s3_pool_limit(
        @env.get_env_var("MOONHUB_S3_BRIDGE_MAX_PENDING"),
        count * 8,
        count,
        count * 64,
      )
  }
  let calls_limit = match max_calls {
    Some(n) if n < 1 => 1
    Some(n) => n
    None =>
      parse_s3_pool_limit(
        @env.get_env_var("MOONHUB_S3_BRIDGE_MAX_CALLS"),
        DEFAULT_S3_BRIDGE_MAX_CALLS,
        1,
        100000,
      )
  }
  let ttl = match idle_ttl_ms {
    Some(ms) if ms > 0L => ms
    _ =>
      parse_s3_pool_limit(
        @env.get_env_var("MOONHUB_S3_BRIDGE_IDLE_TTL_MS"),
        DEFAULT_S3_BRIDGE_IDLE_TTL_MS.to_int(),
        1000,
        3600000,
      ).to_int64()
  }
  let deadline = match timeout_ms {
    Some(ms) if ms > 0 => ms
    _ => DEFAULT_S3_BRIDGE_TIMEOUT_MS
  }
  {
    group,
    slots: @async.Semaphore(count),
    max_idle: count,
    max_pending: queue_limit,
    max_calls: calls_limit,
    idle_ttl_ms: ttl,
    timeout_ms: deadline,
    idle: Map([]),
    pending: 0,
    worker_reuses: 0L,
    worker_spawns: 0L,
  }
}

///|
fn S3BridgePool::close(self : S3BridgePool) -> Unit {
  for _, bucket in self.idle {
    while bucket.pop() is Some(worker) {
      worker.close()
    }
  }
  self.idle.clear()
}

///|
pub fn configure_s3_bridge_pool(
  group : @async.TaskGroup[Unit],
  workers? : Int32,
  max_pending? : Int32,
  timeout_ms? : Int32,
) -> Unit {
  close_s3_bridge_pool()
  active_s3_bridge_pool.val = Some(
    S3BridgePool::new(group, workers?, max_pending?, timeout_ms?),
  )
}

///|
pub fn close_s3_bridge_pool() -> Unit {
  if active_s3_bridge_pool.val is Some(pool) {
    pool.close()
    active_s3_bridge_pool.val = None
  }
}

///|
pub fn s3_bridge_pool_reuses() -> Int64 {
  match active_s3_bridge_pool.val {
    Some(pool) => pool.worker_reuses
    None => 0L
  }
}

///|
pub fn s3_bridge_pool_spawns() -> Int64 {
  match active_s3_bridge_pool.val {
    Some(pool) => pool.worker_spawns
    None => 0L
  }
}

///|
fn Store::effective_bridge_pool(self : Store) -> S3BridgePool? {
  match self.pool {
    Some(pool) => Some(pool)
    None => active_s3_bridge_pool.val
  }
}

///|
async fn Store::resolve_helper_path(self : Store) -> String {
  if self.helper == "moonhub_server/storage/s3/bridge.mjs" &&
    !@fs.exists(self.helper) &&
    @fs.exists("storage/s3/bridge.mjs") {
    // Moon module tests launch from moonhub_server, while the service and
    // production image launch from the repository/application root.
    "storage/s3/bridge.mjs"
  } else {
    self.helper
  }
}

///|
async fn S3BridgePool::spawn_worker(
  self : S3BridgePool,
  node : String,
  helper : String,
) -> PooledS3Worker {
  // SDK diagnostics can contain endpoints/credentials. Never reflect them in
  // HTTP errors or retain unbounded subprocess output.
  let stderr = @process.redirect_to_file(
    if @async.platform is Windows {
      "NUL"
    } else {
      "/dev/null"
    },
    create_mode=OpenExisting,
  )
  errdefer stderr.close()
  let (reader, stdout) = @process.read_from_process()
  errdefer {
    reader.close()
    stdout.close()
  }
  let (stdin, writer) = @process.write_to_process()
  let task = self.group.spawn(no_wait=true, allow_failure=true, () => {
    @process.run(
      node,
      [helper, "--pool"],
      stdin~,
      stdout~,
      stderr~,
      cancel_handler=@process.hard_cancel(),
    )
  })
  self.worker_spawns += 1L
  { writer, reader, task, uses: 0, last_used_ms: @async.now(), }
}

///|
fn S3BridgePool::pop_idle_worker(
  self : S3BridgePool,
  key : String,
) -> PooledS3Worker? {
  guard self.idle.get(key) is Some(bucket) else { return None }
  let now = @async.now()
  while bucket.pop() is Some(worker) {
    let exited = (worker.task.try_wait() catch { _ => Some(1) }) is Some(_)
    if exited ||
      worker.uses >= self.max_calls ||
      now - worker.last_used_ms >= self.idle_ttl_ms {
      worker.close()
      continue
    }
    return Some(worker)
  }
  None
}

///|
fn S3BridgePool::release_worker(
  self : S3BridgePool,
  key : String,
  worker : PooledS3Worker,
) -> Unit {
  worker.uses += 1
  worker.last_used_ms = @async.now()
  if worker.uses >= self.max_calls {
    worker.close()
    return
  }
  let bucket = match self.idle.get(key) {
    Some(existing) => existing
    None => {
      let created : Array[PooledS3Worker] = []
      self.idle[key] = created
      created
    }
  }
  if bucket.length() < self.max_idle {
    bucket.push(worker)
  } else {
    worker.close()
  }
}

///|
fn is_retryable_bridge_op(operation : String) -> Bool {
  match operation {
    "verify"
    | "head"
    | "presign_put"
    | "presign_get"
    | "put_cas"
    | "remove"
    | "remove_namespace"
    | "read_range" => true
    _ => false
  }
}

///|
async fn write_pool_request(
  writer : @process.WriteToProcess,
  operation : String,
  location : Location,
  request : BridgeRequest,
  bytes : Bytes,
) -> Unit {
  let header : PoolBridgeHeader = {
    version: 1,
    operation,
    location,
    request,
    body_size: bytes.length(),
  }
  writer.write(@utf8.encode(ToJson::to_json(header).stringify() + "\n"))
  if !bytes.is_empty() {
    writer.write(bytes)
  }
}

///|
fn map_pool_error(code : String?) -> StorageError {
  match code {
    Some("InvalidConfiguration") => InvalidConfiguration
    Some("InvalidKey") => InvalidKey
    Some("IntegrityFailure") => IntegrityFailure
    _ => Unavailable
  }
}

///|
async fn S3BridgePool::run_command(
  self : S3BridgePool,
  store : Store,
  operation : String,
  request : BridgeRequest,
  bytes : Bytes,
) -> BridgeResponse {
  guard self.pending < self.max_pending else { raise Unavailable }
  self.pending += 1
  defer {
    self.pending -= 1
  }
  self.slots.acquire()
  defer self.slots.release()
  let helper = store.resolve_helper_path()
  let key = store.node + "\u0000" + helper
  let mut reused = self.pop_idle_worker(key)
  let mut can_retry = reused is Some(_) && is_retryable_bridge_op(operation)
  for ;; {
    let worker = match reused {
      Some(w) => {
        reused = None
        self.worker_reuses += 1L
        w
      }
      None => self.spawn_worker(store.node, helper)
    }
    let reply_opt : PoolCommandReply? = try {
      errdefer worker.close()
      let raw = @async.with_timeout(
        self.timeout_ms,
        () => {
          write_pool_request(
            worker.writer,
            operation,
            store.descriptor,
            request,
            bytes,
          )
          let line = worker.reader.read_until("\n")
          guard line is Some(text) && !text.is_empty() && text.length() <= 65536 else {
            raise Unavailable
          }
          text
        },
        error=Unavailable,
      )
      let parsed : PoolCommandReply = @json.from_json(@json.parse(raw)) catch {
        _ => raise Unavailable
      }
      Some(parsed)
    } catch {
      _ if can_retry && !@async.is_being_cancelled() => {
        can_retry = false
        None
      }
      err => raise err
    }
    if reply_opt is Some(reply) {
      // Framing completed cleanly; worker is healthy even on application errors.
      self.release_worker(key, worker)
      guard reply.ok else { raise map_pool_error(reply.error) }
      let payload = reply.result.unwrap_or(Json::object({}))
      return @json.from_json(payload) catch { _ => raise Unavailable }
    }
  }
}

///|
async fn S3BridgePool::run_stream(
  self : S3BridgePool,
  store : Store,
  key_name : String,
  size : Int64,
  consume : async (Reader) -> Unit,
) -> Unit {
  guard self.pending < self.max_pending else { raise Unavailable }
  self.pending += 1
  defer {
    self.pending -= 1
  }
  self.slots.acquire()
  defer self.slots.release()
  let helper = store.resolve_helper_path()
  let pool_key = store.node + "\u0000" + helper
  let mut reused = self.pop_idle_worker(pool_key)
  let mut can_retry = reused is Some(_)
  for ;; {
    let worker = match reused {
      Some(w) => {
        reused = None
        self.worker_reuses += 1L
        w
      }
      None => self.spawn_worker(store.node, helper)
    }
    // Phase 1: send request & read header line (retryable once if reused worker was stale).
    let header_opt : PoolReadHeader? = try {
      errdefer worker.close()
      let line = @async.with_timeout(
        self.timeout_ms,
        () => {
          write_pool_request(
            worker.writer,
            "read",
            store.descriptor,
            Read(ReadObject::{ key: key_name, size: size.to_string(), }),
            b"",
          )
          worker.reader.read_until("\n")
        },
        error=Unavailable,
      )
      guard line is Some(raw) && !raw.is_empty() && raw.length() <= 4096 else {
        raise Unavailable
      }
      let parsed : PoolReadHeader = @json.from_json(@json.parse(raw)) catch {
        _ => raise Unavailable
      }
      Some(parsed)
    } catch {
      _ if can_retry && !@async.is_being_cancelled() => {
        can_retry = false
        None
      }
      err => raise err
    }
    guard header_opt is Some(header) else { continue }
    if !header.ok {
      self.release_worker(pool_key, worker)
      raise map_pool_error(header.error)
    }
    // Phase 2: stream exact `size` bytes and verify trailing confirmation line.
    {
      errdefer worker.close()
      guard header.size is Some(size_str) else { raise Unavailable }
      let announced : Int64 = @json.from_json(Json::string(size_str)) catch {
        _ => raise Unavailable
      }
      guard announced == size else { raise IntegrityFailure }
      @async.with_timeout(
        self.timeout_ms,
        () => {
          let mut remaining = size
          consume({
            next: () => {
              if remaining == 0L {
                return None
              }
              let to_read = if remaining > 65536L {
                65536
              } else {
                remaining.to_int()
              }
              let chunk = @async.with_timeout(30000, () => {
                worker.reader.read_some(max_len=to_read)
              })
              guard chunk is Some(bytes) else { raise IntegrityFailure }
              remaining -= bytes.length().to_int64()
              guard remaining >= 0L else { raise IntegrityFailure }
              Some(bytes)
            },
          })
          guard remaining == 0L else { raise IntegrityFailure }
          let trailer_line = @async.with_timeout(30000, () => {
            worker.reader.read_until("\n")
          })
          guard trailer_line is Some(raw) &&
            !raw.is_empty() &&
            raw.length() <= 4096 &&
            (@json.from_json(@json.parse(raw)) : ReadResponse).ok else {
            raise IntegrityFailure
          }
        },
        error=Unavailable,
      )
    }
    self.release_worker(pool_key, worker)
    return
  }
}

///|
async fn S3BridgePool::run_read_range(
  self : S3BridgePool,
  store : Store,
  key_name : String,
  offset : Int64,
  length : Int32,
) -> Bytes {
  guard self.pending < self.max_pending else { raise Unavailable }
  self.pending += 1
  defer {
    self.pending -= 1
  }
  self.slots.acquire()
  defer self.slots.release()
  let helper = store.resolve_helper_path()
  let pool_key = store.node + "\u0000" + helper
  let mut reused = self.pop_idle_worker(pool_key)
  let mut can_retry = reused is Some(_)
  for ;; {
    let worker = match reused {
      Some(w) => {
        reused = None
        self.worker_reuses += 1L
        w
      }
      None => self.spawn_worker(store.node, helper)
    }
    let header_opt : PoolReadHeader? = try {
      errdefer worker.close()
      let line = @async.with_timeout(
        self.timeout_ms,
        () => {
          write_pool_request(
            worker.writer,
            "read_range",
            store.descriptor,
            ReadRange(ReadRangeObject::{
              key: key_name,
              offset: offset.to_string(),
              length,
            }),
            b"",
          )
          worker.reader.read_until("\n")
        },
        error=Unavailable,
      )
      guard line is Some(raw) && !raw.is_empty() && raw.length() <= 4096 else {
        raise Unavailable
      }
      let parsed : PoolReadHeader = @json.from_json(@json.parse(raw)) catch {
        _ => raise Unavailable
      }
      Some(parsed)
    } catch {
      _ if can_retry && !@async.is_being_cancelled() => {
        can_retry = false
        None
      }
      err => raise err
    }
    guard header_opt is Some(header) else { continue }
    if !header.ok {
      self.release_worker(pool_key, worker)
      raise map_pool_error(header.error)
    }
    let out = Buffer(capacity=length)
    {
      errdefer worker.close()
      guard header.size is Some(size_str) else { raise Unavailable }
      let announced : Int64 = @json.from_json(Json::string(size_str)) catch {
        _ => raise Unavailable
      }
      guard announced == length.to_int64() else { raise IntegrityFailure }
      @async.with_timeout(
        self.timeout_ms,
        () => {
          let mut remaining = length
          while remaining > 0 {
            let chunk = @async.with_timeout(30000, () => {
              worker.reader.read_some(max_len=Int32::min(remaining, 65536))
            })
            guard chunk is Some(bytes) else { raise IntegrityFailure }
            guard bytes.length() <= remaining else { raise IntegrityFailure }
            out.write_bytesview(bytes)
            remaining -= bytes.length()
          }
          let trailer_line = @async.with_timeout(30000, () => {
            worker.reader.read_until("\n")
          })
          guard trailer_line is Some(raw) &&
            !raw.is_empty() &&
            raw.length() <= 4096 &&
            (@json.from_json(@json.parse(raw)) : ReadResponse).ok else {
            raise IntegrityFailure
          }
        },
        error=Unavailable,
      )
    }
    self.release_worker(pool_key, worker)
    return out.to_bytes()
  }
}

///|
async fn Store::s3_exchange(
  self : Store,
  operation : String,
  request : BridgeRequest,
  bytes : Bytes,
  consume : async (@process.ReadFromProcess) -> Json,
) -> Json {
  @async.with_timeout(600000, () => {
    let helper = self.resolve_helper_path()
    let (stdin, writer) = @process.write_to_process()
    defer writer.close()
    let (reader, stdout) = @process.read_from_process()
    defer reader.close()
    let (errors, stderr) = @process.read_from_process()
    defer errors.close()
    @async.with_task_group(group => {
      let child = @process.spawn(
        group,
        self.node,
        [helper],
        stdin~,
        stdout~,
        stderr~,
        cancel_handler=@process.graceful_cancel(timeout=5000),
      )
      group.spawn_bg(() => {
        defer writer.close()
        let header : BridgeHeader = {
          version: 1,
          operation,
          location: self.descriptor,
          request,
        }
        writer.write(ToJson::to_json(header).stringify() + "\n")
        writer.write(bytes)
      })
      // SDK diagnostics can contain endpoints/credentials. Never reflect them in
      // HTTP errors or retain unbounded subprocess output.
      group.spawn_bg(() => {
        while errors.read_some(max_len=4096) is Some(_) {

        }
      })
      let result = consume(reader)
      guard child.wait() == 0 else { raise Unavailable }
      result
    })
  })
}

///|
async fn Store::s3_command(
  self : Store,
  operation : String,
  request : BridgeRequest,
  bytes : Bytes,
) -> BridgeResponse {
  if self.effective_bridge_pool() is Some(pool) {
    return pool.run_command(self, operation, request, bytes)
  }
  let result = self.s3_exchange(operation, request, bytes, reader => {
    let output : Array[Byte] = []
    while reader.read_some(max_len=4096) is Some(chunk) {
      guard output.length() + chunk.length() <= 65536 else { raise Unavailable }
      output.append(chunk.to_array())
    }
    guard !output.is_empty() else { raise Unavailable }
    @json.parse(@utf8.decode(Bytes::from_array(output)))
  })
  @json.from_json(result) catch {
    _ => raise Unavailable
  }
}

///|
async fn Store::s3_stream(
  self : Store,
  key : String,
  size : Int64,
  consume : async (Reader) -> Unit,
) -> Unit {
  if self.effective_bridge_pool() is Some(pool) {
    return pool.run_stream(self, key, size, consume)
  }
  ignore(
    self.s3_exchange(
      "read",
      Read(ReadObject::{ key, size: size.to_string(), }),
      b"",
      reader => {
        let header = reader.read_until("\n").unwrap_or("")
        guard !header.is_empty() &&
          header.length() <= 4096 &&
          (@json.from_json(@json.parse(header)) : ReadResponse).ok else {
          raise Unavailable
        }
        let mut remaining = size
        consume({
          next: () => {
            let chunk = @async.with_timeout(30000, () => {
              reader.read_some(max_len=65536)
            })
            if chunk is Some(bytes) {
              remaining -= bytes.length().to_int64()
            }
            guard remaining >= 0L && (chunk is Some(_) || remaining == 0L) else {
              raise IntegrityFailure
            }
            chunk
          },
        })
        guard remaining == 0L else { raise IntegrityFailure }
        Json::null()
      },
    ),
  )
}

///|
async fn Store::s3_read_range(
  self : Store,
  key : String,
  offset : Int64,
  length : Int32,
) -> Bytes {
  if self.effective_bridge_pool() is Some(pool) {
    return pool.run_read_range(self, key, offset, length)
  }
  let out = Buffer(capacity=length)
  ignore(
    self.s3_exchange(
      "read_range",
      ReadRange(ReadRangeObject::{ key, offset: offset.to_string(), length, }),
      b"",
      reader => {
        let header = reader.read_until("\n").unwrap_or("")
        guard !header.is_empty() &&
          header.length() <= 4096 &&
          (@json.from_json(@json.parse(header)) : ReadResponse).ok else {
          raise Unavailable
        }
        let mut remaining = length
        while remaining > 0 {
          let chunk = @async.with_timeout(30000, () => {
            reader.read_some(max_len=Int32::min(remaining, 65536))
          })
          guard chunk is Some(bytes) else { raise IntegrityFailure }
          guard bytes.length() <= remaining else { raise IntegrityFailure }
          out.write_bytesview(bytes)
          remaining -= bytes.length()
        }
        Json::null()
      },
    ),
  )
  out.to_bytes()
}
