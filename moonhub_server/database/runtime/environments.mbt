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
    #|WITH pinned_jobs AS (
    #|  SELECT j.id, j.requires_containers, r.repository_id, saved.environment_json
    #|  FROM pipeline_job j JOIN pipeline_current_run r ON r.id=j.run_id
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
pub async fn rerun_environment_changes(
  tx : @database.DbReadSnapshot,
  repository_id : @domain.RepositoryId,
  numbers : Array[RunNumber],
) -> Map[RunNumber, RerunEnvironmentChange] {
  let changes : Map[RunNumber, RerunEnvironmentChange] = Map([])
  for
    row in tx.query_all(
      "SELECT id, number FROM pipeline_current_run WHERE repository_id=? AND merge_check_id IS NOT NULL AND status='completed' AND number IN (SELECT CAST(value AS BIGINT) FROM json_each(?))",
      params=[repository_id, ToJson::to_json(numbers).stringify()],
    ) {
    changes[row.get_name("number")] = rerun_environment_change(
      tx,
      row.get_name("id"),
    )
  }
  changes
}

///|
pub async fn provider_environments(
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
pub async fn linux_provider(
  tx : @database.DbReadSnapshot,
  provider_id : Int64,
) -> Bool {
  tx.query_opt(
    "SELECT 1 FROM pipeline_provider_label WHERE provider_id=? AND label='linux'",
    params=[provider_id],
  )
  is Some(_)
}

///|
pub async fn has_provider_label(
  tx : @database.DbTransaction,
  provider_id : Int64,
  label : String,
) -> Bool {
  tx.query_opt(
    "SELECT 1 FROM pipeline_provider_label WHERE provider_id=? AND label=?",
    params=[provider_id, label],
  )
  is Some(_)
}

///|
pub async fn delete_environment_profile(
  tx : @database.DbTransaction,
  id : Int64,
  provider_id : Int64,
) -> Int32 {
  tx.execute(
    "DELETE FROM pipeline_provider_environment WHERE id=? AND provider_id=?",
    params=[id, provider_id],
  )
}

///|
pub async fn clear_profile_defaults(
  tx : @database.DbTransaction,
  provider_id : Int64,
) -> Int32 {
  tx.execute(
    "UPDATE pipeline_provider_environment SET name='__editing_' || id,is_default=0 WHERE provider_id=? AND current_environment_id IS NULL",
    params=[provider_id],
  )
}

///|
pub async fn archive_profile(
  tx : @database.DbTransaction,
  name : String,
  id : Int64,
) -> Int32 {
  tx.execute(
    "INSERT INTO pipeline_provider_environment(provider_id,name,environment_json,labels_json,is_default,ordinal,current_environment_id,release_json) SELECT provider_id,?,environment_json,labels_json,0,ordinal,id,release_json FROM pipeline_provider_environment WHERE id=?",
    params=[name, id],
  )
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
  tx.execute(
    "UPDATE pipeline_provider_environment SET name=?,environment_json=?,labels_json=?,is_default=?,ordinal=?,release_json=CASE WHEN ? THEN release_json ELSE NULL END WHERE id=?",
    params=[
      value.name,
      ToJson::to_json(value).stringify(),
      ToJson::to_json(value.effective_labels()).stringify(),
      is_default,
      ordinal,
      unchanged,
      id,
    ],
  )
}

///|
pub async fn insert_profile(
  tx : @database.DbTransaction,
  provider_id : Int64,
  value : @environment.Definition,
  is_default : Bool,
  ordinal : Int64,
) -> Int32 {
  tx.execute(
    "INSERT INTO pipeline_provider_environment(provider_id,name,environment_json,labels_json,is_default,ordinal) VALUES(?,?,?,?,?,?)",
    params=[
      provider_id,
      value.name,
      ToJson::to_json(value).stringify(),
      ToJson::to_json(value.effective_labels()).stringify(),
      is_default,
      ordinal,
    ],
  )
}

///|
pub async fn publish_profiles(
  tx : @database.DbTransaction,
  provider_id : Int64,
) -> Int32 {
  tx.execute(
    "UPDATE pipeline_provider SET config_revision=config_revision+1,control_status='pending' WHERE id=?",
    params=[provider_id],
  )
}

///|
pub async fn job_environments(
  client : @database.DbClient,
  run_id : RunId,
) -> Map[String, @environment.Definition] {
  let result : Map[String, @environment.Definition] = Map([])
  for
    row in client.query_all(
      "SELECT j.job_key,e.environment_json FROM pipeline_job j JOIN pipeline_job_saved_runner_image e ON e.job_id=j.id WHERE j.run_id=?",
      params=[run_id],
    ) {
    result[row.get_name("job_key")] = @json.from_json(
      @json.parse((row.get_name("environment_json") : String)),
    )
  }
  result
}
