///|
pub async fn cancel_run_in_transaction(
  tx : @database.DbTransaction,
  run_id : RunId,
  now~ : Int64? = None,
) -> Unit {
  let now = now.unwrap_or_else(() => @env.now().reinterpret_as_int64())
  @queries.cancel_run_jobs(tx, run_id, now)
  advance_run_and_successors(tx, run_id, now)
}
