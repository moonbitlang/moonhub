///|
const MAX_BCRYPT_WORKER_USES : Int32 = 256

///|
priv struct PooledBcryptWorker {
  writer : @process.WriteToProcess
  reader : @process.ReadFromProcess
  task : @async.Task[Int32]
  mut uses : Int32
}

///|
fn PooledBcryptWorker::close(self : PooledBcryptWorker) -> Unit {
  self.writer.close()
  self.reader.close()
  self.task.cancel()
}

///|
async fn PooledBcryptWorker::exchange(
  self : PooledBcryptWorker,
  request : Json,
) -> Json {
  let line = @utf8.encode(request.stringify() + "\n")
  self.writer.write(line)
  let response = self.reader.read_until("\n")
  guard response is Some(raw) else {
    raise @domain.ServiceUnavailable(
      message="authentication worker exited unexpectedly",
    )
  }
  @json.parse(raw) catch {
    _ =>
      raise @domain.ServiceUnavailable(
        message="authentication worker returned invalid response",
      )
  }
}

///|
priv struct PasswordWorkerPool {
  binary : String
  group : @async.TaskGroup[Unit]
  slots : @async.Semaphore
  max_idle : Int32
  max_pending : Int32
  timeout_ms : Int32
  idle : Array[PooledBcryptWorker]
  mut pending : Int32
  mut worker_reuses : Int64
}

///|
let active_password_pool : Ref[PasswordWorkerPool?] = Ref(None)

///|
fn parse_bcrypt_worker_limit(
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
fn PasswordWorkerPool::new(
  binary : String,
  group : @async.TaskGroup[Unit],
  workers? : Int32,
  max_pending? : Int32,
  timeout_ms? : Int32,
) -> PasswordWorkerPool {
  let count = match workers {
    Some(n) if n < 1 => 1
    Some(n) if n > 16 => 16
    Some(n) => n
    None =>
      parse_bcrypt_worker_limit(
        @env.get_env_var("MOONHUB_BCRYPT_WORKERS"),
        4,
        1,
        16,
      )
  }
  let queue_limit = match max_pending {
    Some(n) if n < count => count
    Some(n) => n
    None => count * 8
  }
  let deadline = match timeout_ms {
    Some(ms) if ms > 0 => ms
    _ => 15000
  }
  {
    binary,
    group,
    slots: @async.Semaphore(count),
    max_idle: count,
    max_pending: queue_limit,
    timeout_ms: deadline,
    idle: [],
    pending: 0,
    worker_reuses: 0L,
  }
}

///|
fn PasswordWorkerPool::close(self : PasswordWorkerPool) -> Unit {
  while self.idle.pop() is Some(worker) {
    worker.close()
  }
}

///|
pub fn configure_password_worker(
  binary : String,
  group : @async.TaskGroup[Unit],
  workers? : Int32,
  max_pending? : Int32,
  timeout_ms? : Int32,
) -> Unit {
  close_password_worker()
  guard !binary.is_empty() else { return }
  active_password_pool.val = Some(
    PasswordWorkerPool::new(binary, group, workers?, max_pending?, timeout_ms?),
  )
}

///|
pub fn password_worker_reuses() -> Int64 {
  match active_password_pool.val {
    Some(pool) => pool.worker_reuses
    None => 0L
  }
}

///|
pub fn close_password_worker() -> Unit {
  if active_password_pool.val is Some(pool) {
    pool.close()
    active_password_pool.val = None
  }
}

///|
async fn PasswordWorkerPool::spawn_worker(
  self : PasswordWorkerPool,
) -> PooledBcryptWorker {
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
  let binary = self.binary
  let task = self.group.spawn(no_wait=true, allow_failure=true, () => {
    @process.run(
      binary,
      ["bcrypt-worker"],
      stdin~,
      stdout~,
      stderr~,
      cancel_handler=@process.hard_cancel(),
    )
  })
  { writer, reader, task, uses: 0, }
}

///|
async fn PasswordWorkerPool::call(
  self : PasswordWorkerPool,
  request : Json,
) -> Json {
  guard self.pending < self.max_pending else {
    raise @domain.ServiceUnavailable(
      message="authentication capacity reached; please retry shortly",
    )
  }
  self.pending += 1
  defer {
    self.pending -= 1
  }
  self.slots.acquire()
  defer self.slots.release()
  let mut idle = self.idle.pop()
  let retries = if idle is Some(_) { 1 } else { 0 }
  @async.retry(Immediate, max_retry=retries, () => {
    let worker = match idle {
      Some(reused) => {
        idle = None
        self.worker_reuses += 1L
        reused
      }
      None => self.spawn_worker()
    }
    let response = {
      errdefer worker.close()
      @async.with_timeout(
        self.timeout_ms,
        () => worker.exchange(request),
        error=@domain.ServiceUnavailable(
          message="authentication worker timed out",
        ),
      )
    }
    worker.uses += 1
    if worker.uses < MAX_BCRYPT_WORKER_USES &&
      self.idle.length() < self.max_idle {
      self.idle.push(worker)
    } else {
      worker.close()
    }
    response
  })
}

///|
async fn PasswordWorkerPool::hash_password(
  self : PasswordWorkerPool,
  password : String,
) -> String {
  let response = self.call(
    Json::object({
      "op": Json::string("hash"),
      "password": Json::string(password),
    }),
  )
  match response {
    Object(map) =>
      match (map.get("ok"), map.get("hash")) {
        (Some(True), Some(String(hashed))) if !hashed.is_empty() => hashed
        _ =>
          raise @domain.ServiceUnavailable(
            message="authentication worker failed to hash password",
          )
      }
    _ =>
      raise @domain.ServiceUnavailable(
        message="authentication worker failed to hash password",
      )
  }
}

///|
async fn PasswordWorkerPool::verify_password(
  self : PasswordWorkerPool,
  password : String,
  hash : String,
) -> Bool {
  let response = self.call(
    Json::object({
      "op": Json::string("verify"),
      "password": Json::string(password),
      "hash": Json::string(hash),
    }),
  )
  match response {
    Object(map) =>
      match (map.get("ok"), map.get("valid")) {
        (Some(True), Some(True)) => true
        (Some(True), Some(False)) => false
        _ =>
          raise @domain.ServiceUnavailable(
            message="authentication worker failed to verify password",
          )
      }
    _ =>
      raise @domain.ServiceUnavailable(
        message="authentication worker failed to verify password",
      )
  }
}

///|
pub async fn hash_password_async(password : String) -> String {
  match active_password_pool.val {
    Some(pool) => pool.hash_password(password)
    None => hash_password(password)
  }
}

///|
pub async fn verify_password_async(password : String, hash : String) -> Bool {
  match active_password_pool.val {
    Some(pool) => pool.verify_password(password, hash)
    None => verify_password(password, hash)
  }
}

///|
pub async fn run_bcrypt_worker() -> Unit {
  for ;; {
    let line = @stdio.stdin.read_until("\n") catch { _ => break }
    guard line is Some(raw) else { break }
    let trimmed = raw.trim()
    if trimmed.is_empty() {
      continue
    }
    let reply : Json = match (Some(@json.parse(trimmed)) catch { _ => None }) {
      Some(Object(map)) =>
        match map.get("op") {
          Some(String("hash")) =>
            match map.get("password") {
              Some(String(password)) =>
                Json::object({
                  "ok": Json::boolean(true),
                  "hash": Json::string(hash_password(password)),
                })
              _ =>
                Json::object({
                  "ok": Json::boolean(false),
                  "error": Json::string("missing password"),
                })
            }
          Some(String("verify")) =>
            match (map.get("password"), map.get("hash")) {
              (Some(String(password)), Some(String(hashed))) =>
                Json::object({
                  "ok": Json::boolean(true),
                  "valid": Json::boolean(verify_password(password, hashed)),
                })
              _ =>
                Json::object({
                  "ok": Json::boolean(false),
                  "error": Json::string("missing credentials"),
                })
            }
          _ =>
            Json::object({
              "ok": Json::boolean(false),
              "error": Json::string("unsupported operation"),
            })
        }
      _ =>
        Json::object({
          "ok": Json::boolean(false),
          "error": Json::string("invalid request"),
        })
    }
    @stdio.stdout.write(@utf8.encode(reply.stringify() + "\n"))
  }
}
