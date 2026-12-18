///|
// Both writes belong to the caller's transaction: cache capture must fail atomically.
async fn insert_run_snapshot(
  tx : @database.DbTransaction,
  request : @runtime.RunSnapshotRequest,
) -> @runtime.Run {
  let run = @runtime.insert_run_snapshot(tx, request)
  match request.origin {
    Rerun(rerun) =>
      @results.snapshot_cache_scope(
        tx,
        run,
        rerun.check.unwrap_or(0L),
        source=rerun.source_run.0,
      )
    Initial(trigger) =>
      @results.snapshot_cache_scope(
        tx,
        run,
        if trigger is MergeCheck(id) {
          id
        } else {
          0L
        },
      )
  }
  run
}
