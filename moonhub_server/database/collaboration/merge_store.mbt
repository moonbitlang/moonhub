///|
pub async fn find_merge(
  client : @database.Database,
  repository_id : @domain.RepositoryId,
  number : Int64,
) -> MergeRequest? {
  let sql =
    // language = SQL
    $|\{merge_request_select}
    #|WHERE m.repository_id = $1
    #|  AND m.number = $2
  client
  .query_opt(sql, params=[repository_id.0, number])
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
fn decode_revision(row : @pgclient.Row) -> Revision raise {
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
// Activity links prefer the retained range or legacy mapping. The live
// comparison can share the activity ID after a target-only fast-forward.
pub async fn revision(
  client : @database.Database,
  merge_id : Int64,
  version : Int64,
) -> Revision? {
  let sql =
    // language = SQL
    #|SELECT * FROM merge_range_history
    #|WHERE merge_request_id = $1 AND version = $2
    #|ORDER BY (priority IN (1,2)) DESC, priority LIMIT 1
  client.query_opt(sql, params=[merge_id, version]).map(decode_revision)
}

///|
pub async fn activity_ranges(
  client : @database.Database,
  id : Int64,
  versions : Array[Int64],
) -> Array[Revision] {
  let sql =
    // language = SQL
    #|SELECT DISTINCT ON (version) * FROM merge_range_history
    #|WHERE merge_request_id=$1 AND version=ANY($2::bigint[])
    #|ORDER BY version,(priority IN (1,2)) DESC, priority
  client.query_all(sql, params=[id, versions]).map(decode_revision)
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
  let sql =
    // language = SQL
    #|INSERT INTO merge_activity (id, merge_request_id, actor_id, kind, body, version,
    #|  head_sha, target_sha, merge_base_sha, target_branch, merge_tree_sha, block_reason)
    #|SELECT CASE WHEN $3 IN ('opened','updated','retargeted') THEN $5::bigint
    #|            ELSE nextval(pg_get_serial_sequence('merge_activity','id')) END,
    #|  m.id, NULLIF($2::bigint, 0), $3, $4, $5,
    #|  CASE WHEN $3 <> 'comment' THEN m.head_sha END,
    #|  CASE WHEN $3 <> 'comment' THEN m.target_sha END,
    #|  CASE WHEN $3 <> 'comment' THEN m.merge_base_sha END,
    #|  CASE WHEN $3 <> 'comment' THEN m.target_branch END,
    #|  CASE WHEN $3 <> 'comment' THEN m.merge_tree_sha END, m.block_reason
    #|FROM merge_request m WHERE m.id = $1
    #|RETURNING id
  tx
  .query_one(sql, params=[merge_id, actor_id, kind, body, version])
  .get_name("id")
}

///|
let merge_list_filters : String =
  // language = SQL
  #|WHERE m.repository_id = $1
  #|  AND (
  #|    $2 = ''
  #|    OR strpos(lower(m.title), lower($2)) > 0
  #|    OR strpos(lower(m.source_branch), lower($2)) > 0
  #|    OR strpos(lower(m.target_branch), lower($2)) > 0
  #|    OR m.number::text = CASE
  #|      WHEN left($2, 1) IN ('!', '#') THEN substr($2, 2)
  #|      ELSE $2
  #|    END
  #|  )
  #|  AND (CAST($3 AS BIGINT) = 0 OR m.author_id = $3)
  #|  AND (
  #|    CAST($4 AS BIGINT) = 0
  #|    OR EXISTS (
  #|      SELECT 1
  #|      FROM merge_review_request q
  #|      WHERE q.merge_request_id = m.id
  #|        AND q.user_id = $4
  #|        AND q.pending = TRUE
  #|    )
  #|  )
  #|  AND ($7 = '' OR m.target_branch = $7)
  #|  AND (CAST($8 AS BIGINT) = 0 OR m.assignee_id = $8)

///|
let merge_list_rows_sql : String =
  // language = SQL
  $|\{merge_request_select}
  $|\{merge_list_filters}
  #|  AND m.status = $5

///|
let merge_list_newest_page_sql : String =
  // language = SQL
  $|\{merge_list_rows_sql}
  #|ORDER BY m.number DESC
  #|LIMIT 51
  #|OFFSET $6

///|
pub async fn list_merges(
  client : @database.Database,
  repository_id : @domain.RepositoryId,
  status : String,
  query : String,
  author : Int64,
  reviewer : Int64,
  offset : Int64,
  target~ : String = "",
  assignee~ : Int64 = 0L,
) -> Array[MergeRequest] {
  client
  .query_all(merge_list_newest_page_sql, params=[
    repository_id.0,
    query,
    author,
    reviewer,
    status,
    offset,
    target,
    assignee,
  ])
  .map(MergeRequest::from_row)
}

///|
pub struct MergeStatusCounts {
  open_count : Int64
  merged_count : Int64
  closed_count : Int64
}

///|
let merge_last_updated : String =
  // language = SQL
  #|GREATEST(m.updated_at, (
  #|  SELECT MAX(a.created_at)
  #|  FROM merge_activity AS a
  #|  WHERE a.merge_request_id = m.id
  #|))

///|
pub async fn list_merges_with_counts(
  client : @database.Database,
  repository_id : @domain.RepositoryId,
  status : String,
  query : String,
  author : Int64,
  reviewer : Int64,
  offset : Int64,
  target~ : String = "",
  assignee~ : Int64 = 0L,
  recently_updated~ : Bool = false,
) -> (Array[MergeRequest], MergeStatusCounts) {
  // A separate statement keeps the default order indexable in reusable plans.
  let (page_sql, order_by) = if recently_updated {
    let updated_page_sql =
      // language = SQL
      #|SELECT m.*,
      $|  \{merge_last_updated} AS sort_updated_at
      #|FROM (
      $|  \{merge_list_rows_sql}
      #|) AS m
      #|ORDER BY sort_updated_at DESC, m.number DESC
      #|LIMIT 51
      #|OFFSET $6
    (updated_page_sql, "page.sort_updated_at DESC, page.number DESC")
  } else {
    (merge_list_newest_page_sql, "page.number DESC")
  }
  let sql =
    // language = SQL
    #|WITH counts AS (
    #|  SELECT
    #|    COUNT(*) FILTER (WHERE m.status = 'open') AS open_count,
    #|    COUNT(*) FILTER (WHERE m.status = 'merged') AS merged_count,
    #|    COUNT(*) FILTER (WHERE m.status = 'closed') AS closed_count
    #|  FROM merge_request AS m
    $|  \{merge_list_filters}
    #|)
    #|SELECT page.*, counts.*
    #|FROM counts
    #|LEFT JOIN (
    $|  \{page_sql}
    #|) AS page ON TRUE
    $|ORDER BY \{order_by}
  let rows = client.query_all(sql, params=[
    repository_id.0,
    query,
    author,
    reviewer,
    status,
    offset,
    target,
    assignee,
  ])
  let counts = rows[0]
  let merges = rows.filter_map(row => {
    if (row.get_name("id") : Int64?) is Some(_) {
      Some(MergeRequest::from_row(row))
    } else {
      None
    }
  })
  (
    merges,
    {
      open_count: counts.get_name("open_count"),
      merged_count: counts.get_name("merged_count"),
      closed_count: counts.get_name("closed_count"),
    },
  )
}

///|
pub struct MergeFilterUser {
  id : Int64
  name_key : String
  display_name : String
}

///|
pub struct MergeFilterOptions {
  authors : Array[MergeFilterUser]
  reviewers : Array[MergeFilterUser]
  assignees : Array[MergeFilterUser]
  targets : Array[String]
}

///|
fn decode_filter_user(row : @pgclient.Row) -> MergeFilterUser raise {
  {
    id: row.get_name("id"),
    name_key: row.get_name("name_key"),
    display_name: row.get_name("display_name"),
  }
}

///|
pub async fn merge_filter_options(
  client : @database.Database,
  repository_id : @domain.RepositoryId,
) -> MergeFilterOptions {
  let authors_sql =
    // language = SQL
    #|SELECT DISTINCT u.id, u.name_key, u.display_name
    #|FROM merge_request AS m
    #|JOIN "user" AS u ON u.id = m.author_id
    #|WHERE m.repository_id = $1
    #|ORDER BY u.name_key
  let reviewers_sql =
    // language = SQL
    #|SELECT DISTINCT u.id, u.name_key, u.display_name
    #|FROM merge_review_request AS q
    #|JOIN merge_request AS m ON m.id = q.merge_request_id
    #|JOIN "user" AS u ON u.id = q.user_id
    #|WHERE m.repository_id = $1
    #|  AND q.pending = TRUE
    #|ORDER BY u.name_key
  let assignees_sql =
    // language = SQL
    #|SELECT DISTINCT u.id, u.name_key, u.display_name
    #|FROM merge_request AS m
    #|JOIN "user" AS u ON u.id = m.assignee_id
    #|WHERE m.repository_id = $1
    #|ORDER BY u.name_key
  let targets_sql =
    // language = SQL
    #|SELECT DISTINCT target_branch
    #|FROM merge_request
    #|WHERE repository_id = $1
    #|ORDER BY target_branch
  let authors = client
    .query_all(authors_sql, params=[repository_id.0])
    .map(decode_filter_user)
  let reviewers = client
    .query_all(reviewers_sql, params=[repository_id.0])
    .map(decode_filter_user)
  let assignees = client
    .query_all(assignees_sql, params=[repository_id.0])
    .map(decode_filter_user)
  let targets = client
    .query_all(targets_sql, params=[repository_id.0])
    .map(row => (row.get_name("target_branch") : String))
  { authors, reviewers, assignees, targets, }
}

///|
pub async fn user_id_by_name_key(
  client : @database.Database,
  name_key : String,
) -> Int64? {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM "user"
    #|WHERE lower(name_key) = lower($1)
    #|LIMIT 1
  client
  .query_opt(sql, params=[name_key])
  .map(row => (row.get_name("id") : Int64))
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
fn decode_meta(row : @pgclient.Row) -> Meta raise {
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
  client : @database.Database,
  repository_id : @domain.RepositoryId,
  values : Array[Int64],
) -> Array[Meta] {
  let sql =
    // language = SQL
    #|SELECT
    #|  m.id,
    $|  \{merge_last_updated} AS updated_at,
    #|  (
    #|    SELECT COUNT(*)
    #|    FROM merge_effective_review v
    #|    WHERE v.repository_id = m.repository_id
    #|      AND v.merge_request_id = m.id
    #|      AND v.decision = 'approved'
    #|  ) AS approvals,
    #|  (
    #|    SELECT COUNT(*)
    #|    FROM merge_review_request q
    #|    JOIN collaboration_access a ON a.repository_id = m.repository_id
    #|      AND a.user_id = q.user_id
    #|      AND a.contributor
    #|    WHERE q.merge_request_id = m.id
    #|      AND q.pending = TRUE
    #|  ) AS requested, coalesce(results.checks,'') AS checks
    #|FROM merge_request m
    #|LEFT JOIN (
    #|  SELECT c.merge_request_id, CASE
    #|    WHEN bool_or(c.state = 'error' OR c.conclusion IN ('failure','timed_out','lost','cancelled')) THEN 'failure'
    #|    WHEN bool_or(c.state <> 'completed') THEN 'pending'
    #|    ELSE 'success'
    #|  END AS checks
    #|  FROM merge_check_result c
    #|  JOIN merge_request live ON live.id=c.merge_request_id
    #|  WHERE live.repository_id=$1 AND c.merge_request_id=ANY($2::bigint[])
    $|    AND \{live_merge_check_coords_sql("c", "live")}
    #|    AND (c.candidate_sha IS NULL OR c.candidate_sha =
    #|         CASE WHEN c.head_run_id IS NULL THEN live.test_merge_sha ELSE live.head_sha END)
    #|  GROUP BY c.merge_request_id
    #|) results ON results.merge_request_id=m.id
    #|WHERE m.repository_id = $1
    #|  AND m.id = ANY($2::bigint[])
  client.query_all(sql, params=[repository_id.0, values]).map(decode_meta)
}

///|
pub async fn issue_merges(
  client : @database.Database,
  repository_id : @domain.RepositoryId,
  issue_id : @ids.IssueId,
) -> Array[MergeRequest] {
  let sql =
    // language = SQL
    $|\{merge_request_select}
    #|WHERE m.repository_id = $1
    #|  AND m.issue_id = $2
    #|ORDER BY m.number DESC
    #|LIMIT 50
  client
  .query_all(sql, params=[repository_id.0, issue_id.0])
  .map(MergeRequest::from_row)
}

///|
pub async fn activity(
  client : @database.Database,
  merge_id : Int64,
  offset : Int64,
) -> Array[Activity] {
  let sql =
    // language = SQL
    #|SELECT a.*, COALESCE(u.display_name, 'Moonhub') AS actor
    #|FROM merge_activity AS a
    #|LEFT JOIN "user" AS u ON u.id = a.actor_id
    #|WHERE a.merge_request_id = $1
    #|ORDER BY a.id DESC
    #|LIMIT 51
    #|OFFSET $2
  client.query_all(sql, params=[merge_id, offset]).map(decode_activity)
}

///|
let merge_actor_join : String =
  // language = SQL
  #|LEFT JOIN "user" merger ON merger.id = m.merged_by_user_id

///|
fn decode_merge_actor(row : @pgclient.Row) -> @domain.UserSummary? raise {
  guard (row.get_name("status") : String) == "merged" &&
    (row.get_name("merger_id") : Int64?) is Some(id) else {
    return None
  }
  Some({
    id: @ids.Id::new(id),
    name_key: row.get_name("merger_key"),
    display_name: row.get_name("merger_name"),
  })
}

///|
pub struct CommitMerge {
  sha : String
  number : Int64
  merged_by : @domain.UserSummary?
}

///|
pub async fn commit_merges(
  client : @database.Database,
  repository_id : @domain.RepositoryId,
  shas : Array[String],
) -> Array[CommitMerge] {
  let sql =
    // language = SQL
    #|SELECT matches.sha, m.number, m.id, m.status, m.merged_sha,
    #|  merger.id AS merger_id, merger.name_key AS merger_key, merger.display_name AS merger_name
    #|FROM (
    #|  SELECT m.id, m.merged_sha AS sha
    #|  FROM merge_request m
    #|  WHERE m.repository_id = $1
    #|    AND m.merged_sha = ANY($2::text[])
    #|  UNION
    #|  SELECT m.id, m.head_sha AS sha
    #|  FROM merge_request m
    #|  WHERE m.head_sha = ANY($3::text[])
    #|    AND m.repository_id = $4
    #|) AS matches
    #|JOIN merge_request m ON m.id = matches.id
    $|\{merge_actor_join}
    #|ORDER BY m.number DESC
  client
  .query_all(sql, params=[repository_id.0, shas, shas, repository_id.0])
  .map(row => {
    let sha : String = row.get_name("sha")
    {
      sha,
      number: row.get_name("number"),
      merged_by: if (row.get_name("merged_sha") : String?) == Some(sha) {
        decode_merge_actor(row)
      } else {
        None
      },
    }
  })
}

///|
pub(all) struct MergeRequest {
  id : Int64
  repository_id : @domain.RepositoryId
  number : Int64
  author_id : @domain.UserId
  author : String
  author_name_key : String
  assignee_id : @domain.UserId?
  assignee : String
  assignee_name_key : String
  title : String
  description : String
  created_at : String
  source : String
  target : String
  source_repository_id : @domain.RepositoryId?
  source_repository_owner : String
  source_repository_name : String
  draft : Bool
  status : String
  range_activity_id : Int64
  merge_tree_sha : String?
  review_diff_hash : String?
  review_patch_id : String?
  block_reason : String
  head_sha : String?
  target_sha : String?
  merge_base_sha : String?
  test_merge_sha : String?
  merged_sha : String
  merged_by : @domain.UserSummary?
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
  // language = SQL
  #|SELECT
  #|  m.*,
  #|  merger.id AS merger_id, merger.name_key AS merger_key, merger.display_name AS merger_name,
  #|  u.display_name AS author,
  #|  u.name_key AS author_name_key,
  #|  COALESCE(assignee.display_name, '') AS assignee,
  #|  COALESCE(assignee.name_key, '') AS assignee_name_key,
  #|  COALESCE(sn.name_key, '') AS source_repository_owner,
  #|  COALESCE(sr.name, '') AS source_repository_name,
  #|  COALESCE(m.merged_sha, '') AS merged_commit,
  #|  COALESCE(j.status, '') AS job_status,
  #|  COALESCE(j.last_error, '') AS job_error,
  #|  COALESCE(
  #|    (
  #|      SELECT number
  #|      FROM issue
  #|      WHERE id = m.issue_id
  #|    ),
  #|    0
  #|  ) AS issue_number
  #|FROM merge_request AS m
  #|JOIN "user" AS u ON u.id = m.author_id
  #|LEFT JOIN "user" AS assignee ON assignee.id = m.assignee_id
  #|LEFT JOIN repository AS sr ON sr.id = m.source_repository_id
  #|LEFT JOIN namespace AS sn ON sn.id = sr.namespace_id
  #|LEFT JOIN merge_job AS j ON j.merge_request_id = m.id
  $|\{merge_actor_join}

///|
fn MergeRequest::from_row(row : @pgclient.Row) -> MergeRequest raise {
  {
    id: row.get_name("id"),
    repository_id: @ids.Id::new(row.get_name("repository_id")),
    number: row.get_name("number"),
    author_id: @ids.Id::new(row.get_name("author_id")),
    author: row.get_name("author"),
    author_name_key: row.get_name("author_name_key"),
    assignee_id: (row.get_name("assignee_id") : Int64?).map(@ids.Id::new),
    assignee: row.get_name("assignee"),
    assignee_name_key: row.get_name("assignee_name_key"),
    title: row.get_name("title"),
    description: row.get_name("description"),
    created_at: row.get_name("created_at"),
    source: row.get_name("source_branch"),
    target: row.get_name("target_branch"),
    source_repository_id: (row.get_name("source_repository_id") : Int64?).map(
      @ids.Id::new,
    ),
    source_repository_owner: row.get_name("source_repository_owner"),
    source_repository_name: row.get_name("source_repository_name"),
    draft: row.get_name("draft"),
    status: row.get_name("status"),
    range_activity_id: row.get_name("range_activity_id"),
    merge_tree_sha: row.get_name("merge_tree_sha"),
    review_diff_hash: row.get_name("review_diff_hash"),
    review_patch_id: row.get_name("review_patch_id"),
    block_reason: row.get_name("block_reason"),
    head_sha: row.get_name("head_sha"),
    target_sha: row.get_name("target_sha"),
    merge_base_sha: row.get_name("merge_base_sha"),
    test_merge_sha: row.get_name("test_merge_sha"),
    merged_sha: row.get_name("merged_commit"),
    merged_by: decode_merge_actor(row),
    job_status: row.get_name("job_status"),
    job_error: row.get_name("job_error"),
    issue_number: row.get_name("issue_number"),
    edit_version: @ids.Version::new(row.get_name("edit_version")),
    check_generation: row.get_name("check_generation"),
    comparison_requested: row.get_name("comparison_requested"),
    comparison_processed: row.get_name("comparison_processed"),
    comparison_state: row.get_name("comparison_state"),
  }
}

///|
pub async fn range_by_sha(
  client : @database.Database,
  merge_id : Int64,
  base : String,
  head : String,
  branch : String,
  tip : String?,
) -> Revision? {
  let sql =
    // language = SQL
    #|SELECT r.version, r.target_branch, r.source_sha, r.target_sha, $2::text AS base_sha,
    #|  CASE WHEN r.base_sha = $2 THEN r.merge_tree ELSE '' END AS merge_tree, r.block_reason
    #|FROM merge_range_history r
    #|WHERE r.merge_request_id = $1 AND r.source_sha = $3 AND r.target_branch = $4
    #|  AND ($5::text IS NULL OR r.target_sha = $5)
    #|  AND (r.base_sha = $2 OR EXISTS (
    #|    SELECT FROM merge_range_history h WHERE h.merge_request_id = $1
    #|      AND $2 IN (h.source_sha,h.target_sha,h.base_sha)))
    #|ORDER BY (r.base_sha = $2) DESC, r.priority, r.version DESC LIMIT 1
  client
  .query_opt(sql, params=[merge_id, base, head, branch, tip])
  .map(decode_revision)
}

///|
// The exact-range lookup handles recorded endpoints. Only probe Git against
// bounded, distinct comparisons from this PR and its original target.
pub async fn range_contexts(
  client : @database.Database,
  merge_id : Int64,
  head : String,
  branch : String,
  tip : String?,
  offset : Int64,
  limit : Int64,
) -> Array[Revision] {
  let sql =
    // language = SQL
    #|SELECT * FROM (
    #|  SELECT DISTINCT ON (source_sha, target_sha) *
    #|  FROM merge_range_history
    #|  WHERE merge_request_id=$1 AND target_branch=$3
    #|    AND ($4::text IS NULL OR target_sha=$4)
    #|  ORDER BY source_sha, target_sha, priority, version DESC
    #|) AS ranges
    #|ORDER BY (source_sha=$2) DESC, priority, version DESC, source_sha, target_sha LIMIT $6 OFFSET $5
  client
  .query_all(sql, params=[merge_id, head, branch, tip, offset, limit])
  .map(decode_revision)
}

///|
pub async fn legacy_range(
  client : @database.Database,
  merge_id : Int64,
  number : Int64,
) -> Revision? {
  let sql =
    // language = SQL
    #|SELECT * FROM merge_legacy_range WHERE merge_request_id = $1 AND version = $2
  client.query_opt(sql, params=[merge_id, number]).map(decode_revision)
}

///|
pub async fn last_review_sha(
  client : @database.Database,
  merge_id : Int64,
  user : @domain.UserId,
) -> String? {
  let sql =
    // language = SQL
    #|SELECT commit_sha FROM merge_review
    #|WHERE merge_request_id = $1 AND user_id = $2
    #| AND decision IN ('approved','changes_requested','commented')
    #|ORDER BY id DESC LIMIT 1
  client
  .query_opt(sql, params=[merge_id, user.0])
  .map(row => row.get_name("commit_sha"))
}

///|
pub async fn has_context(
  client : @database.Database,
  id : Int64,
  version : Int64,
  source : String,
  base : String,
  branch : String,
  tip : String,
) -> Bool {
  let sql =
    // language = SQL
    #|SELECT 1 FROM merge_range_history WHERE merge_request_id=$1 AND version=$2
    #| AND source_sha=$3 AND base_sha=$4 AND target_branch=$5 AND target_sha=$6 LIMIT 1
  client.query_opt(sql, params=[id, version, source, base, branch, tip])
  is Some(_)
}
