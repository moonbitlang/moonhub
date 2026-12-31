///|
pub struct Publication {
  id : Int64
  number : Int64
  before : @model.PullRefs
  after : @model.PullRefs
  committed : Bool
}

///|
pub async fn prepare_publication(
  pool : @database.Database,
  repository : @domain.RepositoryId,
  number : Int64,
  before : @model.PullRefs,
  after : @model.PullRefs,
) -> Int64 {
  let sql =
    // language = SQL
    #|INSERT INTO merge_ref_publication(repository_id, number, before_refs, after_refs)
    #|VALUES ($1,$2,$3::text::jsonb,$4::text::jsonb) RETURNING operation_id
  pool
  .query_one(sql, params=[
    repository.0,
    number,
    before.to_json().stringify(),
    after.to_json().stringify(),
  ])
  .get_name("operation_id")
}

///|
pub async fn commit_publication(
  tx : @database.DbTransaction,
  id : Int64,
) -> Unit {
  let sql =
    // language = SQL
    #|UPDATE merge_ref_publication SET committed=TRUE
    #|WHERE operation_id=$1 AND NOT committed RETURNING operation_id
  ignore(tx.query_one(sql, params=[id]))
}

///|
// Wait for the original transaction to resolve even if its client lost the
// connection during COMMIT. A plain snapshot could still see committed=false.
pub async fn lock_publication(
  tx : @database.DbTransaction,
  repository : @domain.RepositoryId,
) -> Publication? {
  let sql =
    // language = SQL
    #|SELECT operation_id, number, before_refs::text, after_refs::text, committed
    #|FROM merge_ref_publication WHERE repository_id=$1 FOR UPDATE
  tx
  .query_opt(sql, params=[repository.0])
  .map(row => {
    id: row.get_name("operation_id"),
    number: row.get_name("number"),
    before: @json.from_json(@json.parse((row.get_name("before_refs") : String))),
    after: @json.from_json(@json.parse((row.get_name("after_refs") : String))),
    committed: row.get_name("committed"),
  })
}

///|
pub async fn clear_publication(
  tx : @database.DbTransaction,
  id : Int64,
) -> Unit {
  let sql =
    // language = SQL
    #|DELETE FROM merge_ref_publication WHERE operation_id=$1
  ignore(tx.execute(sql, params=[id]))
}
