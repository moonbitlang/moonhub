///|
pub(all) enum Document {
  Issue
  Merge
  IssueActivity
  MergeActivity
}

///|
fn Document::columns(self : Document) -> (String, String, String) {
  match self {
    Issue => ("issue", "description", "issue_id")
    Merge => ("merge_request", "description", "merge_request_id")
    IssueActivity => ("issue_activity", "body", "issue_activity_id")
    MergeActivity => ("merge_activity", "body", "merge_activity_id")
  }
}

///|
pub struct Markdown {
  id : Int64
  markdown : String
}

///|
pub async fn linked_markdown(
  tx : @database.DbTransaction,
  document : Document,
  repository_id : @domain.RepositoryId,
  after : Int64,
) -> Array[Markdown] {
  let (table, column, reference) = document.columns()
  let sql =
    // language = SQL
    $|SELECT d.id, d.\{column} AS markdown
    $|FROM \{table} d
    #|JOIN (
    $|  SELECT DISTINCT ar.\{reference} AS id
    #|  FROM attachment a
    #|  JOIN attachment_reference ar ON ar.attachment_id = a.id
    #|  WHERE a.repository_id = $1
    $|    AND ar.\{reference} > $2
    #|  ORDER BY id
    #|  LIMIT 100
    #|) refs ON refs.id = d.id
    #|ORDER BY d.id
  tx
  .query_all(sql, params=[repository_id.0, after])
  .map(row => Markdown::{
    id: row.get_name("id"),
    markdown: row.get_name("markdown"),
  })
}

///|
pub async fn attachment_link(
  tx : @database.DbTransaction,
  document : Document,
  attachment : String,
  id : Int64,
  repository_id : @domain.RepositoryId,
) -> Unit? {
  let (_, _, reference) = document.columns()
  let sql =
    // language = SQL
    #|SELECT 1 AS linked
    #|FROM attachment_reference ar
    #|JOIN attachment a ON a.id = ar.attachment_id
    #|WHERE ar.attachment_id = $1
    $|  AND ar.\{reference} = $2
    #|  AND a.repository_id = $3
  tx.query_opt(sql, params=[attachment, id, repository_id.0]).map(_ => ())
}

///|
pub async fn update_markdown(
  tx : @database.DbTransaction,
  document : Document,
  markdown : String,
  id : Int64,
) -> Int32 {
  let (table, column, _) = document.columns()
  let sql =
    // language = SQL
    $|UPDATE \{table}
    $|SET \{column} = $1
    #|WHERE id = $2
  tx.execute(sql, params=[markdown, id])
}
