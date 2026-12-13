///|
pub enum RerunEnvironmentChange {
  Unchanged
  Changed
  MayChange
  SavedUnavailable
}

///|
pub async fn rerun_environment_change(
  tx : @database.DbReadSnapshot,
  run_id : Int64,
) -> RerunEnvironmentChange {
  let query =
    #|WITH pinned_jobs AS (
    #|  SELECT j.id, j.requires_containers, r.repository_id, saved.environment_json
    #|  FROM pipeline_job j JOIN pipeline_run r ON r.id=j.run_id
    #|  JOIN pipeline_job_saved_runner_image saved ON saved.job_id=j.id
    #|  WHERE j.run_id=?
    #|), candidates AS (
    #|  SELECT j.id AS job_id, route.use_saved_environment,
    #|    ROW_NUMBER() OVER (PARTITION BY j.id, p.id, route.use_saved_environment
    #|      ORDER BY route.is_default DESC, route.environment_id) AS preference,
    #|    CASE WHEN
    #|      json_extract(route.environment_json,'$.image')=json_extract(j.environment_json,'$.image')
    #|      AND json_extract(route.environment_json,'$.selector')=json_extract(j.environment_json,'$.selector')
    #|      AND json_extract(route.environment_json,'$.architecture')=json_extract(j.environment_json,'$.architecture')
    #|      THEN 1 ELSE 0
    #|    END AS same_environment
    #|  FROM pinned_jobs j
    #|  JOIN pipeline_provider_job_routing_by_policy route ON route.job_id=j.id
    #|  JOIN pipeline_provider p ON p.id=route.provider_id
    #|  WHERE p.revoked=0 AND p.paused=0
    #|    AND (p.repository_scope='all' OR EXISTS (
    #|      SELECT 1 FROM pipeline_provider_repository grant_
    #|      WHERE grant_.provider_id=p.id AND grant_.repository_id=j.repository_id))
    #|    AND (j.requires_containers=0 OR (p.mode='asg' AND json_extract(p.config_json,'$.execution_mode')='linux-ci'))
    #|    AND ((EXISTS (SELECT 1 FROM pipeline_job_runner_group g WHERE g.job_id=j.id)
    #|      AND NOT EXISTS (SELECT 1 FROM pipeline_job_label os WHERE os.job_id=j.id AND os.label IN ('linux','windows','macos')))
    #|      OR EXISTS (SELECT 1 FROM pipeline_provider_label os WHERE os.provider_id=p.id AND os.label='linux'))
    #|), options AS (
    #|  SELECT j.id,
    #|    MAX(CASE WHEN c.use_saved_environment=1 THEN 1 ELSE 0 END) AS saved_available,
    #|    MAX(CASE WHEN c.use_saved_environment=0 AND c.same_environment=1 THEN 1 ELSE 0 END) AS current_same,
    #|    MAX(CASE WHEN c.use_saved_environment=0 AND c.same_environment=0 THEN 1 ELSE 0 END) AS current_different
    #|  FROM pinned_jobs j LEFT JOIN candidates c ON c.job_id=j.id AND c.preference=1
    #|  GROUP BY j.id
    #|)
    #|SELECT EXISTS (SELECT 1 FROM options WHERE saved_available=0) AS saved_unavailable,
    #|  EXISTS (SELECT 1 FROM options WHERE current_same=0) AS changed,
    #|  EXISTS (SELECT 1 FROM options WHERE current_different=1) AS may_change
  let row = tx.query_one(query, params=[run_id])
  if row.get_name("saved_unavailable") {
    SavedUnavailable
  } else if row.get_name("changed") {
    Changed
  } else if row.get_name("may_change") {
    MayChange
  } else {
    Unchanged
  }
}

///|
pub async fn Coordinator::rerun_environment_changes(
  self : Coordinator,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
  numbers : Array[Int64],
) -> Map[Int64, RerunEnvironmentChange] {
  if numbers.is_empty() {
    return Map([])
  }
  let scope = require_run_author(self.pool, actor, repo)
  self.pool.with_client(client => {
    client.with_read_snapshot(tx => {
      let changes : Map[Int64, RerunEnvironmentChange] = Map([])
      for
        row in tx.query_all(
          "SELECT id, number FROM pipeline_run WHERE repository_id=? AND merge_check_id IS NOT NULL AND status='completed' AND number IN (SELECT CAST(value AS BIGINT) FROM json_each(?))",
          params=[scope.id, ToJson::to_json(numbers).stringify()],
        ) {
        changes[row.get_name("number")] = rerun_environment_change(
          tx,
          row.get_name("id"),
        )
      }
      changes
    })
  })
}

///|
async fn provider_environments(
  tx : @database.DbReadSnapshot,
  provider_id : Int64,
) -> Array[@environment.Profile] {
  tx
  .query_all(
    "SELECT id,environment_json,is_default FROM pipeline_provider_environment WHERE provider_id=? AND current_environment_id IS NULL ORDER BY ordinal,id",
    params=[provider_id],
  )
  .map(row => {
    id: (row.get_name("id") : Int64).to_string(),
    environment: @json.from_json(
      @json.parse((row.get_name("environment_json") : String)),
    ),
    is_default: row.get_name("is_default"),
  })
}

///|
async fn configurable_environments(
  tx : @database.DbReadSnapshot,
  row : @database.DbRow,
) -> Bool {
  (row.get_name("mode") : String) == "docker" &&
  disposable_provider_os(row) is None &&
  tx.query_opt(
    "SELECT 1 FROM pipeline_provider_label WHERE provider_id=? AND label='linux'",
    params=[(row.get_name("id") : Int64)],
  )
  is Some(_)
}

///|
async fn validate_environment_provider_labels(
  tx : @database.DbTransaction,
  provider_id : Int64,
  labels : Array[String],
) -> Unit {
  let environments = provider_environments(tx.reader(), provider_id)
  guard environments.is_empty() || labels.contains("linux") else {
    raise @domain.BadRequest(
      message="Remove named Linux environments before changing the provider operating system.",
    )
  }
  for profile in environments {
    guard @environment.is_environment_label(profile.environment.name) ||
      !labels.contains(profile.environment.name) else {
      raise @domain.BadRequest(
        message="Environment names cannot also be shared provider labels.",
      )
    }
  }
}

///|
pub async fn Coordinator::save_provider_environments(
  self : Coordinator,
  actor : @domain.CurrentUser,
  provider_id : Int64,
  revision : Int64,
  values : Array[@environment.Definition],
  default_name : String,
  profile_ids? : Array[String?],
) -> Unit {
  require_provider_admin(self.pool, actor)
  if @environment.validate_set(values, default_name) is Some(message) {
    raise @domain.BadRequest(message~)
  }
  self.pool.with_client(client => {
    client.with_transaction(
      tx => {
        let row = tx.query_opt(
          "SELECT * FROM pipeline_provider WHERE id=? AND revoked=0",
          params=[provider_id],
        )
        guard row is Some(row) else {
          raise @domain.NotFound(message="Provider not found.")
        }
        guard (row.get_name("config_revision") : Int64) == revision else {
          raise Conflict("Configuration changed. Reload before saving.")
        }
        guard configurable_environments(tx.reader(), row) else {
          raise @domain.BadRequest(
            message="Multiple environments require a Linux Docker provider.",
          )
        }
        guard values.is_empty() ||
          (row.get_name("environment_protocol") : Int64) >= 1L else {
          raise @domain.BadRequest(
            message="Update and connect moonhub-runner before configuring multiple environments.",
          )
        }
        for value in values {
          if !@environment.is_environment_label(value.name) &&
            tx.query_opt(
              "SELECT 1 FROM pipeline_provider_label WHERE provider_id=? AND label=?",
              params=[provider_id, value.name],
            )
            is Some(_) {
            raise @domain.BadRequest(
              message="An environment name cannot also be a shared provider label.",
            )
          }
        }
        let previous = provider_environments(tx.reader(), provider_id)
        if (
            profile_ids is None ||
            profile_ids == Some(previous.map(profile => Some(profile.id)))
          ) &&
          previous.length() == values.length() &&
          previous
          .iter()
          .zip(values.iter())
          .all(pair => {
            pair.0.environment == pair.1 &&
            pair.0.is_default == (pair.1.name == default_name)
          }) {
          return
        }
        let ids = match profile_ids {
          Some(ids) => {
            guard ids.length() == values.length() else {
              raise @domain.BadRequest(
                message="Invalid environment identities.",
              )
            }
            ids
          }
          None =>
            values.map(value => {
              previous
              .iter()
              .find_first(profile => profile.environment.name == value.name)
              .map(profile => profile.id)
            })
        }
        let retained : Map[String, Bool] = Map([])
        for id in ids {
          if id is Some(id) {
            guard !retained.contains(id) &&
              previous.any(profile => profile.id == id) else {
              raise Conflict(
                "Environment identity changed. Reload before saving.",
              )
            }
            retained[id] = true
          }
        }
        for profile in previous {
          if !retained.contains(profile.id) {
            ignore(
              tx.execute(
                "DELETE FROM pipeline_provider_environment WHERE id=? AND provider_id=?",
                params=[
                  parse_protocol_int64(
                    profile.id,
                    "Invalid environment identity.",
                  ),
                  provider_id,
                ],
              ),
            )
          }
        }
        // Clear unique names/defaults before applying renames and reordering.
        ignore(
          tx.execute(
            "UPDATE pipeline_provider_environment SET name='__editing_' || id,is_default=0 WHERE provider_id=? AND current_environment_id IS NULL",
            params=[provider_id],
          ),
        )
        for ordinal = 0; ordinal < values.length(); ordinal = ordinal + 1 {
          let value = values[ordinal]
          let definition = ToJson::to_json(value).stringify()
          let labels = ToJson::to_json(value.effective_labels()).stringify()
          match ids[ordinal] {
            Some(id) => {
              let id = parse_protocol_int64(id, "Invalid environment identity.")
              let old = previous
                .iter()
                .find_first(profile => profile.id == id.to_string())
                .unwrap()
              if old.environment != value {
                ignore(
                  tx.execute(
                    "INSERT INTO pipeline_provider_environment(provider_id,name,environment_json,labels_json,is_default,ordinal,current_environment_id,release_json) SELECT provider_id,?,environment_json,labels_json,0,ordinal,id,release_json FROM pipeline_provider_environment WHERE id=?",
                    params=[old.environment.name, id],
                  ),
                )
              }
              ignore(
                tx.execute(
                  "UPDATE pipeline_provider_environment SET name=?,environment_json=?,labels_json=?,is_default=?,ordinal=?,release_json=CASE WHEN ? THEN release_json ELSE NULL END WHERE id=?",
                  params=[
                    value.name,
                    definition,
                    labels,
                    value.name == default_name,
                    ordinal.to_int64(),
                    old.environment == value,
                    id,
                  ],
                ),
              )
            }
            None =>
              ignore(
                tx.execute(
                  "INSERT INTO pipeline_provider_environment(provider_id,name,environment_json,labels_json,is_default,ordinal) VALUES(?,?,?,?,?,?)",
                  params=[
                    provider_id,
                    value.name,
                    definition,
                    labels,
                    value.name == default_name,
                    ordinal.to_int64(),
                  ],
                ),
              )
          }
        }
        ignore(
          tx.execute(
            "UPDATE pipeline_provider SET config_revision=config_revision+1,control_status='pending' WHERE id=?",
            params=[provider_id],
          ),
        )
      },
      immediate=true,
    )
  })
}

///|
pub async fn Coordinator::job_environments(
  self : Coordinator,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
  number : Int64,
) -> Map[String, @environment.Definition] {
  let run = get_run(self.pool, actor, repo, number)
  self.pool.with_client(client => {
    let result : Map[String, @environment.Definition] = Map([])
    for
      row in client.query_all(
        "SELECT j.job_key,e.environment_json FROM pipeline_job j JOIN pipeline_job_saved_runner_image e ON e.job_id=j.id WHERE j.run_id=?",
        params=[run.id],
      ) {
      result[row.get_name("job_key")] = @json.from_json(
        @json.parse((row.get_name("environment_json") : String)),
      )
    }
    result
  })
}
