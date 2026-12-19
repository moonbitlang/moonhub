///|
pub async fn find_merge(
  client : @database.DbClient,
  repository_id : @domain.RepositoryId,
  number : Int64,
) -> MergeRequest? {
  client
  .query_opt(
    "\{merge_request_select} WHERE m.repository_id = ? AND m.number = ?",
    params=[repository_id, number],
  )
  .map(MergeRequest::from_row)
}

///|
pub struct Revision {
  version : Int64
  target_branch : String
  source_sha : String
  target_sha : String
  base_sha : String
  merge_tree : String
  block_reason : String
}

///|
fn decode_revision(row : @database.DbRow) -> Revision raise {
  {
    version: row.get_name("version"),
    target_branch: row.get_name("target_branch"),
    source_sha: row.get_name("source_sha"),
    target_sha: row.get_name("target_sha"),
    base_sha: row.get_name("base_sha"),
    merge_tree: row.get_name("merge_tree"),
    block_reason: row.get_name("block_reason"),
  }
}

///|
pub async fn revision(
  client : @database.DbClient,
  merge_id : Int64,
  version : Int64,
) -> Revision? {
  client
  .query_opt(
    "SELECT * FROM merge_revision WHERE merge_request_id = ? AND version = ?",
    params=[merge_id, version],
  )
  .map(decode_revision)
}

///|
pub async fn insert_activity(
  tx : @database.DbTransaction,
  merge_id : Int64,
  actor_id : Int64,
  kind : String,
  body : String,
  version : Int64,
) -> Int64 {
  tx
  .query_one(
    "INSERT INTO merge_activity (merge_request_id, actor_id, kind, body, version) VALUES (?, NULLIF(CAST(? AS BIGINT), 0), ?, ?, ?) RETURNING id",
    params=[merge_id, actor_id, kind, body, version],
  )
  .get_name("id")
}

///|
pub async fn list_merges(
  client : @database.DbClient,
  repository_id : @domain.RepositoryId,
  status : String,
  query : String,
  author : Int64,
  reviewer : Int64,
  offset : Int64,
) -> Array[MergeRequest] {
  client
  .query_all(
    "\{merge_request_select} WHERE m.repository_id = ? AND m.status = ? AND instr(lower(m.title), lower(?)) > 0 AND (CAST(? AS BIGINT) = 0 OR m.author_id = ?) AND (CAST(? AS BIGINT) = 0 OR EXISTS (SELECT 1 FROM merge_review_request q WHERE q.merge_request_id = m.id AND q.user_id = ? AND q.pending = 1)) ORDER BY m.number DESC LIMIT 51 OFFSET ?",
    params=[
      repository_id, status, query, author, author, reviewer, reviewer, offset,
    ],
  )
  .map(MergeRequest::from_row)
}

///|
pub struct Meta {
  id : Int64
  updated_at : String
  approvals : Int64
  requested : Int64
  checks : String
}

///|
fn decode_meta(row : @database.DbRow) -> Meta raise {
  {
    id: row.get_name("id"),
    updated_at: row.get_name("updated_at"),
    approvals: row.get_name("approvals"),
    requested: row.get_name("requested"),
    checks: row.get_name("checks"),
  }
}

///|
pub async fn merge_meta(
  client : @database.DbClient,
  repository_id : @domain.RepositoryId,
  values : Array[Int64],
) -> Array[Meta] {
  let ids = values.map(id => id.to_string()).join(",")
  client
  .query_all(
    "SELECT m.id, m.updated_at, (SELECT COUNT(*) FROM merge_review v JOIN collaboration_access a ON a.repository_id = m.repository_id AND a.user_id = v.user_id AND a.contributor = 1 WHERE v.merge_request_id = m.id AND v.version = m.current_version AND (v.user_id <> m.author_id OR EXISTS (SELECT 1 FROM branch_rule b WHERE b.repository_id = m.repository_id AND b.branch = m.target_branch AND b.allow_self_approval = 1)) AND v.decision = 'approved') AS approvals, (SELECT COUNT(*) FROM merge_review_request q JOIN collaboration_access a ON a.repository_id = m.repository_id AND a.user_id = q.user_id AND a.contributor = 1 WHERE q.merge_request_id = m.id AND q.pending = 1) AS requested, CASE WHEN EXISTS (SELECT 1 FROM merge_check c WHERE c.merge_request_id = m.id AND c.version = m.current_version AND c.generation = m.check_generation AND (c.state = 'error' OR c.conclusion IN ('failure','timed_out','lost','cancelled'))) THEN 'failure' WHEN EXISTS (SELECT 1 FROM merge_check c WHERE c.merge_request_id = m.id AND c.version = m.current_version AND c.generation = m.check_generation AND c.state <> 'completed') THEN 'pending' WHEN EXISTS (SELECT 1 FROM merge_check c WHERE c.merge_request_id = m.id AND c.version = m.current_version AND c.generation = m.check_generation) THEN 'success' ELSE '' END AS checks FROM merge_request m WHERE m.repository_id = ? AND m.id IN (\{ids})",
    params=[repository_id],
  )
  .map(decode_meta)
}

///|
pub async fn issue_merges(
  client : @database.DbClient,
  repository_id : @domain.RepositoryId,
  issue_id : @ids.IssueId,
) -> Array[MergeRequest] {
  client
  .query_all(
    "\{merge_request_select} WHERE m.repository_id = ? AND m.issue_id = ? ORDER BY m.number DESC LIMIT 50",
    params=[repository_id, issue_id],
  )
  .map(MergeRequest::from_row)
}

///|
pub async fn activity(
  client : @database.DbClient,
  merge_id : Int64,
  offset : Int64,
) -> Array[Activity] {
  client
  .query_all(
    "SELECT a.*, COALESCE(u.display_name, 'Moonhub') AS actor FROM merge_activity AS a LEFT JOIN \"user\" AS u ON u.id = a.actor_id WHERE a.merge_request_id = ? ORDER BY a.id DESC LIMIT 51 OFFSET ?",
    params=[merge_id, offset],
  )
  .map(decode_activity)
}

///|
pub struct Number {
  number : Int64
}

///|
fn decode_number(row : @database.DbRow) -> Number raise {
  { number: row.get_name("number"), }
}

///|
pub async fn commit_merges(
  client : @database.DbClient,
  repository_id : @domain.RepositoryId,
  sha : String,
) -> Array[Number] {
  client
  .query_all(commit_pull_requests_sql, params=[
    repository_id, sha, sha, repository_id,
  ])
  .map(decode_number)
}

///|
pub(all) struct MergeRequest {
  id : Int64
  repository_id : @domain.RepositoryId
  number : Int64
  author_id : @domain.UserId
  author : String
  title : String
  description : String
  created_at : String
  source : String
  target : String
  draft : Bool
  status : String
  version : Int64
  merged_sha : String
  job_status : String
  job_error : String
  issue_number : Int64
  edit_version : @ids.MergeEditVersion
  check_generation : Int64
  comparison_requested : Int64
  comparison_processed : Int64
  comparison_state : String
}

///|
let merge_request_select : String =
  #|SELECT m.*, u.display_name AS author,
  #|  COALESCE(m.merged_sha, '') AS merged_commit,
  #|  COALESCE(j.status, '') AS job_status, COALESCE(j.last_error, '') AS job_error,
  #|  COALESCE((SELECT number FROM issue WHERE id = m.issue_id), 0) AS issue_number
  #|FROM merge_request AS m JOIN "user" AS u ON u.id = m.author_id
  #|LEFT JOIN merge_job AS j ON j.merge_request_id = m.id

///|
fn MergeRequest::from_row(row : @database.DbRow) -> MergeRequest raise {
  {
    id: row.get_name("id"),
    repository_id: row.get_name("repository_id"),
    number: row.get_name("number"),
    author_id: row.get_name("author_id"),
    author: row.get_name("author"),
    title: row.get_name("title"),
    description: row.get_name("description"),
    created_at: row.get_name("created_at"),
    source: row.get_name("source_branch"),
    target: row.get_name("target_branch"),
    draft: row.get_name("draft"),
    status: row.get_name("status"),
    version: row.get_name("current_version"),
    merged_sha: row.get_name("merged_commit"),
    job_status: row.get_name("job_status"),
    job_error: row.get_name("job_error"),
    issue_number: row.get_name("issue_number"),
    edit_version: row.get_name("edit_version"),
    check_generation: row.get_name("check_generation"),
    comparison_requested: row.get_name("comparison_requested"),
    comparison_processed: row.get_name("comparison_processed"),
    comparison_state: row.get_name("comparison_state"),
  }
}

///|
// Sort only the matching numbers after combining both sets of candidates.
let commit_pull_requests_sql =
  #|SELECT number FROM (
  #|  SELECT m.number FROM merge_request m
  #|  WHERE m.repository_id = ? AND m.merged_sha = ?
  #|  UNION
  #|  SELECT m.number FROM merge_revision r
  #|  JOIN merge_request m ON m.id = r.merge_request_id AND m.current_version = r.version
  #|  WHERE r.source_sha = ? AND m.repository_id = ?
  #|) AS matches ORDER BY number DESC
