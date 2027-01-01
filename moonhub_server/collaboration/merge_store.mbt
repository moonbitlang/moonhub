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
pub fn current_comparison(mr : MergeRequest) -> MergeRevision raise {
  guard mr.head_sha is Some(source_sha) &&
    mr.target_sha is Some(target_sha) &&
    mr.merge_base_sha is Some(base_sha) else {
    raise @domain.BadRequest(message="Comparison unavailable.")
  }
  {
    range_activity_id: mr.range_activity_id,
    target_branch: mr.target,
    source_sha,
    target_sha,
    base_sha,
    merge_tree: mr.merge_tree_sha.unwrap_or(""),
    block_reason: @domain.public_merge_block_reason(mr.block_reason),
    review_diff_hash: mr.review_diff_hash,
    review_patch_id: mr.review_patch_id,
  }
}

///|
fn same_review_range(observed : MergeRequest, live : MergeRequest) -> Bool {
  observed.id == live.id &&
  observed.repository_id == live.repository_id &&
  observed.source == live.source &&
  observed.target == live.target &&
  observed.head_sha == live.head_sha &&
  observed.merge_base_sha == live.merge_base_sha
}

///|
pub async fn comparison_for_activity(
  pool : @database.Database,
  mr : MergeRequest,
  version~ : Int64,
) -> MergeRevision {
  let row = @store.revision(pool, mr.id, version)
  require_range(row)
}

///|
pub async fn timeline_comparisons(
  pool : @database.Database,
  mr : MergeRequest,
  versions : Array[Int64],
) -> Array[MergeRevision] {
  let ids = Set::from_array(versions.filter(id => id > 0L))
  if ids.is_empty() {
    return []
  }
  @store.activity_ranges(pool, mr.id, ids.to_array()).map(row => {
    require_range(Some(row))
  })
}

///|
pub async fn merge_range(
  pool : @database.Database,
  git_dir : String,
  mr : MergeRequest,
  base_sha : String,
  head_sha : String,
  target : String,
  target_sha? : String,
) -> MergeRevision {
  resolve_range(pool, git_dir, mr, base_sha, head_sha, target, target_sha).revision
}

///|
priv struct PreparedRange {
  revision : MergeRevision
  context : MergeRevision?
  exact : Bool
}

///|
async fn resolve_range(
  pool : @database.Database,
  git_dir : String,
  mr : MergeRequest,
  base_sha : String,
  head_sha : String,
  target : String,
  target_sha : String?,
) -> PreparedRange {
  let exact = target_sha is Some(_)
  guard !target.is_empty() &&
    @gitops.valid_commit_sha(base_sha) &&
    @gitops.valid_commit_sha(head_sha) &&
    (
      target_sha is None ||
      (target_sha is Some(tip) && @gitops.valid_commit_sha(tip))
    ) else {
    raise @domain.BadRequest(message="full comparison SHAs are required")
  }
  if @store.range_by_sha(pool, mr.id, base_sha, head_sha, target, target_sha)
    is Some(row) {
    return { revision: require_range(Some(row)), context: None, exact, }
  }
  // Don't expire deep links after a fixed number of pushes. Bound the entire
  // graph search by the same deadline as commit pagination, including SQL.
  @async.with_timeout(
    60000,
    () => {
      guard @gitops.review_ancestry(git_dir, base_sha, head_sha) is Some(graph) else {
        raise @domain.NotFound(message="pull request comparison not found")
      }
      let page_size = 32L
      for offset = 0L; ; offset = offset + page_size {
        let contexts = @store.range_contexts(
          pool,
          mr.id,
          head_sha,
          target,
          target_sha,
          offset,
          page_size,
        )
        let page = contexts.map(row => require_range(Some(row)))
        if graph.find_range(base_sha, head_sha, page) is Some(saved) {
          // The selected interval does not inherit the saved merge result.
          let revision = {
            ..saved,
            base_sha,
            source_sha: head_sha,
            merge_tree: "",
            block_reason: "",
          }
          return { revision, context: Some(saved), exact, }
        }
        if contexts.length().to_int64() < page_size {
          break
        }
      }
      raise @domain.NotFound(message="pull request comparison not found")
    },
    error=@domain.BadRequest(
      message="Comparison lookup timed out. Specify the original target SHA and retry.",
    ),
  )
}

///|
pub async fn legacy_merge_range(
  pool : @database.Database,
  mr : MergeRequest,
  version : Int64,
) -> MergeRevision {
  require_range(@store.legacy_range(pool, mr.id, version))
}

///|
pub async fn last_review_sha(
  pool : @database.Database,
  mr : MergeRequest,
  actor : @domain.CurrentUser,
) -> String? {
  @store.last_review_sha(pool, mr.id, actor.id)
}

///|
fn require_range(row : @store.Revision?) -> MergeRevision raise {
  guard row is Some(row) else {
    raise @domain.NotFound(message="pull request comparison not found")
  }
  {
    range_activity_id: row.version,
    target_branch: row.target_branch,
    source_sha: row.source_sha,
    target_sha: row.target_sha,
    base_sha: row.base_sha,
    merge_tree: row.merge_tree,
    review_diff_hash: None,
    review_patch_id: None,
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
    mr.range_activity_id,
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
  before_sha : String?
  after_sha : String?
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
  assignee~ : Int64 = 0L,
  target~ : String = "",
) -> Array[MergeRequest] {
  let offset = merge_list_offset(page, query)
  @store.list_merges(
    pool,
    scope.id,
    status,
    query,
    author,
    reviewer,
    offset,
    target~,
    assignee~,
  )
}

///|
pub type MergeStatusCounts = @store.MergeStatusCounts

///|
pub type MergeFilterUser = @store.MergeFilterUser

///|
pub type MergeFilterOptions = @store.MergeFilterOptions

///|
pub async fn merge_filter_options(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
) -> MergeFilterOptions {
  @store.merge_filter_options(pool, scope.id)
}

///|
pub async fn resolve_merge_filter_user(
  pool : @database.Database,
  name_key : String,
) -> Int64 {
  let trimmed = name_key.trim().to_owned()
  if trimmed.is_empty() {
    return 0L
  }
  @store.user_id_by_name_key(pool, trimmed).unwrap_or(-1L)
}

///|
pub async fn list_merge_requests_with_counts(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  status : String,
  page : Int64,
  query~ : String,
  author~ : Int64,
  reviewer~ : Int64,
  assignee~ : Int64 = 0L,
  target~ : String = "",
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
    target~,
    assignee~,
    recently_updated~,
  )
}

///|
fn merge_list_offset(page : Int64, query : String) -> Int64 raise {
  guard page > 0L && page <= @domain.max_page && query.length() <= 200 else {
    raise @domain.BadRequest(message="invalid merge request filter")
  }
  (page - 1L) * @domain.fixed_page_size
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
  @store.activity(pool, mr.id, (page - 1L) * 50L).map(
    MergeActivity::from_activity,
  )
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

///|
pub(all) enum ReviewSelection {
  Activity(Int64)
  Coordinates(String, String, String, String?)
}

///|
async fn ReviewSelection::prepare(
  self : ReviewSelection,
  pool : @database.Database,
  dir : String,
  mr : MergeRequest,
) -> PreparedRange {
  match self {
    Activity(version) => {
      let revision = comparison_for_activity(pool, mr, version~)
      { revision, context: Some(revision), exact: true, }
    }
    Coordinates(base, head, branch, tip) =>
      resolve_range(pool, dir, mr, base, head, branch, tip)
  }
}

///|
priv suberror RangeMoved {
  RangeMoved
}

///|
// Only the pre-write validation can request a retry. Leave the repository
// lock before recomputing membership or invoking the diff executor again.
pub async fn[A] with_range_retry(action : async () -> A) -> A {
  for attempt in 0..<2 {
    try {
      return action()
    } catch {
      RangeMoved if attempt == 0 => continue
      RangeMoved => break
      err => raise err
    }
  }
  raise @domain.StaleVersion(
    message="Comparison changed. Refresh before saving.",
  )
}

///|
async fn PreparedRange::revalidate(
  self : PreparedRange,
  pool : @database.Database,
  mr : MergeRequest,
  single_commit : Bool,
) -> Int64 {
  let r = self.revision
  if self.context is Some(saved) {
    // Membership was proved against this exact triple, not the selected
    // interval. Never substitute a different target in that proof.
    guard @store.has_context(
      pool,
      mr.id,
      saved.range_activity_id,
      saved.source_sha,
      saved.base_sha,
      saved.target_branch,
      saved.target_sha,
    ) else {
      raise RangeMoved
    }
    return saved.range_activity_id
  }
  let tip = if self.exact { Some(r.target_sha) } else { None }
  guard @store.range_by_sha(
      pool,
      mr.id,
      r.base_sha,
      r.source_sha,
      r.target_branch,
      tip,
    )
    is Some(row) else {
    raise RangeMoved
  }
  if single_commit && row.target_sha != r.target_sha {
    raise RangeMoved
  }
  row.version
}
