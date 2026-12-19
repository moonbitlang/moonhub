///|
async fn capture_call_masks(
  tx : @database.DbTransaction,
  run_id : RunId,
  attempt_id : AttemptId,
) -> Unit {
  let run = @queries.mask_owner(tx, run_id)
  guard (run.has_calls : Bool) else { return }
  let public_id : @ids.PublicRunId = run.public_id
  if @queries.has_overflow(tx, public_id) is Some(_) {
    return
  }
  let mut count : Int64 = @queries.mask_count(tx, public_id)
  for row in @queries.delivered_masks(tx, attempt_id) {
    for mask in secret_masks(row.value) {
      if mask.is_empty() {
        continue
      }
      if count >= 4096L {
        ignore(@queries.insert_overflow(tx, public_id))
        return
      }
      count += @queries.insert_mask(
        tx,
        public_id,
        @identity.hash_token(mask),
        mask.length().to_int64(),
      ).to_int64()
    }
  }
}

///|
// Bound both stored hashes and hashing work. Overflow suppresses an output;
// it never weakens masking or keeps credentials after attempt cleanup.
async fn filter_aggregate_outputs(
  tx : @database.DbTransaction,
  public_id : @ids.PublicRunId,
  values : Map[String, String],
) -> Map[String, String] {
  let masks : Map[Int32, Set[String]] = Map([])
  for row in @queries.call_masks(tx, public_id) {
    let units = (row.units : Int64).to_int()
    if units == 0 {
      return Map([])
    }
    let group = masks.get(units).unwrap_or(Set([]))
    group.insert(row.digest)
    masks[units] = group
  }
  let result : Map[String, String] = Map([])
  let mut work = 0
  for name, value in values {
    let mut safe = true
    for units, digests in masks {
      if units > value.length() {
        continue
      }
      for index in 0..<=(value.length() - units) {
        work += units
        if work > 4194304 ||
          digests.contains(
            @identity.hash_token(value[index:index + units].to_owned()),
          ) {
          safe = false
          break
        }
      }
      if !safe {
        break
      }
    }
    if safe {
      result[name] = value
    }
  }
  result
}
