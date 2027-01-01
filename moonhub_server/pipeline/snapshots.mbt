///|
// Both writes belong to the caller's transaction: cache capture must fail atomically.
async fn insert_run_snapshot(
  tx : @database.DbTransaction,
  request : @runtime.RunSnapshotRequest,
  untrusted_fork~ : Bool = false,
) -> @runtime.Run {
  let run = @runtime.insert_run_snapshot(tx, request, untrusted_fork~)
  @results.snapshot_cache_scope(tx, run, source=request.source_run())
  run
}
