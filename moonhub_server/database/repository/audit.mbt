///|
pub async fn record_audit(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  actor_id : @domain.UserId,
  kind : String,
  detail : String,
) -> Unit {
  ignore(
    tx.execute(
      "INSERT INTO repository_audit(repository_id,actor_id,kind,detail) VALUES(?,?,?,?)",
      params=[repository_id, actor_id, kind, detail],
    ),
  )
}
