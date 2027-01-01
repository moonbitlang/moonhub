///|
pub(all) struct RepositoryJob {
  id : Int64
  team_id : Int64
  repo : @domain.RepoId
  requester_id : Int64
  source_url : String
  status : String
  stage_token : String
  last_error : String?
  attempt_count : Int64
  source_kind : String
  source_repository_id : Int64?
}

///|
let repository_job_select : String =
  // language = SQL
  #|SELECT
  #|  r.id,
  #|  r.namespace_id AS team_id,
  #|  n.name_key AS owner,
  #|  r.name,
  #|  j.requested_by_user_id,
  #|  j.source_url,
  #|  j.status,
  #|  j.stage_token,
  #|  j.last_error,
  #|  j.attempt_count,
  #|  j.source_kind,
  #|  j.source_repository_id
  #|FROM repository_job AS j
  #|JOIN repository AS r ON r.id = j.repository_id
  #|JOIN namespace AS n ON n.id = r.namespace_id

///|
fn decode_job(row : @pgclient.Row) -> RepositoryJob raise {
  {
    id: row.get_name("id"),
    team_id: row.get_name("team_id"),
    repo: { owner: row.get_name("owner"), name: row.get_name("name"), },
    requester_id: row.get_name("requested_by_user_id"),
    source_url: row.get_name("source_url"),
    status: row.get_name("status"),
    stage_token: row.get_name("stage_token"),
    last_error: row.get_name("last_error"),
    attempt_count: row.get_name("attempt_count"),
    source_kind: row.get_name("source_kind"),
    source_repository_id: row.get_name("source_repository_id"),
  }
}

///|
pub struct TeamRepo {
  name : String
  visibility : String
  ready : Bool
  status : String?
}

///|
fn decode_team_repo(row : @pgclient.Row) -> TeamRepo raise {
  TeamRepo::{
    name: row.get_name("name"),
    visibility: row.get_name("visibility"),
    ready: row.get_name("ready"),
    status: row.get_name("status"),
  }
}

///|
pub async fn team_repos(
  client : @database.Database,
  team_id : Int64,
) -> Array[TeamRepo] {
  let sql =
    // language = SQL
    #|SELECT
    #|  r.name,
    #|  r.visibility,
    #|  r.ready, CASE
    #|    WHEN j.status = 'running' AND j.source_url = '' THEN 'creating'
    #|    ELSE j.status
    #|  END AS status
    #|FROM repository AS r
    #|LEFT JOIN repository_job AS j ON j.repository_id = r.id
    #|WHERE r.namespace_id = $1
    #|ORDER BY r.name
  client.query_all(sql, params=[team_id]).map(decode_team_repo)
}

///|
pub async fn public_team_repos(
  client : @database.Database,
  team_id : Int64,
) -> Array[TeamRepo] {
  let sql =
    // language = SQL
    #|SELECT
    #|  r.name,
    #|  r.visibility,
    #|  r.ready, CASE
    #|    WHEN j.status = 'running' AND j.source_url = '' THEN 'creating'
    #|    ELSE j.status
    #|  END AS status
    #|FROM repository AS r
    #|LEFT JOIN repository_job AS j ON j.repository_id = r.id
    #|WHERE r.namespace_id = $1
    #|  AND r.ready = TRUE
    #|  AND r.visibility = 'public'
    #|ORDER BY r.name
  client.query_all(sql, params=[team_id]).map(decode_team_repo)
}

///|
pub async fn readable_team_repos(
  client : @database.Database,
  team_id : Int64,
  actor_id : @domain.UserId,
) -> Array[TeamRepo] {
  let sql =
    // language = SQL
    #|SELECT
    #|  r.name,
    #|  r.visibility,
    #|  r.ready, CASE
    #|    WHEN j.status = 'running' AND j.source_url = '' THEN 'creating'
    #|    ELSE j.status
    #|  END AS status
    #|FROM repository AS r
    #|JOIN collaboration_access AS access ON access.repository_id = r.id
    #|  AND access.user_id = $2
    #|LEFT JOIN repository_job AS j ON j.repository_id = r.id
    #|WHERE r.namespace_id = $1
    #|ORDER BY r.name
  client.query_all(sql, params=[team_id, actor_id.0]).map(decode_team_repo)
}

///|
pub async fn find_job(
  client : @database.Database,
  team_id : Int64,
  name : String,
) -> RepositoryJob? {
  let sql =
    // language = SQL
    $|\{repository_job_select}
    #|WHERE r.namespace_id = $1
    #|  AND r.name = $2
  client.query_opt(sql, params=[team_id, name]).map(row => decode_job(row))
}

///|
pub async fn reserve_name(
  tx : @database.DbTransaction,
  team_id : Int64,
  name : String,
  visibility : String,
) -> Identifier? {
  let sql =
    // language = SQL
    #|INSERT INTO repository (namespace_id, name, visibility, ready)
    #|VALUES ($1, $2, $3, FALSE)
    #|ON CONFLICT (namespace_id, name) DO NOTHING
    #|RETURNING id
  tx
  .query_opt(sql, params=[team_id, name, visibility])
  .map(row => Identifier::{ id: row.get_name("id"), })
}

///|
pub async fn enqueue_local(
  tx : @database.DbTransaction,
  id : Int64,
  actor_id : @domain.UserId,
  source_url : String,
  source_id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO repository_job (
    #|  repository_id,
    #|  requested_by_user_id,
    #|  source_url,
    #|  source_kind,
    #|  source_repository_id
    #|)
    #|VALUES ($1, $2, $3, 'local', $4)
  tx.execute(sql, params=[id, actor_id.0, source_url, source_id])
}

///|
pub async fn enqueue_external(
  tx : @database.DbTransaction,
  id : Int64,
  actor_id : @domain.UserId,
  source_url : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO repository_job (repository_id, requested_by_user_id, source_url, source_kind)
    #|VALUES ($1, $2, $3, 'external')
  tx.execute(sql, params=[id, actor_id.0, source_url])
}

///|
pub async fn retry_job(
  client : @database.Database,
  actor_id : @domain.UserId,
  team_id : Int64,
  name : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE repository_job
    #|SET
    #|  status = 'pending',
    #|  last_error = NULL,
    #|  requested_by_user_id = $1,
    #|  updated_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|WHERE status = 'failed'
    #|  AND repository_id IN (
    #|    SELECT id
    #|    FROM repository
    #|    WHERE namespace_id = $2
    #|      AND name = $3
    #|      AND ready = FALSE
    #|  )
  client.execute(sql, params=[actor_id.0, team_id, name])
}

///|
pub async fn discard_job(client : @database.Database, id : Int64) -> Int32 {
  let sql =
    // language = SQL
    #|DELETE FROM repository
    #|WHERE id = $1
    #|  AND ready = FALSE
    #|  AND id IN (
    #|    SELECT repository_id
    #|    FROM repository_job
    #|    WHERE status = 'failed'
    #|  )
  client.execute(sql, params=[id])
}
