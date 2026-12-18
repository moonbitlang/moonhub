///|
pub(all) enum ReferenceTarget {
  MergeRequest(Int64)
  Issue(Int64)
  MergeComment(Int64)
  IssueComment(Int64)
}

///|
fn reference_owner(target : ReferenceTarget) -> (String, Int64, String) {
  match target {
    MergeRequest(id) =>
      (
        "merge_request_id", id, "SELECT id FROM merge_request WHERE id = ? AND repository_id = ?",
      )
    Issue(id) =>
      (
        "issue_id", id, "SELECT id FROM issue WHERE id = ? AND repository_id = ?",
      )
    MergeComment(id) =>
      (
        "merge_activity_id", id, "SELECT a.id FROM merge_activity a JOIN merge_request m ON m.id = a.merge_request_id WHERE a.id = ? AND m.repository_id = ?",
      )
    IssueComment(id) =>
      (
        "issue_activity_id", id, "SELECT a.id FROM issue_activity a JOIN issue i ON i.id = a.issue_id WHERE a.id = ? AND i.repository_id = ?",
      )
  }
}

///|
pub async fn reference_repository(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  target : ReferenceTarget,
) -> @domain.RepoId {
  let (_, owner_id, owner_scope) = reference_owner(target)
  guard tx.query_opt(owner_scope, params=[owner_id, repository_id]) is Some(_) else {
    raise @domain.NotFound(message="attachment owner not found")
  }
  let repo_row = tx.query_one(
    "SELECT t.name_key AS owner, r.name AS name FROM repository r JOIN team t ON t.id = r.team_id WHERE r.id = ?",
    params=[repository_id],
  )
  let repo : @domain.RepoId = {
    owner: repo_row.get_name("owner"),
    name: repo_row.get_name("name"),
  }
  repo
}

///|
pub async fn available_media_type(
  tx : @database.DbTransaction,
  id : String,
  repository_id : @domain.RepositoryId,
  uploader_id : @domain.UserId,
) -> String {
  guard tx.query_opt(
      "SELECT media_type FROM attachment a WHERE a.id = ? AND a.repository_id = ? AND a.ready = 1 AND (a.uploader_id = ? OR EXISTS (SELECT 1 FROM attachment_reference ar WHERE ar.attachment_id = a.id))",
      params=[id, repository_id, uploader_id],
    )
    is Some(row) else {
    raise @domain.BadRequest(message="attachment is unavailable")
  }
  row.get_name("media_type")
}

///|
pub async fn replace_references(
  tx : @database.DbTransaction,
  target : ReferenceTarget,
  ids : Array[String],
) -> Unit {
  let (column, owner_id, _) = reference_owner(target)
  ignore(
    tx.execute("DELETE FROM attachment_reference WHERE \{column} = ?", params=[
      owner_id,
    ]),
  )
  for id in ids {
    ignore(
      tx.execute(
        "INSERT INTO attachment_reference(attachment_id, \{column}) VALUES (?, ?)",
        params=[id, owner_id],
      ),
    )
    ignore(
      tx.execute("UPDATE attachment SET claimed = 1 WHERE id = ?", params=[id]),
    )
  }
}
