///|
#derive(ToJson, FromJson)
pub struct DeploymentSnapshot {
  id : Int64
  name : String
  variables : Map[String, String]
}

///|
pub struct EncodedDeploymentSnapshot {
  priv data : String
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
pub async fn historical_deployment_snapshot(
  tx : @database.DbTransaction,
  source : RunId,
) -> EncodedDeploymentSnapshot? {
  tx
  .query_opt(
    "SELECT data_json FROM pipeline_run_deployment_snapshot WHERE run_id=?",
    params=[source],
  )
  .map(row => EncodedDeploymentSnapshot::{ data: row.get_name("data_json"), })
}

///|
pub async fn deployment_environments(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
) -> Array[DeploymentSnapshot] {
  let environments = []
  for
    row in tx.query_all(
      "SELECT id,name FROM repository_deployment_environment WHERE repository_id=? ORDER BY id",
      params=[repository_id],
    ) {
    let id : Int64 = row.get_name("id")
    let name : String = row.get_name("name")
    let variables : Map[String, String] = Map([])
    for
      value in tx.query_all(
        "SELECT name,value FROM deployment_environment_variable WHERE environment_id=?",
        params=[id],
      ) {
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
  ignore(
    tx.execute(
      "INSERT INTO pipeline_run_deployment_snapshot(run_id,data_json) VALUES(?,?)",
      params=[run_id, snapshot.data],
    ),
  )
}

///|
pub async fn job_environment_id(
  tx : @database.DbTransaction,
  job_id : JobId,
) -> @v1.ResourceId? {
  tx
  .query_opt("SELECT * FROM pipeline_job_deployment WHERE job_id=?", params=[
    job_id,
  ])
  .map(row => row.get_name("environment_id"))
}

///|
pub async fn deployment_snapshot(
  tx : @database.DbTransaction,
  run_id : RunId,
) -> Map[String, DeploymentSnapshot] {
  let row = tx.query_one(
    "SELECT data_json FROM pipeline_run_deployment_snapshot WHERE run_id=?",
    params=[run_id],
  )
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
  tx.execute(
    "INSERT INTO pipeline_job_deployment(job_id,environment_id,name,url,policy_version,state,variables_json) VALUES(?,?,?,?,0,'pending',?)",
    params=[
      job_id,
      environment_id,
      name,
      url,
      ToJson::to_json(variables).stringify(),
    ],
  )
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
  tx
  .query_opt(
    "SELECT version,reviewers_json FROM repository_deployment_environment WHERE id=? AND repository_id=?",
    params=[environment_id, repository_id],
  )
  .map(row => {
    version: row.get_name("version"),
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
  tx.execute(
    "UPDATE pipeline_job_deployment SET policy_version=?,state=? WHERE job_id=? AND policy_version<>?",
    params=[version, state.to_string(), job_id, version],
  )
}

///|
pub async fn deployment_state(
  tx : @database.DbTransaction,
  job_id : JobId,
) -> @v1.DeploymentState {
  let row = tx.query_one(
    "SELECT state FROM pipeline_job_deployment WHERE job_id=?",
    params=[job_id],
  )
  @v1.DeploymentState::parse(row.get_name("state"))
}

///|
pub async fn deployment_admitted(
  tx : @database.DbTransaction,
  job_id : JobId,
) -> Bool {
  tx.query_opt(
    "SELECT job_id FROM pipeline_deployment_admission WHERE job_id=?",
    params=[job_id],
  )
  is Some(_)
}

///|
pub async fn reset_deployment(
  tx : @database.DbTransaction,
  job_id : JobId,
) -> Int32 {
  tx.execute(
    "UPDATE pipeline_job_deployment SET state='pending' WHERE job_id=? AND state='approved'",
    params=[job_id],
  )
}

///|
pub async fn deployment_variables(
  tx : @database.DbTransaction,
  job_id : JobId,
) -> Map[String, String]? {
  tx
  .query_opt(
    "SELECT variables_json FROM pipeline_job_deployment WHERE job_id=?",
    params=[job_id],
  )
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
  client : @database.DbClient,
  repository_id : @domain.RepositoryId,
  actor_id : @domain.UserId,
  run_id : RunId,
) -> Array[DeploymentGate] {
  client
  .query_all(
    "SELECT d.*,j.id AS current_job_id,j.job_key,e.reviewers_json,e.version AS current_version,j.status AS job_status,EXISTS (SELECT 1 FROM \"user\" u JOIN repository repo ON repo.id=? LEFT JOIN team_member tm ON tm.team_id=repo.team_id AND tm.user_id=u.id WHERE u.id=? AND u.status='active' AND (u.is_site_admin=1 OR tm.role IN ('owner','admin','member'))) AS reviewer_access FROM pipeline_job j LEFT JOIN pipeline_job_reuse reuse ON reuse.job_id=j.id JOIN pipeline_job_deployment d ON d.job_id=COALESCE(reuse.source_job_id,j.id) LEFT JOIN repository_deployment_environment e ON e.id=d.environment_id WHERE j.run_id=? ORDER BY j.ordinal",
    params=[repository_id, actor_id, run_id],
  )
  .map(row => {
    job_id: row.get_name("job_id"),
    current_job_id: row.get_name("current_job_id"),
    job_key: row.get_name("job_key"),
    environment_id: row.get_name("environment_id"),
    name: row.get_name("name"),
    url: row.get_name("url"),
    policy_version: row.get_name("policy_version"),
    state: @v1.DeploymentState::parse(row.get_name("state")),
    job_status: JobState::parse(row.get_name("job_status")),
    reviewer_access: row.get_name("reviewer_access"),
    current_version: row.get_name("current_version"),
    reviewers: decode_reviewers(
      (row.get_name("reviewers_json") : String?).unwrap_or("[]"),
    ),
  })
}

///|
pub async fn deployment_reviews(
  client : @database.DbClient,
  job_id : JobId,
) -> Array[@v1.DeploymentReview] {
  client
  .query_all(
    "SELECT actor_id,decision,policy_version,created_at FROM pipeline_deployment_review WHERE job_id=? ORDER BY id",
    params=[job_id],
  )
  .map(row => {
    actor_id: Nullable(row.get_name("actor_id")),
    decision: @v1.ReviewOutcome::parse(row.get_name("decision")),
    policy_version: row.get_name("policy_version"),
    created_at: row.get_name("created_at"),
  })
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
  tx
  .query_opt(
    "SELECT d.*,e.reviewers_json,e.version AS current_version,j.status FROM pipeline_job_deployment d JOIN pipeline_job j ON j.id=d.job_id JOIN repository_deployment_environment e ON e.id=d.environment_id WHERE d.job_id=? AND j.run_id=? AND e.repository_id=?",
    params=[job_id, run_id, repository_id],
  )
  .map(row => {
    environment_id: row.get_name("environment_id"),
    policy_version: row.get_name("policy_version"),
    current_version: row.get_name("current_version"),
    reviewers: decode_reviewers((row.get_name("reviewers_json") : String)),
    state: @v1.DeploymentState::parse(row.get_name("state")),
    status: JobState::parse(row.get_name("status")),
  })
}

///|
pub async fn reviewer_access(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  actor_id : @domain.UserId,
) -> Bool {
  tx.query_opt(
    "SELECT u.id FROM \"user\" u JOIN repository r ON r.id=? LEFT JOIN team_member tm ON tm.team_id=r.team_id AND tm.user_id=u.id WHERE u.id=? AND u.status='active' AND (u.is_site_admin=1 OR tm.role IN ('owner','admin','member'))",
    params=[repository_id, actor_id],
  )
  is Some(_)
}

///|
pub async fn review_exists(
  tx : @database.DbTransaction,
  job_id : JobId,
  policy_version : @v1.Version,
  actor_id : @domain.UserId,
  decision : @v1.DeploymentDecision,
) -> Bool {
  tx.query_opt(
    "SELECT id FROM pipeline_deployment_review WHERE job_id=? AND policy_version=? AND actor_id=? AND decision=? LIMIT 1",
    params=[job_id, policy_version, actor_id, decision.to_string()],
  )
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
  tx.execute(
    "INSERT INTO pipeline_deployment_review(job_id,environment_id,policy_version,actor_id,decision) VALUES(?,?,?,?,?)",
    params=[
      job_id,
      environment_id,
      policy_version,
      actor_id,
      decision.to_string(),
    ],
  )
}

///|
pub async fn apply_decision(
  tx : @database.DbTransaction,
  decision : @v1.DeploymentDecision,
  job_id : JobId,
) -> Int32 {
  tx.execute("UPDATE pipeline_job_deployment SET state=? WHERE job_id=?", params=[
    decision.to_string(),
    job_id,
  ])
}

///|
fn decode_reviewers(text : String) -> Array[@domain.UserId] raise {
  @json.from_json(@json.parse(text))
}
