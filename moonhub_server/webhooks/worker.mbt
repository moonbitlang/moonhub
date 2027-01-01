///|
type Assignment = @queries.Assignment

///|
async fn claim(pool : @database.Database) -> Assignment? {
  pool.with_transaction(tx => {
    @queries.claim_delivery(tx, @identity.random_hex(16))
  })
}

///|
async fn claim_org(pool : @database.Database) -> Assignment? {
  pool.with_transaction(tx => @queries.claim_team_delivery(tx))
}

///|
async fn deliver_assignment(
  policy : Policy,
  job : Assignment,
  ensure_current : async () -> Unit,
  finish : async (Bool, Int32, String) -> Unit,
) -> Unit {
  let code = @async.with_timeout(
    10000,
    () => {
      send_delivery(
        parse_target(job.url, policy),
        job.kind,
        job.id,
        job.event_id,
        job.secret,
        job.body,
        ensure_current,
      )
    },
    error=Rejected,
  ) catch {
    _ => 0
  }
  let success = code >= 200 && code < 300
  let error = if success {
    ""
  } else if code == 0 {
    "Connection, TLS, destination policy, timeout or response error"
  } else {
    "HTTP \{code}; redirects are not followed"
  }
  finish(success, code, error)
}

///|
pub async fn deliver_next_org(
  pool : @database.Database,
  policy : Policy,
) -> Bool {
  guard claim_org(pool) is Some(job) else { return false }
  deliver_assignment(
    policy,
    job,
    () => ensure_current_team_delivery(pool, job),
    (success, code, error) => {
      pool.with_transaction(tx => {
        @queries.finish_team_delivery(tx, job, success, code, error)
      })
    },
  )
  true
}

///|
pub async fn deliver_next(pool : @database.Database, policy : Policy) -> Bool {
  if claim(pool) is Some(job) {
    deliver_assignment(policy, job, () => ensure_current_delivery(pool, job), (
      success,
      code,
      error,
    ) => {
      pool.with_transaction(tx => {
        @queries.finish_delivery(tx, job, success, code, error)
      })
    })
    return true
  }
  deliver_next_org(pool, policy)
}

///|
fn parse_worker_count(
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
          Some(value) if value < min_value => min_value
          Some(value) if value > max_value => max_value
          Some(value) => value
          None => default_value
        }
      }
    }
    None => default_value
  }
}

///|
fn configured_worker_count() -> Int32 {
  parse_worker_count(@env.get_env_var("MOONHUB_WEBHOOK_WORKERS"), 4, 1, 16)
}

///|
pub fn start_worker(
  pool : @database.Database,
  root : String,
  policy : Policy,
  group : @async.TaskGroup[Unit],
  workers? : Int32,
) -> Unit {
  let count = match workers {
    Some(n) if n < 1 => 1
    Some(n) if n > 16 => 16
    Some(n) => n
    None => configured_worker_count()
  }
  // Run ref-event recovery independently so slow repository locks or stalled
  // webhook destinations cannot delay each other.
  group.spawn_bg(no_wait=true, allow_failure=true, () => {
    let mut recovery_after = 0L
    for ;; {
      let next = recover_refs(pool, root, after=recovery_after) catch {
        err if @async.is_being_cancelled() => raise err
        _ => {
          println("webhook ref recovery failed; retrying")
          recovery_after
        }
      }
      recovery_after = next
      if recovery_after == 0L {
        @async.sleep(1000)
      }
    }
  })
  // Bound outbound delivery concurrency with atomic SKIP LOCKED claims so a
  // slow destination occupies at most one worker slot while unrelated hooks
  // continue delivering.
  for _ in 0..<count {
    group.spawn_bg(no_wait=true, allow_failure=true, () => {
      for ;; {
        let processed = deliver_next(pool, policy) catch {
          err if @async.is_being_cancelled() => raise err
          _ => {
            println("webhook worker could not process an event; retrying")
            false
          }
        }
        if !processed {
          @async.sleep(1000)
        }
      }
    })
  }
}

///|
// DNS and TLS may yield after claiming; recheck immediately before sending data.
async fn ensure_current_delivery(
  pool : @database.Database,
  job : Assignment,
) -> Unit {
  guard @queries.is_current(pool, job) else { raise Rejected }
}

///|
async fn ensure_current_team_delivery(
  pool : @database.Database,
  job : Assignment,
) -> Unit {
  guard @queries.is_current_team_delivery(pool, job) else { raise Rejected }
}
