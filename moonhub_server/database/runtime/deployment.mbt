///|
#derive(ToJson, FromJson)
pub struct DeploymentSnapshot {
  id : Int64
  name : String
  variables : Map[String, String]
}

///|
struct EncodedDeploymentSnapshot {
  data : String
}

///|
pub fn EncodedDeploymentSnapshot::byte_length(
  self : EncodedDeploymentSnapshot,
) -> Int32 {
  @utf8.encode(self.data).length()
}

///|
pub fn DeploymentSnapshot::variable_bytes(self : DeploymentSnapshot) -> Int32 {
  @utf8.encode(ToJson::to_json(self.variables).stringify()).length()
}

///|
pub fn encode_deployment_snapshot(
  environments : Array[DeploymentSnapshot],
) -> EncodedDeploymentSnapshot {
  let snapshots : Map[String, DeploymentSnapshot] = Map([])
  for environment in environments {
    snapshots[environment.name.to_lower()] = environment
  }
  { data: ToJson::to_json(snapshots).stringify(), }
}

///|
let select_pipeline_run_deployment_snapshot_sql : String =
  // language = SQL
  #|SELECT data_json
  #|FROM pipeline_run_deployment_snapshot
  #|WHERE run_id = $1

///|
pub async fn historical_deployment_snapshot(
  tx : @database.DbTransaction,
  source : RunId,
) -> EncodedDeploymentSnapshot? {
  tx
  .query_opt(select_pipeline_run_deployment_snapshot_sql, params=[source.0])
  .map(row => EncodedDeploymentSnapshot::{ data: row.get_name("data_json"), })
}

///|
let select_deployment_environment_variable_sql : String =
  // language = SQL
  #|SELECT name, value
  #|FROM deployment_environment_variable
  #|WHERE environment_id = $1

///|
pub async fn deployment_environments(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
) -> Array[DeploymentSnapshot] {
  let select_repository_deployment_environment_sql =
    // language = SQL
    #|SELECT id, name
    #|FROM repository_deployment_environment
    #|WHERE repository_id = $1
    #|ORDER BY id
  let environments = []
  for
    row in tx.query_all(select_repository_deployment_environment_sql, params=[
      repository_id.0,
    ]) {
    let id : Int64 = row.get_name("id")
    let name : String = row.get_name("name")
    let variables : Map[String, String] = Map([])
    for
      value in tx.query_all(select_deployment_environment_variable_sql, params=[
        id,
      ]) {
      variables[value.get_name("name")] = value.get_name("value")
    }
    environments.push(DeploymentSnapshot::{ id, name, variables, })
  }
  environments
}

///|
pub async fn insert_deployment_snapshot(
  tx : @database.DbTransaction,
  run_id : RunId,
  snapshot : EncodedDeploymentSnapshot,
) -> Unit {
  let sql =
    // language = SQL
    #|INSERT INTO pipeline_run_deployment_snapshot (run_id, data_json)
    #|VALUES ($1, $2)
  ignore(tx.execute(sql, params=[run_id.0, snapshot.data]))
}

///|
pub async fn job_environment_id(
  tx : @database.DbTransaction,
  job_id : JobId,
) -> @v1.ResourceId? {
  let sql =
    // language = SQL
    #|SELECT *
    #|FROM pipeline_job_deployment
    #|WHERE job_id = $1
  tx
  .query_opt(sql, params=[job_id.0])
  .map(row => @ids.Id::new(row.get_name("environment_id")))
}

///|
pub async fn deployment_snapshot(
  tx : @database.DbTransaction,
  run_id : RunId,
) -> Map[String, DeploymentSnapshot] {
  let row = tx.query_one(select_pipeline_run_deployment_snapshot_sql, params=[
    run_id.0,
  ])
  @json.from_json(@json.parse((row.get_name("data_json") : String)))
}

///|
pub async fn insert_deployment(
  tx : @database.DbTransaction,
  job_id : JobId,
  environment_id : @v1.ResourceId,
  name : String,
  url : String,
  variables : Map[String, String],
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO pipeline_job_deployment (job_id, environment_id, name, url, policy_version, state, variables_json)
    #|VALUES ($1, $2, $3, $4, 0, 'pending', $5)
  tx.execute(sql, params=[
    job_id.0,
    environment_id.0,
    name,
    url,
    ToJson::to_json(variables).stringify(),
  ])
}

///|
pub struct DeploymentPolicy {
  version : @v1.Version
  reviewers : Array[@domain.UserId]
}

///|
pub async fn deployment_policy(
  tx : @database.DbTransaction,
  environment_id : @v1.ResourceId,
  repository_id : @domain.RepositoryId,
) -> DeploymentPolicy? {
  let sql =
    // language = SQL
    #|SELECT version, reviewers_json
    #|FROM repository_deployment_environment
    #|WHERE id = $1
    #|  AND repository_id = $2
  tx
  .query_opt(sql, params=[environment_id.0, repository_id.0])
  .map(row => {
    version: @ids.Version::new(row.get_name("version")),
    reviewers: decode_reviewers((row.get_name("reviewers_json") : String)),
  })
}

///|
pub async fn apply_policy(
  tx : @database.DbTransaction,
  version : @v1.Version,
  state : @v1.DeploymentState,
  job_id : JobId,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_job_deployment
    #|SET policy_version = $1,
    #|  state = $2
    #|WHERE job_id = $3
    #|  AND policy_version <> $4
  tx.execute(sql, params=[version.0, state.to_string(), job_id.0, version.0])
}

///|
pub async fn deployment_state(
  tx : @database.DbTransaction,
  job_id : JobId,
) -> @v1.DeploymentState {
  let sql =
    // language = SQL
    #|SELECT state
    #|FROM pipeline_job_deployment
    #|WHERE job_id = $1
  let row = tx.query_one(sql, params=[job_id.0])
  @v1.DeploymentState::parse(row.get_name("state"))
}

///|
pub async fn deployment_admitted(
  tx : @database.DbTransaction,
  job_id : JobId,
) -> Bool {
  let sql =
    // language = SQL
    #|SELECT job_id
    #|FROM pipeline_deployment_admission
    #|WHERE job_id = $1
  tx.query_opt(sql, params=[job_id.0]) is Some(_)
}

///|
pub async fn reset_deployment(
  tx : @database.DbTransaction,
  job_id : JobId,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_job_deployment
    #|SET state = 'pending'
    #|WHERE job_id = $1
    #|  AND state = 'approved'
  tx.execute(sql, params=[job_id.0])
}

///|
pub async fn deployment_variables(
  tx : @database.DbTransaction,
  job_id : JobId,
) -> Map[String, String]? {
  let sql =
    // language = SQL
    #|SELECT variables_json
    #|FROM pipeline_job_deployment
    #|WHERE job_id = $1
  tx
  .query_opt(sql, params=[job_id.0])
  .map(row => {
    @json.from_json(@json.parse((row.get_name("variables_json") : String)))
  })
}

///|
pub struct DeploymentGate {
  job_id : JobId
  current_job_id : JobId
  job_key : String
  environment_id : @v1.ResourceId
  name : String
  url : String
  policy_version : @v1.Version
  state : @v1.DeploymentState
  job_status : JobState
  reviewer_access : Bool
  current_version : @v1.Version?
  reviewers : Array[@domain.UserId]
}

///|
pub async fn deployment_gates(
  client : @database.Database,
  repository_id : @domain.RepositoryId,
  actor_id : @domain.UserId,
  run_id : RunId,
) -> Array[DeploymentGate] {
  let sql =
    // language = SQL
    #|SELECT
    #|  d.*,
    #|  j.id AS current_job_id,
    #|  j.job_key,
    #|  e.reviewers_json,
    #|  e.version AS current_version,
    #|  j.status AS job_status,
    #|  EXISTS (
    #|    SELECT 1
    #|    FROM collaboration_access access
    #|    WHERE access.repository_id = $1
    #|      AND access.user_id = $2
    #|      AND access.contributor
    #|  ) AS reviewer_access
    #|FROM pipeline_job j
    #|LEFT JOIN pipeline_job_reuse reuse ON reuse.job_id = j.id
    #|JOIN pipeline_job_deployment d ON d.job_id = COALESCE(reuse.source_job_id, j.id)
    #|LEFT JOIN repository_deployment_environment e ON e.id = d.environment_id
    #|WHERE j.run_id = $3
    #|ORDER BY j.ordinal
  client
  .query_all(sql, params=[repository_id.0, actor_id.0, run_id.0])
  .map(row => {
    job_id: @ids.Id::new(row.get_name("job_id")),
    current_job_id: @ids.Id::new(row.get_name("current_job_id")),
    job_key: row.get_name("job_key"),
    environment_id: @ids.Id::new(row.get_name("environment_id")),
    name: row.get_name("name"),
    url: row.get_name("url"),
    policy_version: @ids.Version::new(row.get_name("policy_version")),
    state: @v1.DeploymentState::parse(row.get_name("state")),
    job_status: JobState::parse(row.get_name("job_status")),
    reviewer_access: row.get_name("reviewer_access"),
    current_version: match (row.get_name("current_version") : Int64?) {
      Some(n) => Some(@ids.Version::new(n))
      None => None
    },
    reviewers: decode_reviewers(
      (row.get_name("reviewers_json") : String?).unwrap_or("[]"),
    ),
  })
}

///|
pub async fn deployment_reviews(
  client : @database.Database,
  job_id : JobId,
) -> Array[@v1.DeploymentReview] {
  let sql =
    // language = SQL
    #|SELECT actor_id, decision,
    #|  policy_version, created_at
    #|FROM pipeline_deployment_review
    #|WHERE job_id = $1
    #|ORDER BY id
  client
  .query_all(sql, params=[job_id.0])
  .map(row => {
    actor_id: Nullable(
      match (row.get_name("actor_id") : Int64?) {
        Some(n) => Some(@ids.Id::new(n))
        None => None
      },
    ),
    decision: @v1.ReviewOutcome::parse(row.get_name("decision")),
    policy_version: @ids.Version::new(row.get_name("policy_version")),
    created_at: row.get_name("created_at"),
  })
}

///|
pub async fn deployment_reviews_by_jobs(
  client : @database.Database,
  job_ids : Array[Int64],
) -> Map[Int64, Array[@v1.DeploymentReview]] {
  let result : Map[Int64, Array[@v1.DeploymentReview]] = Map([])
  if job_ids.is_empty() {
    return result
  }
  let sql =
    // language = SQL
    #|SELECT job_id, actor_id, decision,
    #|  policy_version, created_at
    #|FROM pipeline_deployment_review
    #|WHERE job_id = ANY($1::bigint[])
    #|ORDER BY id
  for row in client.query_all(sql, params=[job_ids]) {
    let job_id : Int64 = row.get_name("job_id")
    let reviews = result.get_or_init(job_id, () => [])
    reviews.push({
      actor_id: Nullable(
        match (row.get_name("actor_id") : Int64?) {
          Some(n) => Some(@ids.Id::new(n))
          None => None
        },
      ),
      decision: @v1.ReviewOutcome::parse(row.get_name("decision")),
      policy_version: @ids.Version::new(row.get_name("policy_version")),
      created_at: row.get_name("created_at"),
    })
  }
  result
}

///|
pub struct PendingReview {
  environment_id : @v1.ResourceId
  policy_version : @v1.Version
  current_version : @v1.Version
  reviewers : Array[@domain.UserId]
  state : @v1.DeploymentState
  status : JobState
}

///|
pub async fn deployment_for_review(
  tx : @database.DbTransaction,
  job_id : JobId,
  run_id : RunId,
  repository_id : @domain.RepositoryId,
) -> PendingReview? {
  let sql =
    // language = SQL
    #|SELECT d.*, e.reviewers_json, e.version AS current_version,
    #|  j.status
    #|FROM pipeline_job_deployment d
    #|JOIN pipeline_job j ON j.id = d.job_id
    #|JOIN repository_deployment_environment e ON e.id = d.environment_id
    #|WHERE d.job_id = $1
    #|  AND j.run_id = $2
    #|  AND e.repository_id = $3
  tx
  .query_opt(sql, params=[job_id.0, run_id.0, repository_id.0])
  .map(row => {
    environment_id: @ids.Id::new(row.get_name("environment_id")),
    policy_version: @ids.Version::new(row.get_name("policy_version")),
    current_version: @ids.Version::new(row.get_name("current_version")),
    reviewers: decode_reviewers((row.get_name("reviewers_json") : String)),
    state: @v1.DeploymentState::parse(row.get_name("state")),
    status: JobState::parse(row.get_name("status")),
  })
}

///|
let select_user_sql : String =
  // language = SQL
  #|SELECT user_id
  #|FROM collaboration_access
  #|WHERE repository_id = $1
  #|  AND user_id = $2
  #|  AND contributor

///|
pub async fn reviewer_access(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  actor_id : @domain.UserId,
) -> Bool {
  tx.query_opt(select_user_sql, params=[repository_id.0, actor_id.0]) is Some(_)
}

///|
pub async fn review_exists(
  tx : @database.DbTransaction,
  job_id : JobId,
  policy_version : @v1.Version,
  actor_id : @domain.UserId,
  decision : @v1.DeploymentDecision,
) -> Bool {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM pipeline_deployment_review
    #|WHERE job_id = $1
    #|  AND policy_version = $2
    #|  AND actor_id = $3
    #|  AND decision = $4
    #|LIMIT 1
  tx.query_opt(sql, params=[
    job_id.0,
    policy_version.0,
    actor_id.0,
    decision.to_string(),
  ])
  is Some(_)
}

///|
pub async fn record_review(
  tx : @database.DbTransaction,
  job_id : JobId,
  environment_id : @v1.ResourceId,
  policy_version : @v1.Version,
  actor_id : @domain.UserId,
  decision : @v1.DeploymentDecision,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO pipeline_deployment_review (job_id, environment_id, policy_version, actor_id, decision)
    #|VALUES ($1, $2, $3, $4, $5)
  tx.execute(sql, params=[
    job_id.0,
    environment_id.0,
    policy_version.0,
    actor_id.0,
    decision.to_string(),
  ])
}

///|
pub async fn apply_decision(
  tx : @database.DbTransaction,
  decision : @v1.DeploymentDecision,
  job_id : JobId,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_job_deployment
    #|SET state = $1
    #|WHERE job_id = $2
  tx.execute(sql, params=[decision.to_string(), job_id.0])
}

///|
fn decode_reviewers(text : String) -> Array[@domain.UserId] raise {
  @json.from_json(@json.parse(text))
}
