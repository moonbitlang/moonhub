///|
#derive(ToJson)
pub(all) struct FileProgress {
  viewed : Bool
  discussions : Int64
}

///|
// Personal progress is deliberately read-authorized. The file is resolved from
// an authorized immutable comparison before this service receives its identity.
pub async fn set_merge_file_viewed(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  actor : @domain.CurrentUser,
  mr : MergeRequest,
  file : @gitops.DiffFile,
  viewed : Bool,
) -> Unit {
  require_discussion_access(pool, scope, actor, mr, false)
  pool.with_client(client => {
    if viewed {
      ignore(@store.view_file(client, actor.id, mr.id, file.id))
    } else {
      ignore(@store.unview_file(client, actor.id, mr.id, file.id))
    }
  })
}

///|
pub async fn merge_file_progress(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  actor : @domain.CurrentUser,
  mr : MergeRequest,
  manifest : @gitops.DiffManifest,
) -> Map[String, FileProgress] {
  require_discussion_access(pool, scope, actor, mr, false)
  if manifest.files.is_empty() {
    return {}
  }
  pool.with_client(client => {
    let viewed = @store.viewed(
      client,
      actor.id,
      mr.id,
      manifest.files.map(file => file.id),
    ).map(row => (row.file_id : String))
    let counts = @store.anchor_counts(
      client,
      mr.id,
      manifest.base_sha,
      manifest.head_sha,
    )
    let progress : Map[String, FileProgress] = Map([])
    for file in manifest.files {
      let count = if file.path_error is Some(_) {
        0L
      } else {
        counts
        .iter()
        .find_first(row => {
          (row.old_path : String) == file.old_path &&
          (row.new_path : String) == file.new_path
        })
        .map(row => (row.n : Int64))
        .unwrap_or(0L)
      }
      progress[file.id] = {
        viewed: viewed.contains(file.id),
        discussions: count,
      }
    }
    progress
  })
}

///|
// A file-specific cursor avoids the global overview's fifty-thread limit.
// Replies have an independent cursor and are never truncated by thread paging.
pub async fn merge_file_discussions(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  actor : @domain.CurrentUser,
  mr : MergeRequest,
  manifest : @gitops.DiffManifest,
  file : @gitops.DiffFile,
  after~ : Int64 = 0L,
) -> Array[MergeDiscussion] {
  require_discussion_access(pool, scope, actor, mr, false)
  if file.path_error is Some(_) {
    return []
  }
  let ids = pool.with_client(client => {
    @store.discussions_for_file(
      client,
      mr.id,
      after,
      manifest.base_sha,
      manifest.head_sha,
      file.old_path,
      file.new_path,
    ).map(row => (row.id : Int64))
  })
  [
    for id in ids => merge_discussion(pool, scope, actor, mr, id)
  ]
}

///|
pub async fn merge_discussion_replies_after(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  actor : @domain.CurrentUser,
  mr : MergeRequest,
  discussion : Int64,
  after : Int64,
) -> Array[MergeActivity] {
  ignore(merge_discussion(pool, scope, actor, mr, discussion))
  pool.with_client(client => {
    @store.file_comments(client, discussion, after).map(
      MergeActivity::from_activity,
    )
  })
}

///|
pub async fn set_merge_file_viewed_from_comparison(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  actor : @domain.CurrentUser,
  mr : MergeRequest,
  git_dir : String,
  executor : @gitops.DiffExecutor,
  version : Int64,
  commit : String?,
  page : Int32,
  file_id : String,
  viewed : Bool,
) -> Unit {
  require_discussion_access(pool, scope, actor, mr, false)
  let revision = merge_revision(pool, mr, version~)
  let comparison = @gitops.revision_comparison(git_dir, revision, commit)
  let manifest = executor.manifest(
    git_dir,
    comparison.base_sha,
    comparison.head_sha,
    page~,
  )
  guard manifest.files.iter().find_first(file => file.id == file_id)
    is Some(file) else {
    raise @domain.NotFound(message="file is not on this comparison page")
  }
  set_merge_file_viewed(pool, scope, actor, mr, file, viewed)
}
