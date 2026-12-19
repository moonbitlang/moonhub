///|
let maximum_cache_bytes : Int64 = 536870912L

///|
pub async fn snapshot_cache_scope(
  tx : @database.DbTransaction,
  run : @runtime.Run,
  source~ : @runtime.RunId?,
) -> Unit {
  if source is Some(source) {
    @queries.copy_cache_scope(tx, run.id, source)
    return
  }
  // Trust comes only from server-created immutable event and MR snapshots.
  guard run.context is Some(context) else { return }
  let default_branch : String = @queries.default_branch(tx, run.repository_id)
  let default_scope = if default_branch == "HEAD" {
    ""
  } else {
    "refs/heads/" + default_branch
  }
  let (scope, base) = if run.merge_check_id is Some(check) {
    let mr = @queries.merge_request(tx, check)
    ("refs/pull/" + mr.to_string() + "/merge", "refs/heads/" + context.base_ref)
  } else if context.event_name == "merge_group" {
    guard context.event is Some(event) &&
      event.get("merge_group") is Some({ "base_ref": String(base), .. }) else {
      return
    }
    (@runtime.run_event_ref(Some(context), run.source_branch), base)
  } else if context.event_name == "pull_request" {
    guard context.event is Some(event) &&
      event.get("pull_request") is Some({ "id": Number(id, ..), .. }) &&
      id > 0.0 &&
      id <= 9007199254740991.0 else {
      return
    }
    (
      "refs/pull/" + id.to_int64().to_string() + "/merge",
      "refs/heads/" + context.base_ref,
    )
  } else {
    guard [
      "push", "workflow_dispatch", "schedule", "repository_dispatch", "workflow_run",
    ].contains(context.event_name) else {
      return
    }
    (@runtime.run_event_ref(Some(context), run.source_branch), "")
  }
  @queries.insert_cache_scope(tx, run.id, scope, base, default_scope)
}

///|
async fn cache_scopes(
  tx : @database.DbReadSnapshot,
  access : ArtifactAccess,
) -> Array[String] {
  guard @queries.cache_scopes(tx, access.run_id) is Some(scopes) else {
    raise @domain.Forbidden(message="cache requires a captured run scope")
  }
  nonempty_cache_scopes(scopes)
}

///|
fn nonempty_cache_scopes(scopes : Array[String]) -> Array[String] {
  let result : Array[String] = []
  for value in scopes {
    if !value.is_empty() && !result.contains(value) {
      result.push(value)
    }
  }
  result
}

///|
async fn make_cache_space(
  tx : @database.DbTransaction,
  row : @runtime_db.BlobGrant,
  size : Int64,
) -> Bool {
  let id : Int64 = row.id
  let repository = row.repository_id
  let previous : Int64 = row.old_size
  let (used, own, _) = block_usage(tx, row)
  guard own + size - previous <= maximum_cache_bytes else {
    raise @domain.BadRequest(message="cache archive byte quota exceeded")
  }
  if used + size - previous <= 10737418240L {
    return false
  }
  let rows = @queries.cache_victims(tx, repository, id)
  let mut freed = 0L
  for (cache_id, bytes) in rows {
    @queries.evict_cache(tx, cache_id)
    freed += bytes
    if used + size - previous - freed <= 10737418240L {
      break
    }
  }
  true
}
