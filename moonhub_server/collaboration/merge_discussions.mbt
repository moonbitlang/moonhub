///|
pub struct MergeDiscussion {
  id : Int64
  version : Int64
  resolved : Bool
  state_version : @ids.DiscussionStateVersion
  state_actor : String
  state_changed_at : String
  can_resolve : Bool
  root : MergeActivity
  replies : Array[MergeActivity]
  reply_count : Int64
  anchor : @gitops.DiffAnchor?
  remapping : Bool
  display_anchor : @gitops.DiffAnchor?
}

///|
async fn require_discussion_access(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  actor : @domain.CurrentUser,
  mr : MergeRequest,
  write : Bool,
) -> Unit {
  @repository.authorize_repository(
    pool,
    actor,
    scope.repo,
    if write {
      Write
    } else {
      Read
    },
  )
  guard mr.repository_id == scope.id else {
    raise @domain.NotFound(message="merge request not found")
  }
}

///|
fn MergeActivity::from_activity(row : @store.Activity) -> MergeActivity {
  {
    id: row.id,
    actor_id: row.actor_id,
    actor: if row.push_deploy_key_id is Some(id) {
      "Deploy key #\{id}"
    } else {
      row.actor
    },
    before_sha: row.before_sha,
    after_sha: row.after_sha,
    kind: row.kind,
    body: match (row.before_sha, row.after_sha) {
      (Some(old), Some(next)) => "\{old} → \{next}"
      (Some(old), None) => old
      (None, Some(next)) => next
      (None, None) => if row.kind == "comment_deleted" { "" } else { row.body }
    },
    created_at: row.created_at,
    version: row.version,
    discussion_id: row.discussion_id,
  }
}

///|
async fn load_merge_discussions(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  actor : @domain.CurrentUser,
  mr : MergeRequest,
  filter : String,
  page : Int64,
  selected : Int64?,
  anchor_version : Int64,
  comparison : @gitops.RevisionComparison?,
  timeline_roots : Array[Int64]?,
) -> Array[MergeDiscussion] {
  require_discussion_access(pool, scope, actor, mr, false)
  guard page > 0L && page <= @domain.max_page else {
    raise @domain.BadRequest(message="invalid discussion page")
  }
  guard ["all", "unresolved", "resolved"].contains(filter) else {
    raise @domain.BadRequest(message="invalid discussion filter")
  }
  let manager = @identity.can_manage_team(pool, actor, scope.team_id)
  let contributor = @repository.can_access_repository(
    pool,
    actor,
    scope.repo,
    Write,
  )
  let rows = if selected is Some(id) {
    @store.one_discussion(pool, mr.id, id)
  } else if timeline_roots is Some(ids) {
    if ids.is_empty() {
      return []
    }

    @store.selected_discussions(pool, mr.id, ids)
  } else {
    @store.list_discussions(
      pool,
      mr.id,
      filter,
      filter == "resolved",
      anchor_version,
      comparison.map(c => c.base_sha).unwrap_or(""),
      comparison.map(c => c.head_sha).unwrap_or(""),
      comparison
      .map(c => c.commit.map(commit => commit.hash).unwrap_or(""))
      .unwrap_or(""),
      (page - 1L) * 50L,
    )
  }
  if rows.is_empty() {
    if selected is Some(_) {
      raise @domain.NotFound(message="discussion not found")
    }
    return []
  }
  let ids = rows.map(row => row.id)
  let roots = @store.roots(pool, ids)
  let root_map : Map[Int64, MergeActivity] = Map([])
  for row in roots {
    let root = MergeActivity::from_activity(row)
    root_map[root.id] = root
  }
  // Overview batches three recent replies per thread; detail pages fifty replies.
  let replies = if selected is Some(id) {
    @store.replies(pool, id, (page - 1L) * 50L)
  } else {
    @store.recent_replies(pool, ids)
  }
  let reply_map : Map[Int64, Array[MergeActivity]] = Map([])
  for row in replies {
    let reply = MergeActivity::from_activity(row)
    reply_map.get_or_init(reply.discussion_id.unwrap(), () => []).push(reply)
  }
  rows.map(row => {
    let id : Int64 = row.id
    {
      id,
      version: row.version,
      resolved: row.resolved,
      state_version: row.state_version,
      state_actor: row.state_actor,
      state_changed_at: row.changed_at,
      can_resolve: contributor &&
      (
        manager ||
        actor.id == mr.author_id ||
        Some(actor.id) == (row.author_id : @domain.UserId?)
      ),
      root: root_map.get(id).unwrap(),
      replies: reply_map.get(id).unwrap_or([]),
      reply_count: row.reply_count,
      remapping: row.remapping,
      display_anchor: row.display_anchor,
      anchor: if comparison is Some(range) &&
        row.display_anchor is Some(mapped) &&
        mapped.base_sha == range.base_sha &&
        mapped.head_sha == range.head_sha {
        Some(mapped)
      } else {
        row.anchor
      },
    }
  })
}

///|
pub async fn list_merge_discussions(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  actor : @domain.CurrentUser,
  mr : MergeRequest,
  page : Int64,
  filter~ : String = "all",
  anchor_version~ : Int64 = 0L,
  comparison~ : @gitops.RevisionComparison? = None,
) -> Array[MergeDiscussion] {
  load_merge_discussions(
    pool,
    scope,
    actor,
    mr,
    filter,
    page,
    None,
    anchor_version,
    comparison,
    None,
  )
}

///|
pub async fn merge_discussion(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  actor : @domain.CurrentUser,
  mr : MergeRequest,
  id : Int64,
  page~ : Int64 = 1L,
) -> MergeDiscussion {
  load_merge_discussions(
    pool,
    scope,
    actor,
    mr,
    "all",
    page,
    Some(id),
    0L,
    None,
    None,
  )[0]
}

///|
pub async fn merge_conversation_count(
  pool : @database.Database,
  mr : MergeRequest,
) -> Int64 {
  // Match String::trim's Unicode White_Space set for stored review bodies.
  let whitespace = "\t\n\u{B}\u{C}\r \u{85}\u{A0}\u{1680}\u{2000}\u{2001}\u{2002}\u{2003}\u{2004}\u{2005}\u{2006}\u{2007}\u{2008}\u{2009}\u{200A}\u{2028}\u{2029}\u{202F}\u{205F}\u{3000}"
  @store.count_comments(pool, mr.id, whitespace)
}

///|
pub async fn merge_conversation(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  actor : @domain.CurrentUser,
  mr : MergeRequest,
  before~ : Int64?,
  filter~ : String,
  selected~ : Int64?,
  reply_page~ : Int64,
) -> Array[(MergeActivity, MergeDiscussion?)] {
  require_discussion_access(pool, scope, actor, mr, false)
  // Replies live inside their root. Opened is represented by the opening card.
  let cursor = before.unwrap_or(0L)
  let target = selected.unwrap_or(0L)
  let entries = @store.conversation(
    pool,
    mr.id,
    cursor,
    target,
    filter,
    filter == "resolved",
  ).map(MergeActivity::from_activity)
  let roots = entries.filter_map(item => {
    item.discussion_id.filter(id => id == item.id && Some(id) != selected)
  })
  let threads : Map[Int64, MergeDiscussion] = Map([])
  for
    thread in load_merge_discussions(
      pool,
      scope,
      actor,
      mr,
      "all",
      1L,
      None,
      0L,
      None,
      Some(roots),
    ) {
    threads[thread.id] = thread
  }
  if selected is Some(id) {
    threads[id] = merge_discussion(pool, scope, actor, mr, id, page=reply_page)
  }
  entries.map(item => (item, threads.get(item.id)))
}

///|
pub async fn unresolved_merge_discussions(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  actor : @domain.CurrentUser,
  mr : MergeRequest,
) -> Int64 {
  require_discussion_access(pool, scope, actor, mr, false)
  @store.count_unresolved(pool, mr.id)
}

///|
pub async fn reply_merge_discussion(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  actor : @domain.CurrentUser,
  mr : MergeRequest,
  id : Int64,
  body : String,
) -> Int64 {
  require_discussion_access(pool, scope, actor, mr, true)
  guard !body.trim().is_empty() && body.length() <= 20000 else {
    raise @domain.BadRequest(
      message="reply must contain between 1 and 20,000 characters",
    )
  }
  pool.with_transaction(tx => {
    let row = @store.discussion_version(tx, id, mr.id)
    guard row is Some(row) else {
      raise @domain.NotFound(message="discussion not found")
    }
    let version : Int64 = row.version
    let comment_id : Int64 = @store.insert_reply(
      tx,
      mr.id,
      actor.id,
      body,
      version,
      id,
    )
    @attachments.replace_references(
      tx,
      scope.id,
      actor.id,
      MergeComment(comment_id),
      body,
    )
    comment_id
  })
}

///|
pub(all) enum DiscussionMutation {
  Resolve(@ids.DiscussionStateVersion)
  Reopen(@ids.DiscussionStateVersion)
}

///|
pub async fn set_merge_discussion_resolved(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  actor : @domain.CurrentUser,
  mr : MergeRequest,
  id : Int64,
  mutation : DiscussionMutation,
) -> Unit {
  let (state_version, resolved) = match mutation {
    Resolve(version) => (version, true)
    Reopen(version) => (version, false)
  }
  pool.with_transaction(tx => {
    let current = @repository.repository_scope_tx(
      tx,
      actor,
      scope.repo,
      operation=Write,
    )
    guard current.id == scope.id && mr.repository_id == current.id else {
      raise @domain.NotFound(message="merge request not found")
    }
    let manager = @identity.can_manage_team_tx(tx, actor, current.team_id)
    let row = @store.discussion_state(tx, id, mr.id)
    guard row is Some(row) else {
      raise @domain.NotFound(message="discussion not found")
    }
    guard manager ||
      actor.id == mr.author_id ||
      Some(actor.id) == (row.author_id : @domain.UserId?) else {
      raise @domain.Forbidden(
        message="only the discussion author, MR author or a team administrator may resolve or reopen this discussion",
      )
    }
    guard (row.state_version : @ids.DiscussionStateVersion) == state_version else {
      raise @domain.StaleVersion(
        message="discussion state changed; reload before saving",
      )
    }
    if (row.resolved : Bool) == resolved {
      return
    }
    ignore(@store.resolve(tx, resolved, actor.id, id, mr.id, state_version))
  })
}

///|
// Resolve a stable comment ID to its current page; deleted replies still occupy
// their original position, so old notifications and restore actions stay valid.
pub async fn merge_discussion_comment_page(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  actor : @domain.CurrentUser,
  mr : MergeRequest,
  discussion : Int64,
  comment : Int64,
) -> Int64 {
  require_discussion_access(pool, scope, actor, mr, false)
  let row = @store.comment_position(pool, discussion, mr.id, comment)
  guard row is Some(row) else {
    raise @domain.NotFound(message="discussion comment not found")
  }
  (row.preceding : Int64) / 50L + 1L
}

///|
pub async fn prepare_anchored_merge_discussion(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  actor : @domain.CurrentUser,
  mr : MergeRequest,
  git_dir : String,
  selection : ReviewSelection,
  commit : String?,
  path : String,
  side : String,
  start_line : Int64,
  end_line : Int64,
  body : String,
  structured? : (@gitops.DiffExecutor, @gitops.DiffSelection),
) -> PreparedDiscussion {
  require_discussion_access(pool, scope, actor, mr, true)
  let body = body.trim().to_owned()
  guard !body.is_empty() && body.length() <= 20000 else {
    raise @domain.BadRequest(
      message="comment must contain 1–20000 characters",
    )
  }
  let range = selection.prepare(pool, git_dir, mr)
  let revision = range.revision
  let anchor = match structured {
    Some((executor, selection)) =>
      executor.validate_anchor(
        git_dir, revision, commit, selection, path, side, start_line, end_line,
      )
    None =>
      @gitops.validate_diff_anchor(
        git_dir, revision, commit, path, side, start_line, end_line,
      )
  }
  require_discussion_access(pool, scope, actor, mr, true)
  { actor_id: actor.id, scope_id: scope.id, mr_id: mr.id, range, anchor, body, }
}

///|
struct PreparedDiscussion {
  actor_id : @domain.UserId
  scope_id : @domain.RepositoryId
  mr_id : Int64
  range : PreparedRange
  anchor : @gitops.DiffAnchor
  body : String
}

///|
pub async fn create_prepared_merge_discussion(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  actor : @domain.CurrentUser,
  mr : MergeRequest,
  prepared : PreparedDiscussion,
) -> Int64 {
  require_discussion_access(pool, scope, actor, mr, true)
  let { actor_id, scope_id, mr_id, range, anchor, body, } = prepared
  guard actor.id == actor_id && scope.id == scope_id && mr.id == mr_id else {
    raise @domain.StaleVersion(
      message="comparison changed; refresh before commenting",
    )
  }
  let version = range.revalidate(pool, mr, !anchor.commit_sha.is_empty())
  // Root trigger, anchor and notifications commit atomically.
  pool.with_transaction(tx => {
    let mr = @store.lock_merge(tx, scope.id, mr.id)
    let id : Int64 = @store.insert_root(tx, mr.id, actor.id, body, version)
    ignore(@store.anchor(tx, anchor, id, mr.id))
    if anchor.commit_sha.is_empty() &&
      (
        Some(anchor.base_sha) != mr.merge_base_sha ||
        Some(anchor.head_sha) != mr.head_sha
      ) {
      @store.schedule_historical_anchor(tx, mr.id)
    }
    @attachments.replace_references(
      tx,
      scope.id,
      actor.id,
      MergeComment(id),
      body,
    )
    id
  })
}

///|
async fn remap_next_discussion(
  pool : @database.Database,
  root : String,
  compute~ : async (String, String, String, Array[(Int64, @gitops.DiffAnchor)]) -> Array[
    (Int64, @gitops.DiffAnchor),
  ] = @gitops.remap_anchors,
) -> Bool {
  guard @store.claim_remap(pool) is Some(job) else { return false }
  try {
    let mapped = {
      guard @repository.try_repository_reader_lock(root, job.repository_id)
        is Some(reader) else {
        @store.defer_remap(pool, job, failed=false)
        return true
      }
      defer reader.close()
      let repo : @domain.RepoId = { owner: job.owner, name: job.name, }
      @repository.require_current_scope(pool, {
        id: job.repository_id,
        team_id: job.team_id,
        repo,
      })
      let dir = @repository.resolve_repository_dir(root, repo)
      let anchors = @store.original_anchors(pool, job.id)
      @async.with_timeout(
        3000,
        () => compute(dir, job.base, job.head, anchors),
        error=@domain.BadRequest(message="discussion remapping timed out"),
      )
    }
    if !pool.with_transaction(tx => @store.publish_remap(tx, job, mapped)) {
      @store.defer_remap(pool, job, failed=false)
    }
  } catch {
    err if @async.is_being_cancelled() => raise err
    err => {
      @store.defer_remap(pool, job, failed=true)
      raise err
    }
  }
  true
}

///|
pub(all) enum PendingCommentPosition {
  Current
  Checking
  Moved(@gitops.DiffAnchor)
  Outdated
}

///|
pub struct PendingMergeComment {
  id : Int64
  version : Int64
  anchor : @gitops.DiffAnchor
  body : String
  position : PendingCommentPosition
  created_at : String
  updated_at : String
}

///|
const MAX_PENDING_REVIEW_COMMENTS : Int64 = 100L

///|
pub async fn list_pending_merge_comments(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  actor : @domain.CurrentUser,
  mr : MergeRequest,
  git_dir? : String,
) -> Array[PendingMergeComment] {
  require_discussion_access(pool, scope, actor, mr, false)
  let rows = @store.list_pending_comments(pool, mr.id, actor.id)
  if rows.is_empty() {
    return []
  }
  let stale_anchors : Array[(Int64, @gitops.DiffAnchor)] = []
  for row in rows {
    let same_comparison = Some(row.anchor.base_sha) == mr.merge_base_sha &&
      Some(row.anchor.head_sha) == mr.head_sha
    if !same_comparison && row.anchor.commit_sha.is_empty() {
      stale_anchors.push((row.id, row.anchor))
    }
  }
  let mut remap_checked = false
  let mapped_by_id : Map[Int64, @gitops.DiffAnchor] = Map([])
  if !stale_anchors.is_empty() &&
    mr.comparison_state == "current" &&
    mr.merge_base_sha is Some(cur_base) &&
    mr.head_sha is Some(cur_head) &&
    git_dir is Some(dir) {
    let mapped_result : Array[(Int64, @gitops.DiffAnchor)]? = Some(
      @async.with_timeout(
        5000,
        () => @gitops.remap_anchors(dir, cur_base, cur_head, stale_anchors),
        error=@domain.BadRequest(message="pending position check timed out"),
      ),
    ) catch {
      err if @async.is_being_cancelled() => raise err
      _ => None
    }
    if mapped_result is Some(mapped) {
      remap_checked = true
      for pair in mapped {
        mapped_by_id[pair.0] = pair.1
      }
    }
  }
  rows.map(row => {
    let same_comparison = Some(row.anchor.base_sha) == mr.merge_base_sha &&
      Some(row.anchor.head_sha) == mr.head_sha
    let position : PendingCommentPosition = if same_comparison {
      Current
    } else if !row.anchor.commit_sha.is_empty() {
      if mr.comparison_state != "current" {
        Checking
      } else {
        Current
      }
    } else if !remap_checked {
      Checking
    } else {
      match mapped_by_id.get(row.id) {
        Some(mapped) => Moved(mapped)
        None => Outdated
      }
    }
    {
      id: row.id,
      version: row.version,
      anchor: row.anchor,
      body: row.body,
      position,
      created_at: row.created_at,
      updated_at: row.updated_at,
    }
  })
}

///|
pub async fn create_pending_merge_comment(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  actor : @domain.CurrentUser,
  mr : MergeRequest,
  prepared : PreparedDiscussion,
) -> Int64 {
  require_discussion_access(pool, scope, actor, mr, true)
  let { actor_id, scope_id, mr_id, range, anchor, body, } = prepared
  guard actor.id == actor_id && scope.id == scope_id && mr.id == mr_id else {
    raise @domain.StaleVersion(
      message="comparison changed; refresh before commenting",
    )
  }
  let version = range.revalidate(pool, mr, !anchor.commit_sha.is_empty())
  pool.with_transaction(tx => {
    let locked = @store.lock_merge(tx, scope.id, mr.id)
    let count = @store.count_pending_comments_tx(tx, locked.id, actor.id)
    guard count < MAX_PENDING_REVIEW_COMMENTS else {
      raise @domain.BadRequest(
        message="at most 100 pending review comments are allowed per pull request",
      )
    }
    @store.insert_pending_comment(
      tx,
      locked.id,
      actor.id,
      version,
      anchor,
      body,
    )
  })
}

///|
pub async fn edit_pending_merge_comment(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  actor : @domain.CurrentUser,
  mr : MergeRequest,
  id : Int64,
  body : String,
) -> Unit {
  require_discussion_access(pool, scope, actor, mr, true)
  let body = body.trim().to_owned()
  guard !body.is_empty() && body.length() <= 20000 else {
    raise @domain.BadRequest(
      message="comment must contain 1–20000 characters",
    )
  }
  pool.with_transaction(tx => {
    let locked = @store.lock_merge(tx, scope.id, mr.id)
    guard @store.update_pending_comment(tx, locked.id, actor.id, id, body) == 1 else {
      raise @domain.NotFound(message="pending review comment not found")
    }
  })
}

///|
pub async fn discard_pending_merge_comment(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  actor : @domain.CurrentUser,
  mr : MergeRequest,
  id : Int64,
) -> Unit {
  require_discussion_access(pool, scope, actor, mr, true)
  pool.with_transaction(tx => {
    let locked = @store.lock_merge(tx, scope.id, mr.id)
    guard @store.delete_pending_comment(tx, locked.id, actor.id, id) == 1 else {
      raise @domain.NotFound(message="pending review comment not found")
    }
  })
}

///|
pub async fn discard_pending_merge_review(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  actor : @domain.CurrentUser,
  mr : MergeRequest,
) -> Unit {
  require_discussion_access(pool, scope, actor, mr, true)
  pool.with_transaction(tx => {
    let locked = @store.lock_merge(tx, scope.id, mr.id)
    ignore(@store.delete_all_pending_comments(tx, locked.id, actor.id))
  })
}
