///|
let maximum_cache_bytes : Int64 = 536870912L

///|
pub async fn snapshot_cache_scope(
  tx : @database.DbTransaction,
  run : @runtime.Run,
  source~ : @runtime.RunId?,
) -> Unit {
  if source is Some(source) {
    ignore(
      tx.execute(
        "INSERT INTO pipeline_cache_scope(run_id,scope,base_scope,default_scope) SELECT ?,scope,base_scope,default_scope FROM pipeline_cache_scope WHERE run_id=?",
        params=[run.id, source],
      ),
    )
    return
  }
  // Trust comes only from server-created immutable event and MR snapshots.
  guard run.context is Some(context) else { return }
  let default_branch : String = tx
    .query_one("SELECT default_branch FROM repository WHERE id=?", params=[
      run.repository_id,
    ])
    .get_name("default_branch")
  let default_scope = if default_branch == "HEAD" {
    ""
  } else {
    "refs/heads/" + default_branch
  }
  let (scope, base) = if run.merge_check_id is Some(check) {
    let mr = tx.query_one(
      "SELECT merge_request_id FROM merge_check WHERE id=?",
      params=[check],
    )
    (
      "refs/pull/" +
      (mr.get_name("merge_request_id") : Int64).to_string() +
      "/merge",
      "refs/heads/" + context.base_ref,
    )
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
  ignore(
    tx.execute(
      "INSERT INTO pipeline_cache_scope(run_id,scope,base_scope,default_scope) VALUES(?,?,?,?)",
      params=[
        run.id,
        "v10:" + scope,
        if base.is_empty() {
          ""
        } else {
          "v10:" + base
        },
        if default_scope.is_empty() {
          ""
        } else {
          "v10:" + default_scope
        },
      ],
    ),
  )
}

///|
async fn cache_scopes(
  tx : @database.DbReadSnapshot,
  access : ArtifactAccess,
) -> Array[String] {
  let row = tx.query_opt("SELECT * FROM pipeline_cache_scope WHERE run_id=?", params=[
    access.run_id,
  ])
  guard row is Some(row) else {
    raise @domain.Forbidden(message="cache requires a captured run scope")
  }
  nonempty_cache_scopes(row)
}

///|
fn nonempty_cache_scopes(row : @database.DbRow) -> Array[String] raise {
  let result : Array[String] = []
  for name in ["scope", "base_scope", "default_scope"] {
    let value : String = row.get_name(name)
    if !value.is_empty() && !result.contains(value) {
      result.push(value)
    }
  }
  result
}

///|
async fn make_cache_space(
  tx : @database.DbTransaction,
  row : @database.DbRow,
  size : Int64,
) -> Bool {
  let id : Int64 = row.get_name("id")
  let repository : Int64 = row.get_name("repository_id")
  let previous : Int64 = row.get_name("old_size")
  let (used, own, _) = block_usage(tx, row)
  guard own + size - previous <= maximum_cache_bytes else {
    raise @domain.BadRequest(message="cache archive byte quota exceeded")
  }
  if used + size - previous <= 10737418240L {
    return false
  }
  let rows = tx.query_all(
    "SELECT c.artifact_id,COALESCE(SUM(b.size),0) AS size FROM pipeline_cache c JOIN pipeline_artifact a ON a.id=c.artifact_id LEFT JOIN pipeline_artifact_block b ON b.artifact_id=a.id WHERE c.repository_id=? AND c.state='ready' AND c.artifact_id <> ? GROUP BY c.artifact_id ORDER BY c.last_access_ms,c.artifact_id LIMIT 100",
    params=[repository, id],
  )
  let mut freed = 0L
  for victim in rows {
    let cache_id : Int64 = victim.get_name("artifact_id")
    ignore(
      tx.execute(
        "UPDATE pipeline_cache SET state='deleted' WHERE artifact_id=?",
        params=[cache_id],
      ),
    )
    ignore(
      tx.execute("UPDATE pipeline_artifact SET state='deleted' WHERE id=?", params=[
        cache_id,
      ]),
    )
    freed += (victim.get_name("size") : Int64)
    if used + size - previous - freed <= 10737418240L {
      break
    }
  }
  true
}
