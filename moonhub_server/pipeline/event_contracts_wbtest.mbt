///|
async test "PostgreSQL webhook and workflow payloads decode with their original field types" {
  @test_support.with_ssh_test_db(pool => {
    pool.with_client(db => {
      db.batch_execute(
        (
          #|INSERT INTO repository_webhook(repository_id,creator_id,url,secret,events) VALUES(1,1,'https://example.test/hook','secret','[]');
          #|INSERT INTO issue(id,repository_id,number,author_id,title) VALUES(1,1,1,1,'Example');
          #|INSERT INTO issue_activity(issue_id,actor_id,kind,body) VALUES(1,1,'comment','Message');
          #|INSERT INTO merge_request(id,repository_id,number,author_id,title,source_branch,target_branch,current_version) VALUES(1,1,2,1,'Change','source','master',1);
          #|INSERT INTO merge_revision(merge_request_id,version,source_sha,target_sha,base_sha) VALUES(1,1,repeat('a',40),repeat('b',40),repeat('c',40));
          #|INSERT INTO merge_activity(merge_request_id,actor_id,kind,version) VALUES(1,1,'edit',1);
          #|INSERT INTO merge_review_request(merge_request_id,user_id,requested_by,version) VALUES(1,2,1,1);
          #|INSERT INTO repository_deploy_key(id,repository_id,title,public_key,fingerprint,creator_id) VALUES(1,1,'test','fixture','fixture',1);
          #|INSERT INTO webhook_ref_intent(repository_id,actor_id,deploy_key_id,source_key,reference,old_sha,new_sha,state) VALUES(1,1,NULL,'user','refs/heads/master',repeat('0',40),repeat('a',40),'prepared'),(1,NULL,1,'key','refs/heads/master',repeat('a',40),repeat('b',40),'prepared');
          #|UPDATE webhook_ref_intent SET state='ready';
          #|INSERT INTO pipeline_run(id,repository_id,number,requested_by_user_id,workflow_path,workflow_name,source_branch,commit_sha,source_ref,definition_version,workflow_source,definition_json) VALUES(1,1,1,1,'.github/workflows/ci.yml','Build','master',repeat('a',40),'refs/moonhub/pipelines/test',3,'source','{}');
          #|UPDATE pipeline_run SET status='completed',conclusion='success' WHERE id=1;
        ),
      )
      let rows = db.query_all(
        "SELECT kind,payload FROM webhook_event ORDER BY id",
      )
      assert_eq(rows.length(), 7)
      let senders : Array[String] = []
      for row in rows {
        let payload = @json.parse((row.get_name("payload") : String))
        match (row.get_name("kind") : String) {
          "issue" => {
            let event : @database.IssueEvent = @json.from_json(payload)
            assert_eq(event.activity.body, "Message")
            assert_eq(event.repository.full_name, "alice/demo")
          }
          "merge_request" => {
            let event : @database.MergeEvent = @json.from_json(payload)
            assert_eq(event.merge_request.source_sha.0, Some("a".repeat(40)))
            assert_true(event.activity.discussion_id.0 is None)
            assert_true(event.merge_request.merged_sha.0 is None)
          }
          "review" => {
            let event : @database.ReviewRequestEvent = @json.from_json(payload)
            assert_eq(event.reviewer_id, "2")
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
        @json.parse(
          (
            db
            .query_one(
              "SELECT payload_json FROM pipeline_workflow_event WHERE event_name='workflow_run'",
            )
            .get_name("payload_json") : String),
        ),
      )
      assert_eq(completed.workflow_run.id, 1.0)
      assert_eq(completed.workflow_run.conclusion.0, Some("success"))
      let pull : @database.PullEvent = @json.from_json(
        @json.parse(
          (
            db
            .query_one(
              "SELECT payload_json FROM pipeline_workflow_event WHERE event_name='pull_request'",
            )
            .get_name("payload_json") : String),
        ),
      )
      assert_eq(pull.number, 2.0)
      assert_eq(pull.pull_request.head.reference, "source")
    })
  })
}
