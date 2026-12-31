///|
pub let max_stack_depth : Int32 = 16

///|
pub(all) struct MergeStackItem {
  id : Int64
  number : Int64
  title : String
  source : String
  target : String
  draft : Bool
  current : Bool
  depth : Int32
  approvals : Int64
  requested_changes : Int64
  checks : String
  in_queue : Bool
  job_status : String
}

///|
pub(all) struct MergeStack {
  base_branch : String
  items : Array[MergeStackItem]
  current_index : Int32
  has_cycle : Bool
  has_fork : Bool
  truncated : Bool
}

///|
pub fn MergeStack::empty(base_branch : String) -> MergeStack {
  {
    base_branch,
    items: [],
    current_index: -1,
    has_cycle: false,
    has_fork: false,
    truncated: false,
  }
}

///|
pub fn MergeStack::is_stacked(self : MergeStack) -> Bool {
  self.items.length() > 1 || self.has_cycle || self.has_fork || self.truncated
}

///|
fn stack_item_from_row(
  row : @store.StackNodeRow,
  current_id : Int64,
  depth : Int32,
) -> MergeStackItem {
  {
    id: row.id,
    number: row.number,
    title: row.title,
    source: row.source_branch,
    target: row.target_branch,
    draft: row.draft,
    current: row.id == current_id,
    depth,
    approvals: row.approvals,
    requested_changes: row.requested_changes,
    checks: row.checks,
    in_queue: row.in_queue,
    job_status: row.job_status,
  }
}

///|
pub async fn merge_stack(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  mr : MergeRequest,
) -> MergeStack {
  if mr.status != "open" {
    return MergeStack::empty(mr.target)
  }
  let rows = @store.stack_component_open_merges(pool, scope.id, mr.id)
  if rows.is_empty() {
    return MergeStack::empty(mr.target)
  }
  let by_source : Map[String, Array[@store.StackNodeRow]] = Map([])
  let by_target : Map[String, Array[@store.StackNodeRow]] = Map([])
  let mut current_row : @store.StackNodeRow? = None
  for row in rows {
    if row.id == mr.id {
      current_row = Some(row)
    }
    by_source.get_or_init(row.source_branch, () => []).push(row)
    by_target.get_or_init(row.target_branch, () => []).push(row)
  }
  guard current_row is Some(focus) else { return MergeStack::empty(mr.target) }

  let mut has_cycle = false
  let mut has_fork = false
  let mut truncated = rows.length() > 64

  if by_source.get(focus.source_branch).unwrap_or([]).length() > 1 {
    has_fork = true
  }

  let visited_ids : Set[Int64] = Set([focus.id])
  let visited_branches : Set[String] = Set([focus.source_branch])

  // Walk downstack (towards the base branch): parent.source == cur.target
  let ancestors : Array[@store.StackNodeRow] = []
  let mut down_target = focus.target_branch
  while true {
    if visited_branches.contains(down_target) {
      has_cycle = true
      break
    }
    let parents = by_source.get(down_target).unwrap_or([])
    if parents.is_empty() {
      break
    }
    if parents.length() > 1 {
      has_fork = true
    }
    let parent = parents[0]
    if by_target.get(parent.source_branch).unwrap_or([]).length() > 1 {
      has_fork = true
    }
    if visited_ids.contains(parent.id) {
      has_cycle = true
      break
    }
    if ancestors.length() + 1 >= max_stack_depth {
      truncated = true
      break
    }
    visited_ids.insert(parent.id)
    visited_branches.insert(parent.source_branch)
    ancestors.push(parent)
    down_target = parent.target_branch
  }
  ancestors.rev_in_place()

  let chain : Array[(@store.StackNodeRow, Int32)] = []
  for i, node in ancestors {
    chain.push((node, i))
  }
  let current_depth = ancestors.length()
  chain.push((focus, current_depth))

  // Walk upstack (towards the stack tip): child.target == cur.source
  let mut up_source = focus.source_branch
  let mut up_depth = current_depth
  while true {
    let children = by_target.get(up_source).unwrap_or([])
    if children.is_empty() {
      break
    }
    if children.length() > 1 {
      has_fork = true
      // Include forked direct children up to max_stack_depth so the UI can
      // display the fork topology alongside the warning.
      for child in children {
        if by_source.get(child.source_branch).unwrap_or([]).length() > 1 {
          has_fork = true
        }
        if visited_ids.contains(child.id) ||
          visited_branches.contains(child.source_branch) {
          has_cycle = true
          continue
        }
        if chain.length() >= max_stack_depth {
          truncated = true
          break
        }
        visited_ids.insert(child.id)
        visited_branches.insert(child.source_branch)
        chain.push((child, up_depth + 1))
      }
      break
    }
    let child = children[0]
    if by_source.get(child.source_branch).unwrap_or([]).length() > 1 {
      has_fork = true
    }
    if visited_ids.contains(child.id) ||
      visited_branches.contains(child.source_branch) {
      has_cycle = true
      break
    }
    if chain.length() >= max_stack_depth {
      truncated = true
      break
    }
    visited_ids.insert(child.id)
    visited_branches.insert(child.source_branch)
    up_depth += 1
    chain.push((child, up_depth))
    up_source = child.source_branch
  }

  let items : Array[MergeStackItem] = []
  let mut current_index = -1
  for i, entry in chain {
    let (row, depth) = entry
    if row.id == mr.id {
      current_index = i
    }
    items.push(stack_item_from_row(row, mr.id, depth))
  }
  let base_branch = if items.is_empty() { mr.target } else { items[0].target }
  { base_branch, items, current_index, has_cycle, has_fork, truncated, }
}

///|
// Automatically retarget an eligible direct child MR after its parent merges
// into `mr.target`. Refuses to cascade on cycles, forks, depth > 16, active
// queue/merge jobs, or conflicting `(source, target)` MRs.
async fn auto_retarget_children_in_transaction(
  tx : @database.DbTransaction,
  mr : MergeRequest,
  actor_id : @domain.UserId,
  new_target~ : String = mr.target,
) -> Unit {
  if @gitops.is_merge_queue_branch(new_target) || mr.source == new_target {
    return
  }
  let edges = @store.stack_edges_from_branches_tx(
    tx,
    mr.repository_id,
    mr.source,
    new_target,
  )
  if edges.is_empty() {
    return
  }
  if edges.length() > 64 {
    return
  }
  let by_source : Map[String, Array[@store.StackEdgeRow]] = Map([])
  let by_target : Map[String, Array[@store.StackEdgeRow]] = Map([])
  for edge in edges {
    by_source.get_or_init(edge.source_branch, () => []).push(edge)
    by_target.get_or_init(edge.target_branch, () => []).push(edge)
  }

  // Must have exactly one direct child targeting the merged parent's source branch.
  let direct_children = by_target.get(mr.source).unwrap_or([])
  if direct_children.length() != 1 {
    return
  }
  // Refuse if another open MR still uses the merged parent's source branch (fork).
  if !by_source.get(mr.source).unwrap_or([]).is_empty() {
    return
  }

  // Validate upward chain from mr.source: no cycles, no forks, total depth <= 16.
  let visited_branches : Set[String] = Set([new_target, mr.source])
  let mut up_depth = 0
  let mut cur = mr.source
  while true {
    let children = by_target.get(cur).unwrap_or([])
    if children.is_empty() {
      break
    }
    if children.length() > 1 {
      return
    }
    let child = children[0]
    if by_source.get(child.source_branch).unwrap_or([]).length() > 1 {
      return
    }
    if visited_branches.contains(child.source_branch) {
      return
    }
    visited_branches.insert(child.source_branch)
    up_depth += 1
    if 1 + up_depth > max_stack_depth {
      return
    }
    cur = child.source_branch
  }

  // Validate downward chain from new_target: no cycles, no forks, total depth <= 16.
  let mut down_depth = 0
  let mut down_cur = new_target
  while true {
    let parents = by_source.get(down_cur).unwrap_or([])
    if parents.is_empty() {
      break
    }
    if parents.length() > 1 {
      return
    }
    let parent = parents[0]
    let siblings = by_target.get(parent.source_branch).unwrap_or([])
    let allowed_siblings = if parent.source_branch == new_target {
      0
    } else {
      1
    }
    if siblings.length() > allowed_siblings {
      return
    }
    if visited_branches.contains(parent.target_branch) {
      return
    }
    visited_branches.insert(parent.target_branch)
    down_depth += 1
    if down_depth + 1 + up_depth > max_stack_depth {
      return
    }
    down_cur = parent.target_branch
  }

  let child = direct_children[0]
  if child.queued_or_merging || child.source_branch == new_target {
    return
  }
  if @store.conflicting_merge(
      tx,
      mr.repository_id,
      child.source_branch,
      new_target,
      child.id,
    )
    is Some(_) {
    return
  }
  let live = @store.lock_merge(tx, mr.repository_id, child.id)
  if live.status != "open" ||
    live.target != mr.source ||
    live.job_status == "pending" ||
    live.job_status == "running" {
    return
  }
  let range_activity_id = @store.reserve_range_activity(tx)
  let changed = @store.auto_retarget(
    tx,
    new_target,
    range_activity_id,
    live.id,
    live.edit_version,
  )
  if changed == 1 {
    if !@store.branch_preserves_equivalent_approvals(
        tx,
        mr.repository_id,
        new_target,
      ) {
      ignore(@store.dismiss_approvals(tx, live.id, "target branch changed"))
    }
    let updated = @store.lock_merge(tx, mr.repository_id, live.id)
    merge_activity(
      tx,
      updated,
      Some(actor_id),
      "retargeted",
      body="Changed target branch from `\{mr.source}` to `\{new_target}` after !\{mr.number} merged.",
    )
  }
}
