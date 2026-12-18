///|
pub struct InboxItem {
  id : Int64
  thread_id : Int64
  repo : @domain.RepoId
  number : Int64
  title : String
  issue : Bool
  kind : String
  actor : String
  version : Int64
  discussion_id : Int64?
  comment_id : Int64?
  read : Bool
  created_at : String
}

///|
pub fn InboxItem::url(self : InboxItem) -> String {
  let path = "/\{self.repo.path()}/\{if self.issue { "issues" } else { "merge-requests" }}/\{self.number}"
  if !self.issue && self.id > 0L && self.discussion_id is Some(discussion) {
    let comment = self.comment_id
      .map(id => "&comment=\{id.to_string()}")
      .unwrap_or("")
    return "\{path}?discussion=\{discussion.to_string()}\{comment}" +
      self.comment_id
      .map(id => "#comment-\{id.to_string()}")
      .unwrap_or("#discussion-\{discussion.to_string()}")
  }
  if !self.issue && self.version > 0L && self.id > 0L {
    "\{path}?version=\{self.version}"
  } else {
    path
  }
}

///|
pub fn notification_label(kind : String) -> String {
  match kind {
    "review_requested" => "Review requested"
    "assigned" => "Assigned to you"
    "comment" => "New comment"
    "discussion_resolved" => "Discussion resolved"
    "discussion_reopened" => "Discussion reopened"
    "approved" => "Review approved"
    "changes_requested" => "Changes requested"
    "withdrawn" => "Review withdrawn"
    "merged" => "Merge request merged"
    "close" => "Closed"
    "reopen" => "Reopened"
    "ready" => "Ready for review"
    "updated" => "New version to review"
    "retargeted" => "Target branch changed"
    "checks_failed" => "Pipeline checks failed"
    "checks_awaiting_approval" => "Checks need execution approval"
    _ => "New activity"
  }
}

///|
fn InboxItem::from_record(row : @store.Inbox) -> InboxItem {
  {
    id: row.id,
    thread_id: row.thread_id,
    repo: { owner: row.owner, name: row.repository_name, },
    number: row.number,
    title: row.title,
    issue: row.is_issue,
    kind: row.kind,
    actor: row.actor,
    version: row.version,
    discussion_id: row.discussion_id,
    comment_id: row.comment_id,
    read: row.is_read,
    created_at: row.created_at,
  }
}

///|
pub async fn inbox_items(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  filter : String,
  page : Int64,
) -> Array[InboxItem] {
  guard ["unread", "all", "reviews", "assigned"].contains(filter) &&
    page > 0L &&
    page <= 100000L else {
    raise @domain.BadRequest(message="invalid inbox filter or page")
  }
  pool.with_client(client => {
    @store.inbox(client, actor.id, (page - 1L) * 50L, filter).map(
      InboxItem::from_record,
    )
  })
}

///|
pub async fn unread_notification_count(
  pool : @database.Database,
  actor : @domain.CurrentUser,
) -> Int64 {
  pool.with_client(client => @store.unread(client, actor.id))
}

///|
pub async fn mark_notification_read(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  id : Int64,
) -> InboxItem {
  pool.with_client(client => {
    client.with_transaction(tx => {
      let row = @store.open_notification(tx, id, actor.id)
      guard row is Some(row) else {
        raise @domain.NotFound(message="notification not found")
      }
      ignore(@store.read_notification(tx, id))
      InboxItem::from_record(row)
    })
  })
}

///|
pub async fn mark_all_notifications_read(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  through : Int64,
) -> Unit {
  pool.with_client(client => ignore(@store.mark_read(client, actor.id, through)))
}

///|
pub struct ThreadSubscription {
  id : Int64
  subscribed : Bool
}

///|
pub async fn thread_subscription(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  scope : @repository.RepositoryScope,
  object_id : Int64,
  issue : Bool,
) -> ThreadSubscription {
  @repository.authorize_repository(pool, actor, scope.repo, @repository.Read)
  pool.with_client(client => {
    let row = @store.subscription(client, actor.id, scope.id, object_id, issue)
    guard row is Some(row) else {
      raise @domain.NotFound(message="discussion not found")
    }
    { id: row.id, subscribed: row.subscribed, }
  })
}

///|
pub async fn set_thread_subscription(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  id : Int64,
  subscribed : Bool,
) -> String {
  pool.with_client(client => {
    client.with_transaction(tx => {
      let row = @store.thread(tx, actor.id, id)
      guard row is Some(row) else {
        raise @domain.NotFound(message="discussion not found")
      }
      ignore(@store.subscribe(tx, id, actor.id, subscribed))
      let owner : String = row.owner
      let name : String = row.repository_name
      let number : Int64 = row.number
      let issue : Bool = row.is_issue
      "/\{owner}/\{name}/\{if issue { "issues" } else { "merge-requests" }}/\{number}"
    })
  })
}

///|
pub async fn notification_email_enabled(
  pool : @database.Database,
  actor : @domain.CurrentUser,
) -> Bool {
  pool.with_client(client => @store.email_enabled(client, actor.id))
}

///|
pub async fn set_notification_email(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  enabled : Bool,
) -> Unit {
  pool.with_client(client => {
    guard @store.active_user(client, actor.id) is Some(_) else {
      raise @domain.Forbidden(message="active account required")
    }
    ignore(@store.set_email(client, actor.id, enabled))
  })
}
