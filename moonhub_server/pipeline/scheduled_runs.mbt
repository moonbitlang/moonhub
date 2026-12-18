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
        c
        .query_one("SELECT default_branch FROM repository WHERE id=?", params=[
          scope.id,
        ])
        .get_name("default_branch")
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
      let changed = tx.execute(
        (
          #|INSERT INTO pipeline_schedule_config(repository_id,actor_id,enabled,polled_minute,rule_snapshot)
          #|VALUES(?,?,?,?,NULLIF(?,'')::jsonb) ON CONFLICT(repository_id) DO UPDATE SET
          #|actor_id=excluded.actor_id,enabled=excluded.enabled,last_error='',last_scan_ms=0,
          #|scan_revision=pipeline_schedule_config.scan_revision+1,
          #|polled_minute=excluded.polled_minute,rule_snapshot=excluded.rule_snapshot
          #|WHERE pipeline_schedule_config.enabled<>excluded.enabled
          #|  OR pipeline_schedule_config.actor_id<>excluded.actor_id
        ),
        params=[scope.id, actor.id, enabled, minute - 1L, baseline],
      )
      if changed == 1 {
        ignore(
          tx.execute(
            "DELETE FROM pipeline_schedule_retry WHERE repository_id=?",
            params=[scope.id],
          ),
        )
      } else {
        // The upsert locked the unchanged configuration. Only clear exhausted errors.
        ignore(
          tx.execute(
            (
              #|UPDATE pipeline_schedule_config SET last_error='' WHERE repository_id=?
              #|AND NOT EXISTS (SELECT 1 FROM pipeline_schedule_retry WHERE repository_id=? AND minute>=?)
            ),
            params=[scope.id, scope.id, minute - schedule_lookback_minutes + 1L],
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
    if c.query_opt(
        "SELECT enabled,last_error FROM pipeline_schedule_config WHERE repository_id=?",
        params=[scope.id],
      )
      is Some(row) {
      (row.get_name("enabled"), row.get_name("last_error"))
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
  let rows = pool.with_client(c => {
    c.query_all(
      (
        #|SELECT s.repository_id,s.actor_id,s.polled_minute,s.scan_revision,s.last_error,
        #|  s.rule_snapshot::text AS saved_rules,r.default_branch,r.name,t.name_key owner,u.name_key actor
        #|FROM pipeline_schedule_config s JOIN repository r ON r.id=s.repository_id
        #|JOIN team t ON t.id=r.team_id JOIN "user" u ON u.id=s.actor_id
        #|WHERE s.enabled=1 AND r.ready=1 AND (s.polled_minute<?
        #|  OR EXISTS (SELECT 1 FROM pipeline_schedule_retry f WHERE f.repository_id=s.repository_id AND f.minute BETWEEN ? AND ?))
        #|ORDER BY s.last_scan_ms,s.polled_minute,s.repository_id LIMIT 20
      ),
      params=[minute, earliest, minute],
    )
  })
  for row in rows {
    let repo : @domain.RepoId = {
      owner: row.get_name("owner"),
      name: row.get_name("name"),
    }
    let id : @domain.RepositoryId = row.get_name("repository_id")
    let actor_id : @domain.UserId = row.get_name("actor_id")
    let polled : Int64 = row.get_name("polled_minute")
    let revision : Int64 = row.get_name("scan_revision")
    // A retry can predate this process, but minutes between that failure
    // and startup were never scanned. Keep the set sparse.
    let branch : String = row.get_name("default_branch")
    let previous = schedule_snapshot(row.get_name("saved_rules"), branch)
    let mut latest = previous
    let allowed : Map[Int64, ScheduleSnapshot?] = Map([])
    let minutes : Array[Int64] = []
    let retries = pool.with_client(c => {
      c.query_all(
        "SELECT minute,allowed_rules::text AS rules FROM pipeline_schedule_retry WHERE repository_id=? AND minute BETWEEN ? AND ? ORDER BY minute",
        params=[id, earliest, Int64::min(polled, minute)],
      )
    })
    for retry in retries {
      let due : Int64 = retry.get_name("minute")
      minutes.push(due)
      allowed[due] = schedule_snapshot(retry.get_name("rules"), branch)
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
      let actor = @identity.active_user_by_name(pool, row.get_name("actor"))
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
      row.get_name("last_error")
    } else {
      ""
    }
    // Configuration writes and competing scans invalidate this snapshot.
    // Commit the poll cursor and failed minutes together, after publishing
    // successful ticks under the repository lock.
    pool.with_client(c => {
      c.with_transaction(tx => {
        guard tx.execute(
            (
              #|UPDATE pipeline_schedule_config SET polled_minute=GREATEST(polled_minute,?),
              #|last_scan_ms=?,last_error=?,rule_snapshot=NULLIF(?,'')::jsonb,scan_revision=scan_revision+1
              #|WHERE repository_id=? AND enabled=1 AND actor_id=? AND scan_revision=?
              #|AND EXISTS (SELECT 1 FROM repository r JOIN team t ON t.id=r.team_id
              #|  WHERE r.id=pipeline_schedule_config.repository_id AND r.ready=1 AND t.name_key=? AND r.name=?)
            ),
            params=[
              minute,
              now_ms,
              error,
              latest.map(s => ToJson::to_json(s).stringify()).unwrap_or(""),
              id,
              actor_id,
              revision,
              repo.owner,
              repo.name,
            ],
          ) ==
          1 else {
          return
        }
        ignore(
          tx.execute(
            "DELETE FROM pipeline_schedule_retry WHERE repository_id=? AND minute<=?",
            params=[id, minute],
          ),
        )
        for due in retry {
          ignore(
            tx.execute(
              "INSERT INTO pipeline_schedule_retry(repository_id,minute,allowed_rules) VALUES(?,?,NULLIF(?,'')::jsonb)",
              params=[
                id,
                due,
                allowed[due]
                .map(s => ToJson::to_json(s).stringify())
                .unwrap_or(""),
              ],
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
