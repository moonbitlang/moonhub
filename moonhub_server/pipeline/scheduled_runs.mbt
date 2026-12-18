///|
#derive(Eq, ToJson, FromJson)
priv struct ScheduleRule {
  path : String
  cron : String
  timezone : String
}

///|
#derive(ToJson, FromJson)
priv struct ScheduleSnapshot {
  branch : String
  rules : Array[ScheduleRule]
}

///|
fn schedule_snapshot(raw : String?, branch : String) -> ScheduleSnapshot? raise {
  guard raw is Some(raw) else { return None }
  let saved : ScheduleSnapshot = @json.from_json(@json.parse(raw))
  if saved.branch == branch {
    Some(saved)
  } else {
    None
  }
}

///|
async fn read_schedule_rules(
  pool : @database.Database,
  root : String,
  actor : @domain.CurrentUser,
  scope : @repository.RepositoryScope,
  branch : String,
  previous : ScheduleSnapshot?,
) -> (ScheduleSnapshot, Array[(ScheduleRule, @workflow.Schedule)], Bool) {
  let (reader, dir) = @repository.open_repository_read(
    pool,
    root,
    Some(actor),
    scope,
  )
  defer reader.close()
  let sha = @gitops.branch_sha(dir, branch)
  let output = @gitops.merge_git(dir, ["ls-tree", sha, ".github/workflows/"])
  let paths = @domain.split_lines(output)
    .iter()
    .filter_map(line => line.split_once("\t").map(p => p.1.to_owned()))
    .filter(p => p.has_suffix(".yml") || p.has_suffix(".yaml"))
    .collect()
  guard paths.length() <= 64 else {
    raise @domain.BadRequest(message="too many scheduled workflows")
  }
  let rules = []
  let parsed = []
  let mut failed = false
  for path in paths {
    try {
      let source = read_workflow_source(dir, sha, path)
      for schedule in @workflow.triggers(source).schedules {
        let rule : ScheduleRule = {
          path,
          cron: schedule.cron,
          timezone: schedule.timezone,
        }
        rules.push(rule)
        parsed.push((rule, schedule))
      }
    } catch {
      err if @async.is_being_cancelled() => raise err
      _ => {
        failed = true
        if previous is Some(saved) {
          rules.append(saved.rules.filter(rule => rule.path == path))
        }
      }
    }
  }
  ({ branch, rules, }, parsed, failed)
}

///|
pub async fn set_scheduled_runs(
  pool : @database.Database,
  root : String,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
  enabled : Bool,
  now_ms~ : Int64 = @env.now().reinterpret_as_int64(),
) -> Unit {
  let scope = @runtime.require_run_author(pool, actor, repo)
  let minute = now_ms / 60000L
  let baseline = if enabled {
    try {
      let branch : String = pool.with_client(c => {
        @queries.schedule_branch(c, scope.id)
      })
      let (snapshot, _, _) = read_schedule_rules(
        pool,
        root,
        actor,
        scope,
        branch,
        None,
      )
      ToJson::to_json(snapshot).stringify()
    } catch {
      err if @async.is_being_cancelled() => raise err
      _ => ""
    }
  } else {
    ""
  }
  pool.with_client(c => {
    c.with_transaction(tx => {
      let changed = @queries.configure_schedule(
        tx,
        scope.id,
        actor.id,
        enabled,
        minute - 1L,
        baseline,
      )
      if changed == 1 {
        ignore(@queries.clear_retries(tx, scope.id))
      } else {
        // The upsert locked the unchanged configuration. Only clear exhausted errors.
        ignore(
          @queries.reset_schedule(
            tx,
            scope.id,
            minute - schedule_lookback_minutes + 1L,
          ),
        )
      }
    })
  })
}

///|
pub async fn scheduled_runs_status(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
) -> (Bool, String) {
  let scope = @runtime.require_run_author(pool, actor, repo)
  pool.with_client(c => {
    if @queries.schedule_status(c, scope.id) is Some(row) {
      (row.enabled, row.last_error)
    } else {
      (false, "")
    }
  })
}

///|
let schedule_lookback_minutes = 5L

///|
pub async fn run_due_schedules(
  pool : @database.Database,
  root : String,
  started_minute~ : Int64 = 0L,
  now_ms~ : Int64 = @env.now().reinterpret_as_int64(),
) -> Unit {
  let minute = now_ms / 60000L
  let earliest = minute - schedule_lookback_minutes + 1L
  let rows = pool.with_client(c => @queries.due_schedules(c, minute, earliest))
  for row in rows {
    let repo : @domain.RepoId = { owner: row.owner, name: row.name, }
    let id : @domain.RepositoryId = row.repository_id
    let actor_id : @domain.UserId = row.actor_id
    let polled : Int64 = row.polled_minute
    let revision : Int64 = row.scan_revision
    // A retry can predate this process, but minutes between that failure
    // and startup were never scanned. Keep the set sparse.
    let branch : String = row.default_branch
    let previous = schedule_snapshot(row.saved_rules, branch)
    let mut latest = previous
    let allowed : Map[Int64, ScheduleSnapshot?] = Map([])
    let minutes : Array[Int64] = []
    let retries = pool.with_client(c => {
      @queries.schedule_retries(c, id, earliest, Int64::min(polled, minute))
    })
    for retry in retries {
      let due : Int64 = retry.minute
      minutes.push(due)
      allowed[due] = schedule_snapshot(retry.rules, branch)
    }
    let first = if polled < 0L {
      minute
    } else {
      Int64::max(polled + 1L, Int64::max(earliest, started_minute))
    }
    for due = first; due <= minute; due = due + 1L {
      minutes.push(due)
      allowed[due] = previous
    }
    guard !minutes.is_empty() else { continue }
    let mut scan_failed = false
    let failures : Array[Int64] = []
    let matches : Map[Int64, Map[String, Array[ScheduleRule]]] = Map([])
    let unknown = minutes.any(due => due < minute && allowed[due] is None)
    try {
      let actor = @identity.active_user_by_name(pool, row.actor)
      let scope = @runtime.require_run_author(pool, actor, repo)
      guard actor.id == actor_id && scope.id == id else {
        raise @domain.NotFound(message="scheduled repository has changed")
      }
      let (snapshot, parsed, partial) = read_schedule_rules(
        pool, root, actor, scope, branch, previous,
      )
      latest = Some(snapshot)
      scan_failed = partial
      // Only a fresh current minute can adopt newly discovered rules.
      if minute > polled || allowed.get(minute) is Some(None) {
        allowed[minute] = latest
      }
      for (rule, schedule) in parsed {
        let (due_minutes, invalid) = matching_schedule_minutes(
          [schedule],
          minutes,
        )
        scan_failed = scan_failed || invalid
        for due in due_minutes {
          guard allowed[due] is Some(saved) && saved.rules.contains(rule) else {
            continue
          }
          let paths = matches.get_or_init(due, () => Map([]))
          paths.get_or_init(rule.path, () => []).push(rule)
        }
      }
      for due in minutes {
        guard matches.get(due) is Some(paths) else { continue }
        for path, rules in paths {
          ignore(
            create_run_event(
              pool,
              root,
              actor,
              scope,
              branch,
              path,
              scheduled_minute=due,
              schedule_revision=revision,
              schedule_rules=rules,
            ),
          ) catch {
            err if @async.is_being_cancelled() => raise err
            _ => if !failures.contains(due) { failures.push(due) }
          }
        }
      }
    } catch {
      err if @async.is_being_cancelled() => raise err
      _ => scan_failed = true
    }
    let retry = if scan_failed { minutes } else { failures }
    let error : String = if unknown || !retry.is_empty() {
      "One or more scheduled workflows could not run. Check workflow validation and runner access."
    } else if matches.is_empty() {
      row.last_error
    } else {
      ""
    }
    // Configuration writes and competing scans invalidate this snapshot.
    // Commit the poll cursor and failed minutes together, after publishing
    // successful ticks under the repository lock.
    pool.with_client(c => {
      c.with_transaction(tx => {
        guard @queries.advance_schedule(
            tx,
            minute,
            now_ms,
            error,
            latest.map(s => ToJson::to_json(s).stringify()).unwrap_or(""),
            id,
            actor_id,
            revision,
            repo.owner,
            repo.name,
          ) ==
          1 else {
          return
        }
        ignore(@queries.expire_retries(tx, id, minute))
        for due in retry {
          ignore(
            @queries.save_retry(
              tx,
              id,
              due,
              allowed[due]
              .map(s => ToJson::to_json(s).stringify())
              .unwrap_or(""),
            ),
          )
        }
      })
    })
  }
}

///|
async fn matching_schedule_minutes(
  schedules : Array[@workflow.Schedule],
  minutes : Array[Int64],
) -> (Array[Int64], Bool) {
  let matches : Array[Int64] = []
  let mut invalid_timezone = false
  for schedule in schedules {
    let zone = try {
      if schedule.timezone == "UTC" {
        @time.utc_zone
      } else {
        let bytes = @fs.read_file("/usr/share/zoneinfo/" + schedule.timezone).binary()
        guard bytes.length() <= 1048576 else {
          raise @domain.BadRequest(message="timezone data exceeds 1 MiB")
        }
        @time.Zone::from_tzif(schedule.timezone, bytes[:])
      }
    } catch {
      err if @async.is_being_cancelled() => raise err
      _ => {
        invalid_timezone = true
        continue
      }
    }
    for minute in minutes {
      if schedule.matches(minute * 60L, zone) && !matches.contains(minute) {
        matches.push(minute)
      }
    }
  }
  (matches, invalid_timezone)
}
