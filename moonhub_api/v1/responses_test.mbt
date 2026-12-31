///|
fn[T : ToJson] check_response(
  source : String,
  read : (Json) -> T?,
) -> Unit raise {
  check_fixture(source, value => read(value) is Some(_))
  let value = @json.parse(source)
  assert_true(ToJson::to_json(read(value).unwrap()) == value)
}

///|
test "response contract for ListResponse[String]" {
  check_response(
    (
      #|{"items":["test"]}
    ),
    value => (decode(value) : @v1.ListResponse[String]?),
  )
}

///|
test "response contract for ErrorResponse" {
  check_response(
    (
      #|{"error":{"code":"future_code","message":"Reload"}}
    ),
    value => (decode(value) : @v1.ErrorResponse?),
  )
}

///|
test "response contract for ToolError" {
  check_response(
    (
      #|{"status":403,"code":"forbidden","message":"Denied"}
    ),
    value => (decode(value) : @v1.ToolError?),
  )
}

///|
test "response contract for ToolErrorResponse" {
  check_response(
    (
      #|{"error":{"status":403,"code":"forbidden","message":"Denied"}}
    ),
    value => (decode(value) : @v1.ToolErrorResponse?),
  )
}

///|
test "response contract for Acknowledgement" {
  check_response(
    (
      #|{"ok":true}
    ),
    value => (decode(value) : @v1.Acknowledgement?),
  )
}

///|
test "response contract for EventResult" {
  check_response(
    (
      #|{"event_id":"12"}
    ),
    value => (decode(value) : @v1.EventResult?),
  )
}

///|
test "response contract for NotificationLink" {
  check_response(
    (
      #|{"url":"/issue"}
    ),
    value => (decode(value) : @v1.NotificationLink?),
  )
}

///|
test "response contract for Attachment" {
  check_response(
    (
      #|{"id":"img","url":"/img","filename":"x.png","markdown":"![](/img)","media_type":"image/png","byte_size":"35"}
    ),
    value => (decode(value) : @v1.Attachment?),
  )
}

///|
test "response contract for KeyCreated" {
  check_response(
    (
      #|{"id":"2","title":"laptop","fingerprint":"SHA256:example"}
    ),
    value => (decode(value) : @v1.KeyCreated?),
  )
}

///|
test "response contract for KeyRevoked" {
  check_response(
    (
      #|{"id":"2","revoked":true}
    ),
    value => (decode(value) : @v1.KeyRevoked?),
  )
}

///|
test "response contract for BranchPage" {
  check_response(
    (
      #|{"default_branch":null,"items":[],"has_more":false}
    ),
    value => (decode(value) : @v1.BranchPage?),
  )
}

///|
test "response contract for ProtectionResult" {
  check_response(
    (
      #|{"branch":"main","protected":true}
    ),
    value => (decode(value) : @v1.ProtectionResult?),
  )
}

///|
test "response contract for IssueActivity" {
  check_response(
    (
      #|{"actor":"Alice","kind":"comment","body":"hello","created_at":"today"}
    ),
    value => (decode(value) : @v1.IssueActivity?),
  )
}

///|
test "response contract for IssueDetail" {
  check_response(
    (
      #|{"issue":{"number":"1","title":"Example","description":"","status":"open","author":{"id":"1","display_name":"Alice"},"assignee":null,"edit_version":"1","updated_at":"today"},"activity":[{"actor":"Alice","kind":"comment","body":"hello","created_at":"today"}],"has_more":false}
    ),
    value => (decode(value) : @v1.IssueDetail?),
  )
}

///|
test "response contract for Reviewer" {
  check_response(
    (
      #|{"id":"1","display_name":"Alice","pending":true,"request_round":"1"}
    ),
    value => (decode(value) : @v1.Reviewer?),
  )
}

///|
test "response contract for CompactMergeRequest" {
  check_response(
    (
      #|{"mr":{"number":"1","title":"Example","description":"","status":"open","author":{"id":"1","display_name":"Alice"},"edit_version":"1","draft":false,"head":{"ref":"topic","sha":null},"base":{"ref":"main","sha":null},"comparison_state":"pending","merge_base_sha":null,"check_generation":"1","merged_sha":null,"merged_by":null,"merge_status":null,"merge_error":null,"linked_issue_number":null,"closing_issue_numbers":["2"]},"activity":[],"checks":[],"has_more":false}
    ),
    value => (decode(value) : @v1.CompactMergeRequest?),
  )
}

///|
test "response contract for MergeRequestDetail" {
  check_response(
    (
      #|{"mr":{"number":"1","title":"Example","description":"","status":"open","author":{"id":"1","display_name":"Alice"},"edit_version":"1","draft":false,"head":{"ref":"topic","sha":null},"base":{"ref":"main","sha":null},"comparison_state":"pending","merge_base_sha":null,"check_generation":"1","merged_sha":null,"merged_by":null,"merge_status":null,"merge_error":null,"linked_issue_number":null,"closing_issue_numbers":["2"]},"activity":[],"checks":[],"has_more":false,"reviewers":[],"review_candidates":[],"unresolved_discussions":"0"}
    ),
    value => (decode(value) : @v1.MergeRequestDetail?),
  )
}

///|
test "response contract for DiscussionList" {
  check_response(
    (
      #|{"items":[],"has_more":false,"unresolved_count":"0"}
    ),
    value => (decode(value) : @v1.DiscussionList?),
  )
}

///|
test "response contract for DiscussionCreated" {
  check_response(
    (
      #|{"discussion":{"id":"1","resolved":false,"state_version":"1","root":{"id":"1","actor_id":null,"actor":"example","kind":"comment","body":"","body_truncated":false,"version":"1","created_at":"2026-12-16T08:00:00Z","discussion_id":null},"state_actor":"","state_changed_at":"","can_resolve":false,"anchor":null,"replies":[],"reply_count":"0"}}
    ),
    value => (decode(value) : @v1.DiscussionCreated?),
  )
}

///|
test "response contract for DiscussionChanged" {
  check_response(
    (
      #|{"discussion":{"id":"1","resolved":false,"state_version":"1","root":{"id":"1","actor_id":null,"actor":"example","kind":"comment","body":"","body_truncated":false,"version":"1","created_at":"2026-12-16T08:00:00Z","discussion_id":null},"state_actor":"","state_changed_at":"","can_resolve":false,"anchor":null,"replies":[],"reply_count":"0"},"reply_id":null}
    ),
    value => (decode(value) : @v1.DiscussionChanged?),
  )
}

///|
test "response contract for LogChunk" {
  check_response(
    (
      #|{"id":"1","step":"build","stream":"stdout","text":"ok"}
    ),
    value => (decode(value) : @v1.LogChunk?),
  )
}

///|
test "response contract for DeploymentReview" {
  check_response(
    (
      #|{"actor_id":null,"decision":"cancelled","policy_version":"2","created_at":"today"}
    ),
    value => (decode(value) : @v1.DeploymentReview?),
  )
}

///|
test "response contract for JobDeployment" {
  check_response(
    (
      #|{"job_id":"1","job_key":"publish","environment_id":"1","name":"prod","url":"","policy_version":"2","state":"cancelled","can_review":false,"reviews":[{"actor_id":null,"decision":"cancelled","policy_version":"2","created_at":"today"}]}
    ),
    value => (decode(value) : @v1.JobDeployment?),
  )
}

///|
test "response contract for JobEnvironment" {
  check_response(
    (
      #|{"name":"Linux","selector":"linux","architecture":"amd64","image":"ubuntu","labels":["linux"]}
    ),
    value => (decode(value) : @v1.JobEnvironment?),
  )
}

///|
test "response contract for JobDetail" {
  check_response(
    (
      #|{"key":"test","status":"queued","conclusion":null,"actual_conclusion":null,"attempt_id":null,"reused_from":null,"environment":null,"scheduling_error":null}
    ),
    value => (decode(value) : @v1.JobDetail?),
  )
}

///|
test "response contract for CompactRun" {
  check_response(
    (
      #|{"number":"1","run_id":"1","run_attempt":"1","workflow":"ci.yml","name":"demo","branch":"main","commit_sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","created_at":"2026-12-16T08:00:00Z","status":"queued","conclusion":null}
    ),
    value => (decode(value) : @v1.CompactRun?),
  )
}

///|
test "response contract for RunContext" {
  check_response(
    (
      #|{"repository":"alice/demo","sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","event_name":"push","head_ref":"main","base_ref":"","inputs":{},"variables":{}}
    ),
    value => (decode(value) : @v1.RunContext?),
  )
}

///|
test "response contract for RunResponse" {
  check_response(
    (
      #|{"number":"1","run_id":"1","run_attempt":"1","workflow":"ci.yml","name":"demo","branch":"main","commit_sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","created_at":"2026-12-16T08:00:00Z","status":"queued","conclusion":null,"context":null}
    ),
    value => (decode(value) : @v1.RunResponse?),
  )
}

///|
test "response contract for RunDetail" {
  check_response(
    (
      #|{"run":{"number":"1","run_id":"1","run_attempt":"1","workflow":"ci.yml","name":"demo","branch":"main","commit_sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","created_at":"2026-12-16T08:00:00Z","status":"queued","conclusion":null,"context":null},"attempts":[],"deployments":[],"jobs":[]}
    ),
    value => (decode(value) : @v1.RunDetail?),
  )
}

///|
test "response contract for CompactRunDetail" {
  check_response(
    (
      #|{"run":{"number":"1","run_id":"1","run_attempt":"1","workflow":"ci.yml","name":"demo","branch":"main","commit_sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","created_at":"2026-12-16T08:00:00Z","status":"queued","conclusion":null},"jobs":[{"key":"test","status":"queued","conclusion":null,"actual_conclusion":null,"attempt_id":null,"reused_from":null}]}
    ),
    value => (decode(value) : @v1.CompactRunDetail?),
  )
}

///|
test "response contract for RunObservation" {
  check_response(
    (
      #|{"run":{"number":"1","run_id":"1","run_attempt":"1","workflow":"ci.yml","name":"demo","branch":"main","commit_sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","created_at":"2026-12-16T08:00:00Z","status":"queued","conclusion":null,"context":null},"deployments":[]}
    ),
    value => (decode(value) : @v1.RunObservation?),
  )
}

///|
test "response contract for WaitResult[RunObservation]" {
  check_response(
    (
      #|{"status":"timed_out","result":null}
    ),
    value => (decode(value) : @v1.WaitResult[@v1.RunObservation]?),
  )
}

///|
test "response contract for WaitResult[MergeChecksResponse]" {
  check_response(
    (
      #|{"status":"timed_out","result":null}
    ),
    value => (decode(value) : @v1.WaitResult[@v1.MergeChecksResponse]?),
  )
}

///|
test "response contract for DependencyGrant" {
  check_response(
    (
      #|{"kind":"action","target":"private/demo","ref":"main","version":"1"}
    ),
    value => (decode(value) : @v1.DependencyGrant?),
  )
}

///|
test "response contract for MirrorList" {
  check_response(
    (
      #|{"items":[],"can_write":true}
    ),
    value => (decode(value) : @v1.MirrorList?),
  )
}

///|
test "patch content and flattened metadata" {
  check_response(
    (
      #|{"patch":"example"}
    ),
    value => (decode(value) : @v1.PatchContent?),
  )
  check_response(
    (
      #|{"source_sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","target_sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","target":"main","comparison":"all","base_sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","head_sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","commit_sha":null,"parent_count":1,"patch":"example"}
    ),
    value => (decode(value) : @v1.DiffResponse[@v1.PatchContent]?),
  )
}
