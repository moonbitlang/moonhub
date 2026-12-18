///|
type Assignment = @queries.Assignment

///|
async fn claim(pool : @database.Database) -> Assignment? {
  pool.with_client(client => {
    client.with_transaction(tx => {
      @queries.claim_delivery(tx, @identity.random_hex(16))
    })
  })
}

///|
pub async fn deliver_next(pool : @database.Database, policy : Policy) -> Bool {
  guard claim(pool) is Some(job) else { return false }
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
        () => ensure_current_delivery(pool, job),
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
  pool.with_client(client => {
    client.with_transaction(tx => {
      @queries.finish_delivery(tx, job, success, code, error)
    })
  })
  true
}

///|
pub fn start_worker(
  pool : @database.Database,
  root : String,
  policy : Policy,
  group : @async.TaskGroup[Unit],
) -> Unit {
  group.spawn_bg(no_wait=true, allow_failure=true, () => {
    let mut recovery_after = 0L
    for ;; {
      let processed = try {
        recovery_after = recover_refs(pool, root, after=recovery_after)
        deliver_next(pool, policy)
      } catch {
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

///|
// DNS and TLS may yield after claiming; recheck immediately before sending data.
async fn ensure_current_delivery(
  pool : @database.Database,
  job : Assignment,
) -> Unit {
  pool.with_client(client => {
    guard @queries.is_current(client, job) else { raise Rejected }
  })
}
