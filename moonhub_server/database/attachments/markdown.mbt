///|
pub(all) enum ReferenceTarget {
  MergeRequest(Int64)
  Issue(Int64)
  MergeComment(Int64)
  IssueComment(Int64)
}

///|
fn reference_owner(target : ReferenceTarget) -> (String, Int64, String) {
  let select_merge_request_sql =
    // language = SQL
    #|SELECT id
    #|FROM merge_request
    #|WHERE id = $1
    #|  AND repository_id = $2
  let select_issue_sql =
    // language = SQL
    #|SELECT id
    #|FROM issue
    #|WHERE id = $1
    #|  AND repository_id = $2
  let select_merge_activity_sql =
    // language = SQL
    #|SELECT a.id
    #|FROM merge_activity a
    #|JOIN merge_request m ON m.id = a.merge_request_id
    #|WHERE a.id = $1
    #|  AND m.repository_id = $2
  let select_issue_activity_sql =
    // language = SQL
    #|SELECT a.id
    #|FROM issue_activity a
    #|JOIN issue i ON i.id = a.issue_id
    #|WHERE a.id = $1
    #|  AND i.repository_id = $2
  match target {
    MergeRequest(id) => ("merge_request_id", id, select_merge_request_sql)
    Issue(id) => ("issue_id", id, select_issue_sql)
    MergeComment(id) => ("merge_activity_id", id, select_merge_activity_sql)
    IssueComment(id) => ("issue_activity_id", id, select_issue_activity_sql)
  }
}

///|
pub async fn reference_repository(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  target : ReferenceTarget,
) -> @domain.RepoId? {
  let sql =
    // language = SQL
    #|SELECT n.name_key AS owner, r.name AS name
    #|FROM repository r
    #|JOIN namespace n ON n.id = r.namespace_id
    #|WHERE r.id = $1
  let (_, owner_id, owner_scope) = reference_owner(target)
  guard tx.query_opt(owner_scope, params=[owner_id, repository_id.0]) is Some(_) else {
    return None
  }
  let repo_row = tx.query_one(sql, params=[repository_id.0])
  let repo : @domain.RepoId = {
    owner: repo_row.get_name("owner"),
    name: repo_row.get_name("name"),
  }
  Some(repo)
}

///|
pub async fn available_media_type(
  tx : @database.DbTransaction,
  id : String,
  repository_id : @domain.RepositoryId,
  uploader_id : @domain.UserId,
) -> String? {
  let sql =
    // language = SQL
    #|SELECT media_type
    #|FROM attachment a
    #|WHERE a.id = $1
    #|  AND a.repository_id = $2
    #|  AND a.ready = 1
    #|  AND (
    #|    a.uploader_id = $3
    #|    OR EXISTS (
    #|      SELECT 1
    #|      FROM attachment_reference ar
    #|      WHERE ar.attachment_id = a.id
    #|    )
    #|  )
    #|FOR UPDATE OF a
  guard tx.query_opt(sql, params=[id, repository_id.0, uploader_id.0])
    is Some(row) else {
    return None
  }
  Some(row.get_name("media_type"))
}

///|
pub async fn replace_references(
  tx : @database.DbTransaction,
  target : ReferenceTarget,
  ids : Array[String],
) -> Unit {
  let (column, owner_id, _) = reference_owner(target)
  let delete_attachment_reference_sql =
    // language = SQL
    #|DELETE FROM attachment_reference
    $|WHERE \{column} = $1
  let insert_attachment_reference_sql =
    // language = SQL
    $|INSERT INTO attachment_reference (attachment_id, \{column})
    #|VALUES ($1, $2)
  let update_attachment_sql =
    // language = SQL
    #|UPDATE attachment
    #|SET claimed = TRUE
    #|WHERE id = $1
  ignore(tx.execute(delete_attachment_reference_sql, params=[owner_id]))
  for id in ids {
    ignore(tx.execute(insert_attachment_reference_sql, params=[id, owner_id]))
    ignore(tx.execute(update_attachment_sql, params=[id]))
  }
}
