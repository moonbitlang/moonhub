///|
async test "log polling stops only after completion and draining the final redaction tail" {
  with_protocol_fixture((coordinator, pool, _, run, _, _) => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let assignment = coordinator.runtime
      .claim(provider_secret, claim_request())
      .unwrap()
    let id = @protocol.parse_decimal(assignment.attempt_id).unwrap()
    ignore(coordinator.runtime.start(id, attempt_secret, 1))
    assert_false(
      coordinator.runtime.read_log_page(
        actor,
        protocol_repo,
        run.number,
        @runtime.AttemptId::new(id),
      ).complete,
    )
    for n = 1; n <= 100; n = n + 1 {
      ignore(
        coordinator.runtime.append_log(
          id,
          attempt_secret,
          log_request(n.to_int64(), "line\n"),
        ),
      )
    }
    let tail = attempt_secret[:6].to_owned()
    ignore(
      coordinator.runtime.append_log(
        id,
        attempt_secret,
        log_request(101L, tail),
      ),
    )
    let first = coordinator.runtime.read_log_page(
      actor,
      protocol_repo,
      run.number,
      @runtime.AttemptId::new(id),
    )
    assert_eq(first.chunks.length(), 100)
    assert_true(first.has_more)
    assert_false(first.complete)
    let second = coordinator.runtime.read_log_page(
      actor,
      protocol_repo,
      run.number,
      @runtime.AttemptId::new(id),
      after=first.next_cursor.0,
    )
    assert_eq(second.chunks.length(), 1)
    assert_eq(second.chunks[0].text, "")
    assert_false(second.has_more)
    assert_false(second.complete)
    ignore(
      coordinator.runtime.complete(id, attempt_secret, {
        version: 1,
        conclusion: "success",
        last_log_sequence: "101",
        outputs: Map([]),
      }),
    )
    let backlog = coordinator.runtime.read_log_page(
      actor,
      protocol_repo,
      run.number,
      @runtime.AttemptId::new(id),
    )
    assert_true(backlog.has_more)
    assert_false(backlog.complete)
    let last_page = coordinator.runtime.read_log_page(
      actor,
      protocol_repo,
      run.number,
      @runtime.AttemptId::new(id),
      after=second.next_cursor.0,
    )
    assert_eq(last_page.chunks.length(), 1)
    assert_eq(last_page.chunks[0].text, "***")
    assert_false(last_page.has_more)
    assert_true(last_page.complete)
    let empty = coordinator.runtime.read_log_page(
      actor,
      protocol_repo,
      run.number,
      @runtime.AttemptId::new(id),
      after=last_page.next_cursor.0,
    )
    assert_true(empty.chunks.is_empty())
    assert_true(empty.complete)
    assert_eq(empty.next_cursor.0, last_page.next_cursor.0)
  })
}
