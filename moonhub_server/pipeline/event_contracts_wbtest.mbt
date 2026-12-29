///|
async test "PostgreSQL webhook and workflow payloads decode with their original field types" {
  @db_test.with_ssh_test_db(pool => {
    let db = pool

    @db_test.seed_event_webhook(db)
    let rows = @db_test.webhook_events(db)
    assert_eq(rows.length(), 7)
    let senders : Array[String] = []
    for row in rows {
      let payload = @json.parse((row.payload : String))
      match (row.kind : String) {
        "issue" => {
          let event : @database.IssueEvent = @json.from_json(payload)
          assert_eq(event.activity.body, "Message")
          assert_eq(event.repository.full_name, "alice/demo")
        }
        "merge_request" => {
          let event : @database.MergeEvent = @json.from_json(payload)
          assert_eq(event.merge_request.source_sha.0, Some("a".repeat(40)))
          assert_eq(event.merge_request.merge_base_sha.0, Some("c".repeat(40)))
          assert_eq(event.activity.head_sha.0, event.merge_request.source_sha.0)
          assert_true(event.activity.discussion_id.0 is None)
          assert_true(event.merge_request.merged_sha.0 is None)
        }
        "review" => {
          let event : @database.ReviewRequestEvent = @json.from_json(payload)
          assert_eq(event.reviewer_id, "2")
          assert_eq(event.merge_request.head_sha.0, Some("a".repeat(40)))
        }
        "push" => {
          let event : @database.PushEvent = @json.from_json(payload)
          assert_eq(event.reference, "refs/heads/master")
          let sender = event.sender.0.unwrap()
          senders.push(sender.kind.unwrap())
          assert_eq(
            sender.username,
            if sender.kind == Some("user") {
              Some("alice")
            } else {
              None
            },
          )
        }
        "workflow_run" => {
          let event : @database.WorkflowEvent = @json.from_json(payload)
          assert_eq(
            event.run.conclusion.0,
            if event.action == "completed" {
              Some("success")
            } else {
              None
            },
          )
        }
        _ => fail("unexpected event")
      }
    }
    assert_true(senders.contains("user") && senders.contains("deploy_key"))
    let completed : @database.CompletedEvent = @json.from_json(
      @json.parse((@db_test.workflow_event_payload(db) : String)),
    )
    assert_eq(completed.workflow_run.id, 1.0)
    assert_eq(completed.workflow_run.conclusion.0, Some("success"))
    let pull : @database.PullEvent = @json.from_json(
      @json.parse((@db_test.queued_event_payload(db) : String)),
    )
    assert_eq(pull.number, 2.0)
    assert_eq(pull.pull_request.head.reference, "source")
  })
}
