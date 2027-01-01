///|
async fn flush_log_tails(
  tx : @database.DbTransaction,
  attempt_id : AttemptId,
) -> Unit {
  for row in @queries.log_tails(tx, attempt_id) {
    let step : String = row.step_id
    let stream : String = row.stream
    let text : String = row.content
    if !text.is_empty() {
      let _ = @queries.flush_tail(tx, attempt_id, step, stream, "***")
    }
  }
  let _ = @queries.clear_tails(tx, attempt_id)
  ignore(@queries.clear_oidc(tx, attempt_id))
  ignore(@queries.clear_deliveries(tx, attempt_id))
}

///|
pub async fn Coordinator::append_log(
  self : Coordinator,
  id : AttemptId,
  token : String,
  request : @protocol.LogRequest,
) -> @protocol.LeaseState {
  check_version(request.version)
  let wire_sequence = parse_protocol_int64(
    request.sequence,
    "invalid log sequence",
  )
  guard wire_sequence > 0 && ["stdout", "stderr"].contains(request.stream) else {
    raise @domain.BadRequest(message="invalid log sequence or stream")
  }
  guard wire_sequence <= @protocol.max_log_chunks else { raise LogLimit }
  let size = @utf8.encode(request.text).length()
  guard size > 0 && size <= @protocol.max_log_chunk_bytes else {
    raise LogLimit
  }
  self.authenticate_attempt(id, token)
  let hash = @identity.hash_token(ToJson::to_json(request).stringify())
  self.pool.with_transaction(tx => {
    @queries.lock_attempt(tx, id)
    let row = load_live_attempt(tx, id, token, (self.clock)())
    guard (row.status : String) == "running" else {
      raise Conflict("attempt has not started")
    }
    if @queries.existing_chunk(tx, id, wire_sequence) is Some(existing) {
      guard (existing.payload_hash : String) == hash else {
        raise Conflict("log sequence was reused with different content")
      }
      return lease_state(row, (self.clock)())
    }
    let current_sequence : Int64 = row.log_sequence
    let bytes : Int64 = row.log_bytes
    guard wire_sequence == current_sequence + 1L else {
      raise Conflict("log chunks must be uploaded in sequence")
    }
    guard bytes + size.to_int64() <= @protocol.max_log_bytes else {
      raise LogLimit
    }
    let job = attempt_job(row)
    guard request.step_id.is_empty() ||
      job.steps.any(step => step.id == request.step_id) else {
      raise @domain.BadRequest(message="unknown log step")
    }
    let previous : String = if @queries.log_tail(
        tx,
        id,
        request.step_id,
        request.stream,
      )
      is Some(row) {
      row.content
    } else {
      ""
    }
    let masks = [token]
    for delivery in @queries.log_secrets(tx, id) {
      masks.push_iter(secret_masks(delivery.value).iter())
    }
    let (content, tail) = mask_log(previous + request.text, masks)
    let _ = @queries.append_log(
      tx,
      id,
      wire_sequence,
      request.step_id,
      request.stream,
      content,
      hash,
    )
    let _ = @queries.save_tail(tx, id, request.step_id, request.stream, tail)
    let _ = @queries.advance_log(tx, wire_sequence, size.to_int64(), id)
    lease_state(attempt_row(tx, id, token), (self.clock)())
  })
}

///|
pub async fn Coordinator::read_log_page(
  self : Coordinator,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
  run_number : RunNumber,
  attempt_id : AttemptId,
  after~ : Int64 = 0L,
) -> @v1.LogPage {
  let run = get_run(self.pool, actor, repo, run_number)
  guard after >= 0L else {
    raise @domain.BadRequest(message="invalid log cursor")
  }
  // Completion and the final flushed log tail must come from one snapshot.
  self.pool.with_read_snapshot(tx => {
    guard @queries.log_attempt(tx, attempt_id, run.id) is Some(attempt) else {
      raise @domain.NotFound(message="attempt not found")
    }
    let rows = @queries.log_chunks(tx, attempt_id, after)
    let has_more = rows.length() > 100
    if has_more {
      ignore(rows.pop())
    }
    let chunks : Array[@v1.LogChunk] = rows.map(row => {
      id: (row.id : Int64).to_string(),
      step: row.step_id,
      stream: row.stream,
      text: row.content,
    })
    if chunks.is_empty() &&
      after == 0L &&
      attempt.logs_expired_at is Some(expired_at) {
      chunks.push({
        id: "0",
        step: "",
        stream: "stderr",
        text: "Logs for this attempt expired on \{expired_at} UTC under repository retention policy.\n",
      })
    }
    {
      chunks,
      next_cursor: @v1.Cursor::new(
        match rows.last() {
          Some(row) => row.id
          None => after
        },
      ),
      has_more,
      complete: (attempt.status : String) == "completed" && !has_more,
    }
  })
}
