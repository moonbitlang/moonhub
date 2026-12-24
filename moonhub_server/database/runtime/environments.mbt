///|
pub(all) enum RerunEnvironmentChange {
  Unchanged
  Changed
  MayChange
  SavedUnavailable
}

///|
pub async fn rerun_environment_change(
  tx : @database.DbReadSnapshot,
  run_id : RunId,
) -> RerunEnvironmentChange {
  let query =
    // language = SQL
    #|WITH pinned_jobs AS (
    #|  SELECT j.id, j.requires_containers, r.repository_id,
    #|    saved.environment_json
    #|  FROM pipeline_job j
    #|  JOIN pipeline_current_run r ON r.id = j.run_id
    #|  JOIN pipeline_job_saved_runner_image saved ON saved.job_id = j.id
    #|  WHERE j.run_id = $1
    #|),
    #|  candidates AS (
    #|    SELECT
    #|      j.id AS job_id,
    #|      route.use_saved_environment,
    #|      ROW_NUMBER() OVER (
    #|        PARTITION BY j.id,
    #|        p.id,
    #|        route.use_saved_environment ORDER BY route.is_default DESC,
    #|        route.environment_id
    #|      ) AS preference,
    #|      (
    #|        (route.environment_json::jsonb ->> 'image') = (j.environment_json::jsonb ->> 'image')
    #|        AND (route.environment_json::jsonb ->> 'selector') = (j.environment_json::jsonb ->> 'selector')
    #|        AND (route.environment_json::jsonb ->> 'architecture') = (j.environment_json::jsonb ->> 'architecture')
    #|      ) IS TRUE AS same_environment
    #|    FROM pinned_jobs j
    #|    JOIN pipeline_provider_job_routing_by_policy route ON route.job_id = j.id
    #|    JOIN pipeline_provider p ON p.id = route.provider_id
    #|    WHERE p.revoked = FALSE
    #|      AND (route.environment_json::jsonb ->> 'selector') IS DISTINCT FROM 'ubuntu-22.04'
    #|      AND p.paused = FALSE
    #|      AND (
    #|        p.repository_scope = 'all'
    #|        OR EXISTS (
    #|          SELECT 1
    #|          FROM pipeline_provider_repository grant_
    #|          WHERE grant_.provider_id = p.id
    #|            AND grant_.repository_id = j.repository_id
    #|        )
    #|      )
    #|      AND (
    #|        j.requires_containers = FALSE
    #|        OR (
    #|          (p.mode = 'vm' AND p.config_json::jsonb ->> 'execution_mode' = 'linux-vm' AND EXISTS (
    #|            SELECT 1 FROM pipeline_provider_label linux
    #|            WHERE linux.provider_id = p.id AND linux.label = 'linux'
    #|          ) AND NOT EXISTS (
    #|            SELECT 1 FROM pipeline_provider_label other_os
    #|            WHERE other_os.provider_id = p.id AND other_os.label IN ('windows', 'macos')
    #|          ))
    #|          OR (p.mode = 'asg' AND (p.config_json::jsonb ->> 'execution_mode') = 'linux-ci')
    #|        )
    #|      )
    #|      AND (
    #|        (
    #|          EXISTS (
    #|            SELECT 1
    #|            FROM pipeline_job_runner_group g
    #|            WHERE g.job_id = j.id
    #|          )
    #|          AND NOT EXISTS (
    #|            SELECT 1
    #|            FROM pipeline_job_label os
    #|            WHERE os.job_id = j.id
    #|              AND os.label IN ('linux', 'windows', 'macos')
    #|          )
    #|        )
    #|        OR EXISTS (
    #|          SELECT 1
    #|          FROM pipeline_provider_label os
    #|          WHERE os.provider_id = p.id
    #|            AND os.label = 'linux'
    #|        )
    #|      )
    #|  ),
    #|  options AS (
    #|    SELECT
    #|      j.id,
    #|      bool_or(c.use_saved_environment) AS saved_available,
    #|      bool_or(NOT c.use_saved_environment AND c.same_environment) AS current_same,
    #|      bool_or(NOT c.use_saved_environment AND NOT c.same_environment) AS current_different
    #|    FROM pinned_jobs j
    #|    LEFT JOIN candidates c ON c.job_id = j.id
    #|      AND c.preference = 1
    #|    GROUP BY j.id
    #|  )
    #|SELECT
    #|  EXISTS (
    #|    SELECT 1
    #|    FROM options
    #|    WHERE saved_available IS NOT TRUE
    #|  ) AS saved_unavailable,
    #|  EXISTS (
    #|    SELECT 1
    #|    FROM options
    #|    WHERE current_same IS NOT TRUE
    #|  ) AS changed,
    #|  EXISTS (
    #|    SELECT 1
    #|    FROM options
    #|    WHERE current_different
    #|  ) AS may_change
  let row = tx.query_one(query, params=[run_id.0])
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
pub async fn rerun_environment_changes(
  tx : @database.DbReadSnapshot,
  repository_id : @domain.RepositoryId,
  numbers : Array[RunNumber],
) -> Map[RunNumber, RerunEnvironmentChange] {
  let sql =
    // language = SQL
    #|SELECT id, number
    #|FROM pipeline_current_run
    #|WHERE repository_id = $1
    #|  AND merge_check_id IS NOT NULL
    #|  AND status = 'completed'
    #|  AND number = ANY($2::bigint[])
  let changes : Map[RunNumber, RerunEnvironmentChange] = Map([])
  let values = numbers.map(number => number.0)
  for row in tx.query_all(sql, params=[repository_id.0, values]) {
    changes[@ids.Id::new(row.get_name("number"))] = rerun_environment_change(
      tx,
      @ids.Id::new(row.get_name("id")),
    )
  }
  changes
}

///|
pub async fn provider_environments(
  tx : @database.DbReadSnapshot,
  provider_id : Int64,
) -> Array[@environment.Profile] {
  let sql =
    // language = SQL
    #|SELECT id, environment_json,
    #|  is_default
    #|FROM pipeline_provider_environment
    #|WHERE provider_id = $1
    #|  AND current_environment_id IS NULL
    #|ORDER BY ordinal, id
  tx
  .query_all(sql, params=[provider_id])
  .map(row => {
    id: (row.get_name("id") : Int64).to_string(),
    environment: @json.from_json(
      @json.parse((row.get_name("environment_json") : String)),
    ),
    is_default: row.get_name("is_default"),
  })
}

///|
pub async fn linux_provider(
  tx : @database.DbReadSnapshot,
  provider_id : Int64,
) -> Bool {
  let sql =
    // language = SQL
    #|SELECT 1
    #|FROM pipeline_provider_label
    #|WHERE provider_id = $1
    #|  AND label = 'linux'
  tx.query_opt(sql, params=[provider_id]) is Some(_)
}

///|
pub async fn has_provider_label(
  tx : @database.DbTransaction,
  provider_id : Int64,
  label : String,
) -> Bool {
  let sql =
    // language = SQL
    #|SELECT 1
    #|FROM pipeline_provider_label
    #|WHERE provider_id = $1
    #|  AND label = $2
  tx.query_opt(sql, params=[provider_id, label]) is Some(_)
}

///|
pub async fn delete_environment_profile(
  tx : @database.DbTransaction,
  id : Int64,
  provider_id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|DELETE FROM pipeline_provider_environment
    #|WHERE id = $1
    #|  AND provider_id = $2
  tx.execute(sql, params=[id, provider_id])
}

///|
pub async fn clear_profile_defaults(
  tx : @database.DbTransaction,
  provider_id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_provider_environment
    #|SET name = '__editing_' || id,
    #|  is_default = FALSE
    #|WHERE provider_id = $1
    #|  AND current_environment_id IS NULL
  tx.execute(sql, params=[provider_id])
}

///|
pub async fn archive_profile(
  tx : @database.DbTransaction,
  name : String,
  id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO pipeline_provider_environment (
    #|  provider_id,
    #|  name,
    #|  environment_json,
    #|  labels_json,
    #|  is_default,
    #|  ordinal,
    #|  current_environment_id,
    #|  release_json
    #|)
    #|SELECT provider_id, $1, environment_json, labels_json, FALSE,
    #|  ordinal, id, release_json
    #|FROM pipeline_provider_environment
    #|WHERE id = $2
  tx.execute(sql, params=[name, id])
}

///|
pub async fn update_profile(
  tx : @database.DbTransaction,
  value : @environment.Definition,
  is_default : Bool,
  ordinal : Int64,
  unchanged : Bool,
  id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_provider_environment
    #|SET
    #|  name = $1,
    #|  environment_json = $2,
    #|  labels_json = $3,
    #|  is_default = $4,
    #|  ordinal = $5,
    #|  release_json = CASE WHEN $6 THEN release_json ELSE NULL END
    #|WHERE id = $7
  tx.execute(sql, params=[
    value.name,
    ToJson::to_json(value).stringify(),
    ToJson::to_json(value.effective_labels()).stringify(),
    is_default,
    ordinal,
    unchanged,
    id,
  ])
}

///|
pub async fn insert_profile(
  tx : @database.DbTransaction,
  provider_id : Int64,
  value : @environment.Definition,
  is_default : Bool,
  ordinal : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO pipeline_provider_environment (provider_id, name, environment_json, labels_json, is_default, ordinal)
    #|VALUES ($1, $2, $3, $4, $5, $6)
  tx.execute(sql, params=[
    provider_id,
    value.name,
    ToJson::to_json(value).stringify(),
    ToJson::to_json(value.effective_labels()).stringify(),
    is_default,
    ordinal,
  ])
}

///|
pub async fn publish_profiles(
  tx : @database.DbTransaction,
  provider_id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_provider
    #|SET config_revision = config_revision + 1,
    #|  control_status = 'pending'
    #|WHERE id = $1
  tx.execute(sql, params=[provider_id])
}

///|
pub async fn job_environments(
  client : @database.Database,
  run_id : RunId,
) -> Map[String, @environment.Definition] {
  let sql =
    // language = SQL
    #|SELECT j.job_key, e.environment_json
    #|FROM pipeline_job j
    #|JOIN pipeline_job_saved_runner_image e ON e.job_id = j.id
    #|WHERE j.run_id = $1
  let result : Map[String, @environment.Definition] = Map([])
  for row in client.query_all(sql, params=[run_id.0]) {
    result[row.get_name("job_key")] = @json.from_json(
      @json.parse((row.get_name("environment_json") : String)),
    )
  }
  result
}
