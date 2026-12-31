///|
pub struct InboxGroup {
  item : InboxItem
  status : String
  unread : Int64
  events : Array[InboxItem]
}

///|
pub fn InboxGroup::url(self : InboxGroup) -> String {
  { ..self.item, id: 0L, discussion_id: None, comment_id: None, }.url()
}

///|
pub async fn inbox_groups(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  filter : String,
  page : Int64,
) -> Array[InboxGroup] {
  guard ["unread", "all", "reviews", "assigned"].contains(filter) &&
    page > 0L &&
    page <= @domain.max_page else {
    raise @domain.BadRequest(message="invalid inbox filter or page")
  }
  let items = if filter == "reviews" || filter == "assigned" {
    inbox_items(pool, actor, filter, page)
  } else {
    @store.group_inbox(
      pool,
      actor.id,
      filter,
      (page - 1L) * @domain.fixed_page_size,
    ).map(InboxItem::from_record)
  }
  if items.is_empty() {
    return []
  }
  let ids = items.map(item => item.thread_id)
  let metadata : Map[Int64, (String, Int64)] = Map([])
  for row in @store.thread_status(pool, actor.id, ids) {
    metadata.set(row.id, (row.status, row.unread))
  }
  let history : Map[Int64, Array[InboxItem]] = Map([])
  for row in @store.thread_history(pool, actor.id, ids) {
    let item = InboxItem::from_record(row)
    let events = history.get_or_init(item.thread_id, () => [])
    events.push(item)
  }
  items.map(item => {
    let (status, unread) = metadata.get(item.thread_id).unwrap_or(("", 0L))
    { item, status, unread, events: history.get(item.thread_id).unwrap_or([]), }
  })
}

///|
pub async fn mark_thread_notifications_read(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  thread : Int64,
  through : Int64,
) -> Unit {
  guard @store.find_notification(pool, thread, actor.id) is Some(_) else {
    raise @domain.NotFound(message="notification thread not found")
  }
  ignore(@store.read_thread(pool, actor.id, through, thread))
}
