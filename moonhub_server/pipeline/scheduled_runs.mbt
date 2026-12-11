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
    ignore(
      c.execute(
        "INSERT INTO pipeline_schedule_config(repository_id,actor_id,enabled,polled_minute) VALUES(?,?,?,?) ON CONFLICT(repository_id) DO UPDATE SET actor_id=excluded.actor_id,enabled=excluded.enabled,last_error='',polled_minute=CASE WHEN pipeline_schedule_config.enabled<>excluded.enabled OR pipeline_schedule_config.actor_id<>excluded.actor_id THEN excluded.polled_minute ELSE pipeline_schedule_config.polled_minute END",
        params=[scope.id, actor.id, enabled, previous_minute],
      ),
    )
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
  now_ms~ : Int64 = @env.now().reinterpret_as_int64(),
) -> Unit {
  let minute = now_ms / 60000L
  let rows = pool.with_client(c => {
    c.query_all(
      "SELECT s.*,r.default_branch,r.name,t.name_key owner,u.name_key actor FROM pipeline_schedule_config s JOIN repository r ON r.id=s.repository_id JOIN team t ON t.id=r.team_id JOIN \"user\" u ON u.id=s.actor_id WHERE s.enabled=1 AND r.ready=1 AND u.status='active' AND s.polled_minute<? ORDER BY s.polled_minute,s.repository_id LIMIT 20",
      params=[minute],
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
    let first = if polled < 0L {
      minute
    } else {
      Int64::max(polled + 1L, minute - schedule_lookback_minutes + 1L)
    }
    let mut failed = false
    try {
      let actor = @identity.active_user_by_name(pool, row.get_name("actor"))
      let scope = @runtime.require_run_author(pool, actor, repo)
      guard scope.id == id else {
        raise @domain.NotFound(message="scheduled repository has changed")
      }
      let branch : String = row.get_name("default_branch")
      let workflows : Array[(String, Int64)] = []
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
              first,
              minute,
            )
            failed = failed || invalid_timezone
            for due in matches {
              workflows.push((path, due))
            }
          } catch {
            err if @async.is_being_cancelled() => raise err
            _ => failed = true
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
          ),
        ) catch {
          err if @async.is_being_cancelled() => raise err
          _ => failed = true
        }
      }
    } catch {
      err if @async.is_being_cancelled() => raise err
      _ => failed = true
    }
    pool.with_client(c => {
      ignore(
        c.execute(
          "UPDATE pipeline_schedule_config SET polled_minute=?,last_error=? WHERE repository_id=? AND enabled=1 AND actor_id=? AND polled_minute=? AND EXISTS (SELECT 1 FROM repository r JOIN team t ON t.id=r.team_id WHERE r.id=pipeline_schedule_config.repository_id AND r.ready=1 AND t.name_key=?)",
          params=[
            minute,
            if failed {
              "One or more scheduled workflows could not run. Check workflow validation and runner access."
            } else {
              ""
            },
            id,
            actor_id,
            polled,
            repo.owner,
          ],
        ),
      )
    })
  }
}

///|
async fn schedules_due(
  schedules : Array[@workflow.Schedule],
  now_ms : Int64,
) -> Bool {
  let minute = now_ms / 60000L
  let (matches, _) = matching_schedule_minutes(schedules, minute, minute)
  !matches.is_empty()
}

///|
async fn matching_schedule_minutes(
  schedules : Array[@workflow.Schedule],
  first : Int64,
  last : Int64,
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
    for minute = first; minute <= last; minute = minute + 1L {
      if schedule.matches(minute * 60L, zone) && !matches.contains(minute) {
        matches.push(minute)
      }
    }
  }
  (matches, invalid_timezone)
}
