///|
pub async fn set_scheduled_runs(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
  enabled : Bool,
  now_ms~ : Int64 = @env.now().reinterpret_as_int64(),
) -> Unit {
  let scope = @runtime.require_run_author(pool, actor, repo)
  let previous_minute = now_ms / 60000L - 1L
  pool.with_client(c => {
    c.with_transaction(tx => {
      ignore(
        tx.execute(
          (
            #|INSERT INTO pipeline_schedule_config(repository_id,actor_id,enabled,polled_minute)
            #|VALUES(?,?,?,?) ON CONFLICT(repository_id) DO UPDATE SET
            #|actor_id=excluded.actor_id,enabled=excluded.enabled,last_error='',last_scan_ms=0,
            #|scan_revision=pipeline_schedule_config.scan_revision+1,
            #|polled_minute=CASE WHEN pipeline_schedule_config.enabled<>excluded.enabled
            #|  OR pipeline_schedule_config.actor_id<>excluded.actor_id
            #|  THEN excluded.polled_minute ELSE pipeline_schedule_config.polled_minute END
          ),
          params=[scope.id, actor.id, enabled, previous_minute],
        ),
      )
      ignore(
        tx.execute(
          "DELETE FROM pipeline_schedule_retry WHERE repository_id=?",
          params=[scope.id],
        ),
      )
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
        #|SELECT s.*,r.default_branch,r.name,t.name_key owner,u.name_key actor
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
    let id : Int64 = row.get_name("repository_id")
    let actor_id : Int64 = row.get_name("actor_id")
    let polled : Int64 = row.get_name("polled_minute")
    let revision : Int64 = row.get_name("scan_revision")
    // A retry can predate this process, but minutes between that failure
    // and startup were never scanned. Keep the set sparse.
    let minutes = pool.with_client(c => {
      c
      .query_all(
        "SELECT minute FROM pipeline_schedule_retry WHERE repository_id=? AND minute BETWEEN ? AND ? ORDER BY minute",
        params=[id, earliest, Int64::min(polled, minute)],
      )
      .map(r => (r.get_name("minute") : Int64))
    })
    let first = if polled < 0L {
      minute
    } else {
      Int64::max(polled + 1L, Int64::max(earliest, started_minute))
    }
    for due = first; due <= minute; due = due + 1L {
      minutes.push(due)
    }
    guard !minutes.is_empty() else { continue }
    let mut scan_failed = false
    let failures : Array[Int64] = []
    let workflows : Array[(String, Int64)] = []
    try {
      let actor = @identity.active_user_by_name(pool, row.get_name("actor"))
      let scope = @runtime.require_run_author(pool, actor, repo)
      guard actor.id == actor_id && scope.id == id else {
        raise @domain.NotFound(message="scheduled repository has changed")
      }
      let branch : String = row.get_name("default_branch")
      {
        let (reader, dir) = @repository.open_repository_read(
          pool,
          root,
          Some(actor),
          scope,
        )
        defer reader.close()
        let sha = @gitops.branch_sha(dir, branch)
        let output = @gitops.merge_git(dir, [
          "ls-tree", sha, ".github/workflows/",
        ])
        let paths = @domain.split_lines(output)
          .iter()
          .filter_map(line => line.split_once("\t").map(p => p.1.to_owned()))
          .filter(p => p.has_suffix(".yml") || p.has_suffix(".yaml"))
          .collect()
        guard paths.length() <= 64 else {
          raise @domain.BadRequest(message="too many scheduled workflows")
        }
        for path in paths {
          try {
            let source = read_workflow_source(dir, sha, path)
            let triggers = @workflow.triggers(source)
            let (matches, invalid_timezone) = matching_schedule_minutes(
              triggers.schedules,
              minutes,
            )
            scan_failed = scan_failed || invalid_timezone
            for due in matches {
              workflows.push((path, due))
            }
          } catch {
            err if @async.is_being_cancelled() => raise err
            _ => scan_failed = true
          }
        }
      }
      workflows.sort_by((a, b) => a.1.compare(b.1))
      for (path, due) in workflows {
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
          ),
        ) catch {
          err if @async.is_being_cancelled() => raise err
          _ => if !failures.contains(due) { failures.push(due) }
        }
      }
    } catch {
      err if @async.is_being_cancelled() => raise err
      _ => scan_failed = true
    }
    let retry = if scan_failed { minutes } else { failures }
    let error : String = if !retry.is_empty() {
      "One or more scheduled workflows could not run. Check workflow validation and runner access."
    } else if workflows.is_empty() {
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
              #|last_scan_ms=?,last_error=?,scan_revision=scan_revision+1
              #|WHERE repository_id=? AND enabled=1 AND actor_id=? AND scan_revision=?
              #|AND EXISTS (SELECT 1 FROM repository r JOIN team t ON t.id=r.team_id
              #|  WHERE r.id=pipeline_schedule_config.repository_id AND r.ready=1 AND t.name_key=? AND r.name=?)
            ),
            params=[
              minute,
              now_ms,
              error,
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
              "INSERT INTO pipeline_schedule_retry(repository_id,minute) VALUES(?,?)",
              params=[id, due],
            ),
          )
        }
      })
    })
  }
}

///|
async fn schedules_due(
  schedules : Array[@workflow.Schedule],
  now_ms : Int64,
) -> Bool {
  let minute = now_ms / 60000L
  let (matches, _) = matching_schedule_minutes(schedules, [minute])
  !matches.is_empty()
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
