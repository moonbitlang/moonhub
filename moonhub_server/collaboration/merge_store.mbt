///|
pub type MergeRequest = @store.MergeRequest

///|
pub async fn require_merge_request(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  number : Int64,
) -> MergeRequest {
  let row = @store.find_merge(pool, scope.id, number)
  guard row is Some(row) else {
    raise @domain.NotFound(message="merge request not found")
  }
  row
}

///|
pub async fn merge_revision(
  pool : @database.Database,
  mr : MergeRequest,
  version? : Int64,
) -> MergeRevision {
  let row = @store.revision(pool, mr.id, version.unwrap_or(mr.version))
  guard row is Some(row) else {
    raise @domain.NotFound(message="merge request version not found")
  }
  {
    version: row.version,
    target_branch: row.target_branch,
    source_sha: row.source_sha,
    target_sha: row.target_sha,
    base_sha: row.base_sha,
    merge_tree: row.merge_tree,
    block_reason: @domain.public_merge_block_reason(row.block_reason),
  }
}

///|
async fn merge_activity(
  tx : @database.DbTransaction,
  mr : MergeRequest,
  actor : @domain.UserId?,
  kind : String,
  body~ : String = "",
) -> Unit {
  let id : Int64 = @store.insert_activity(
    tx,
    mr.id,
    actor.map(id => id.0).unwrap_or(0L),
    kind,
    body,
    mr.version,
  )
  if !body.is_empty() && actor is Some(actor) {
    @attachments.replace_references(
      tx,
      mr.repository_id,
      actor,
      MergeComment(id),
      body,
    )
  }
}

///|
pub struct MergeActivity {
  id : Int64
  actor_id : @domain.UserId?
  actor : String
  kind : String
  body : String
  created_at : String
  version : Int64
  discussion_id : Int64?
}

///|
pub async fn list_merge_requests(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  status : String,
  page : Int64,
  query~ : String = "",
  author~ : Int64 = 0L,
  reviewer~ : Int64 = 0L,
) -> Array[MergeRequest] {
  let offset = merge_list_offset(page, query)
  @store.list_merges(pool, scope.id, status, query, author, reviewer, offset)
}

///|
pub type MergeStatusCounts = @store.MergeStatusCounts

///|
pub async fn list_merge_requests_with_counts(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  status : String,
  page : Int64,
  query~ : String,
  author~ : Int64,
  reviewer~ : Int64,
  recently_updated~ : Bool = false,
) -> (Array[MergeRequest], MergeStatusCounts) {
  let offset = merge_list_offset(page, query)
  @store.list_merges_with_counts(
    pool,
    scope.id,
    status,
    query,
    author,
    reviewer,
    offset,
    recently_updated~,
  )
}

///|
fn merge_list_offset(page : Int64, query : String) -> Int64 raise {
  guard page > 0L && page <= 100000L && query.length() <= 200 else {
    raise @domain.BadRequest(message="invalid merge request filter")
  }
  (page - 1L) * 50L
}

///|
pub struct MergeListMeta {
  approvals : Int64
  requested : Int64
  checks : String
  updated : String
}

///|
pub async fn merge_list_metadata(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  rows : Array[MergeRequest],
) -> Map[Int64, MergeListMeta] {
  if rows.is_empty() {
    return Map([])
  }
  let ids = rows.map(row => row.id)
  let result : Map[Int64, MergeListMeta] = Map([])
  for row in @store.merge_meta(pool, scope.id, ids) {
    result.set(row.id, {
      approvals: row.approvals,
      requested: row.requested,
      checks: row.checks,
      updated: row.updated_at,
    })
  }
  result
}

///|
pub async fn issue_merge_requests(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  issue : Issue,
) -> Array[MergeRequest] {
  @store.issue_merges(pool, scope.id, issue.id)
}

///|
pub async fn list_merge_activity(
  pool : @database.Database,
  mr : MergeRequest,
  page : Int64,
) -> Array[MergeActivity] {
  @store.activity(pool, mr.id, (page - 1L) * 50L).map(row => {
    id: row.id,
    actor_id: row.actor_id,
    actor: row.actor,
    kind: row.kind,
    body: if (row.kind : String) == "comment_deleted" {
      ""
    } else {
      row.body
    },
    created_at: row.created_at,
    version: row.version,
    discussion_id: row.discussion_id,
  })
}

///|
pub type CommitMerge = @store.CommitMerge

///|
pub async fn commit_pull_requests(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  shas : Array[String],
) -> Map[String, Array[CommitMerge]] {
  let result : Map[String, Array[CommitMerge]] = Map([])
  if !shas.is_empty() {
    for row in @store.commit_merges(pool, scope.id, shas) {
      match result.get(row.sha) {
        None => result[row.sha] = [row]
        Some(rows) => rows.push(row)
      }
    }
  }
  result
}
