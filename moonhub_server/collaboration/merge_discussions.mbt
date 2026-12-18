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
fn MergeActivity::from_discussion_row(
  row : @database.DbRow,
) -> MergeActivity raise {
  {
    id: row.get_name("id"),
    actor_id: row.get_name("actor_id"),
    actor: row.get_name("actor"),
    kind: row.get_name("kind"),
    body: if (row.get_name("kind") : String) == "comment_deleted" {
      ""
    } else {
      row.get_name("body")
    },
    created_at: row.get_name("created_at"),
    version: row.get_name("version"),
    discussion_id: row.get_name("discussion_id"),
  }
}

///|
let discussion_select : String =
  #|SELECT d.*, COALESCE(u.display_name, '') AS state_actor,
  #|COALESCE(d.state_changed_at, '') AS changed_at,
  #|(SELECT COUNT(*) FROM merge_activity a WHERE a.discussion_id = d.id AND a.id <> d.id AND a.kind IN ('comment', 'comment_deleted')) AS reply_count
  #|FROM merge_discussion d LEFT JOIN "user" u ON u.id = d.state_actor_id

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
  guard page > 0L && page <= 100000L else {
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
  pool.with_client(client => {
    let rows = if selected is Some(id) {
      client.query_all(
        "\{discussion_select} WHERE d.merge_request_id = ? AND d.id = ?",
        params=[mr.id, id],
      )
    } else if timeline_roots is Some(ids) {
      if ids.is_empty() {
        return []
      }
      let list = ids.map(id => id.to_string()).join(",")
      client.query_all(
        "\{discussion_select} WHERE d.merge_request_id = ? AND d.id IN (\{list})",
        params=[mr.id],
      )
    } else {
      client.query_all(
        "\{discussion_select} WHERE d.merge_request_id = ? AND (? = 'all' OR d.resolved = ?) AND (CAST(? AS BIGINT) = 0 OR (d.version = ? AND json_extract(d.anchor, '$.base_sha') = ? AND json_extract(d.anchor, '$.head_sha') = ? AND json_extract(d.anchor, '$.commit_sha') = ?)) ORDER BY d.id DESC LIMIT 51 OFFSET ?",
        params=[
          mr.id,
          filter,
          filter == "resolved",
          anchor_version,
          anchor_version,
          comparison.map(c => c.base_sha).unwrap_or(""),
          comparison.map(c => c.head_sha).unwrap_or(""),
          comparison
          .map(c => c.commit.map(commit => commit.hash).unwrap_or(""))
          .unwrap_or(""),
          (page - 1L) * 50L,
        ],
      )
    }
    if rows.is_empty() {
      if selected is Some(_) {
        raise @domain.NotFound(message="discussion not found")
      }
      return []
    }
    let ids = rows
      .map(row => (row.get_name("id") : Int64).to_string())
      .join(",")
    let roots = client.query_all(
      "SELECT a.*, COALESCE(u.display_name, 'Moonhub') AS actor FROM merge_activity a LEFT JOIN \"user\" u ON u.id = a.actor_id WHERE a.id IN (\{ids})",
    )
    let root_map : Map[Int64, MergeActivity] = Map([])
    for row in roots {
      let root = MergeActivity::from_discussion_row(row)
      root_map[root.id] = root
    }
    // Overview batches three recent replies per thread; detail pages fifty replies.
    let replies = if selected is Some(id) {
      client.query_all(
        "SELECT a.*, COALESCE(u.display_name, 'Moonhub') AS actor FROM merge_activity a LEFT JOIN \"user\" u ON u.id = a.actor_id WHERE a.discussion_id = ? AND a.id <> ? AND a.kind IN ('comment', 'comment_deleted') ORDER BY a.id LIMIT 50 OFFSET ?",
        params=[id, id, (page - 1L) * 50L],
      )
    } else {
      client.query_all(
        "WITH ranked AS (SELECT a.*, ROW_NUMBER() OVER (PARTITION BY a.discussion_id ORDER BY a.id DESC) AS position FROM merge_activity a WHERE a.discussion_id IN (\{ids}) AND a.id <> a.discussion_id AND a.kind IN ('comment', 'comment_deleted')) SELECT a.*, COALESCE(u.display_name, 'Moonhub') AS actor FROM ranked a LEFT JOIN \"user\" u ON u.id = a.actor_id WHERE a.position <= 3 ORDER BY a.id",
      )
    }
    let reply_map : Map[Int64, Array[MergeActivity]] = Map([])
    for row in replies {
      let reply = MergeActivity::from_discussion_row(row)
      reply_map.get_or_init(reply.discussion_id.unwrap(), () => []).push(reply)
    }
    rows.map(row => {
      let id : Int64 = row.get_name("id")
      {
        id,
        version: row.get_name("version"),
        resolved: row.get_name("resolved"),
        state_version: row.get_name("state_version"),
        state_actor: row.get_name("state_actor"),
        state_changed_at: row.get_name("changed_at"),
        can_resolve: contributor &&
        (
          manager ||
          actor.id == mr.author_id ||
          Some(actor.id) == (row.get_name("author_id") : @domain.UserId?)
        ),
        root: root_map.get(id).unwrap(),
        replies: reply_map.get(id).unwrap_or([]),
        reply_count: row.get_name("reply_count"),
        anchor: (row.get_name("anchor") : String?).map(value => {
          @json.from_json(@json.parse(value))
        }),
      }
    })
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
  pool.with_client(client => {
    client
    .query_one(
      "SELECT COUNT(*) AS count FROM merge_activity WHERE merge_request_id = ? AND (kind = 'comment' OR (kind IN ('approved', 'changes_requested', 'withdrawn') AND trim(body, ?) <> ''))",
      params=[mr.id, whitespace],
    )
    .get_name("count")
  })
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
  let sql =
    #|SELECT a.*, COALESCE(u.display_name, 'Moonhub') AS actor
    #|FROM merge_activity a LEFT JOIN "user" u ON u.id = a.actor_id
    #|LEFT JOIN merge_discussion d ON d.id = a.id
    #|WHERE a.merge_request_id = ? AND a.kind <> 'opened'
    #|AND (a.discussion_id IS NULL OR a.discussion_id = a.id)
    #|AND (CAST(? AS BIGINT) = 0 OR a.id < ?)
    #|AND (CAST(? AS BIGINT) = 0 OR a.id <= ?)
    #|AND (? = 'all' OR d.resolved = ? OR a.id = ?)
    #|ORDER BY a.id DESC LIMIT 51
  let cursor = before.unwrap_or(0L)
  let target = selected.unwrap_or(0L)
  let entries = pool.with_client(client => {
    client
    .query_all(sql, params=[
      mr.id,
      cursor,
      cursor,
      target,
      target,
      filter,
      filter == "resolved",
      target,
    ])
    .map(MergeActivity::from_discussion_row)
  })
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
  pool.with_client(client => {
    client
    .query_one(
      "SELECT COUNT(*) AS count FROM merge_discussion WHERE merge_request_id = ? AND resolved = 0",
      params=[mr.id],
    )
    .get_name("count")
  })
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
  pool.with_client(client => {
    client.with_transaction(tx => {
      let row = tx.query_opt(
        "SELECT version FROM merge_discussion WHERE id = ? AND merge_request_id = ?",
        params=[id, mr.id],
      )
      guard row is Some(row) else {
        raise @domain.NotFound(message="discussion not found")
      }
      let version : Int64 = row.get_name("version")
      let comment_id : Int64 = tx
        .query_one(
          "INSERT INTO merge_activity(merge_request_id, actor_id, kind, body, version, discussion_id) VALUES (?, ?, 'comment', ?, ?, ?) RETURNING id",
          params=[mr.id, actor.id, body, version, id],
        )
        .get_name("id")
      @attachments.replace_references(
        tx,
        scope.id,
        actor.id,
        MergeComment(comment_id),
        body,
      )
      comment_id
    })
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
  pool.with_client(client => {
    client.with_transaction(tx => {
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
      let row = tx.query_opt(
        "SELECT author_id, resolved, state_version FROM merge_discussion WHERE id = ? AND merge_request_id = ? FOR UPDATE",
        params=[id, mr.id],
      )
      guard row is Some(row) else {
        raise @domain.NotFound(message="discussion not found")
      }
      guard manager ||
        actor.id == mr.author_id ||
        Some(actor.id) == (row.get_name("author_id") : @domain.UserId?) else {
        raise @domain.Forbidden(
          message="only the discussion author, MR author or a team administrator may resolve or reopen this discussion",
        )
      }
      guard (row.get_name("state_version") : @ids.DiscussionStateVersion) ==
        state_version else {
        raise @domain.StaleVersion(
          message="discussion state changed; reload before saving",
        )
      }
      if (row.get_name("resolved") : Bool) == resolved {
        return
      }
      ignore(
        tx.execute(
          "UPDATE merge_discussion SET resolved = ?, state_version = state_version + 1, state_actor_id = ?, state_changed_at = datetime('now') WHERE id = ? AND merge_request_id = ? AND state_version = ?",
          params=[resolved, actor.id, id, mr.id, state_version],
        ),
      )
    })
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
  pool.with_client(client => {
    let row = client.query_opt(
      "SELECT c.id, (SELECT COUNT(*) FROM merge_activity a WHERE a.discussion_id = c.discussion_id AND a.id <> a.discussion_id AND a.id < c.id AND a.kind IN ('comment', 'comment_deleted')) AS preceding FROM merge_activity c JOIN merge_discussion d ON d.id = c.discussion_id WHERE d.id = ? AND d.merge_request_id = ? AND c.merge_request_id = d.merge_request_id AND c.id = ? AND (c.id = d.id OR c.kind IN ('comment', 'comment_deleted'))",
      params=[discussion, mr.id, comment],
    )
    guard row is Some(row) else {
      raise @domain.NotFound(message="discussion comment not found")
    }
    (row.get_name("preceding") : Int64) / 50L + 1L
  })
}

///|
pub async fn prepare_anchored_merge_discussion(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  actor : @domain.CurrentUser,
  mr : MergeRequest,
  git_dir : String,
  version : Int64,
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
  let revision = merge_revision(pool, mr, version~)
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
  {
    actor_id: actor.id,
    scope_id: scope.id,
    mr_id: mr.id,
    version,
    revision,
    anchor,
    body,
  }
}

///|
pub struct PreparedDiscussion {
  priv actor_id : @domain.UserId
  priv scope_id : @domain.RepositoryId
  priv mr_id : Int64
  priv version : Int64
  priv revision : MergeRevision
  priv anchor : @gitops.DiffAnchor
  priv body : String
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
  let { actor_id, scope_id, mr_id, version, revision, anchor, body, } = prepared
  let current = merge_revision(pool, mr, version~)
  guard actor.id == actor_id &&
    scope.id == scope_id &&
    mr.id == mr_id &&
    current.base_sha == revision.base_sha &&
    current.source_sha == revision.source_sha &&
    current.target_sha == revision.target_sha else {
    raise @domain.StaleVersion(
      message="comparison changed; refresh before commenting",
    )
  }
  // Root trigger, anchor and notifications commit atomically.
  pool.with_client(client => {
    client.with_transaction(tx => {
      let id : Int64 = tx
        .query_one(
          "INSERT INTO merge_activity(merge_request_id, actor_id, kind, body, version) VALUES (?, ?, 'comment', ?, ?) RETURNING id",
          params=[mr.id, actor.id, body, version],
        )
        .get_name("id")
      ignore(
        tx.execute(
          "UPDATE merge_discussion SET anchor = ? WHERE id = ? AND merge_request_id = ?",
          params=[Json(anchor).stringify(), id, mr.id],
        ),
      )
      @attachments.replace_references(
        tx,
        scope.id,
        actor.id,
        MergeComment(id),
        body,
      )
      id
    })
  })
}
