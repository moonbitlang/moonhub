///|
/// Keep wire examples independent of ToJson, including keys with null values.
fn check_fixture(
  source : String,
  accepts : (Json) -> Bool,
  optional~ : Array[String] = [],
) -> Unit raise {
  let value = @json.parse(source)
  guard value is Object(fields) else { fail(source) }
  assert_true(accepts(value))
  let extra = fields.copy()
  extra["future"] = Json::boolean(true)
  assert_true(accepts(Json::object(extra)))
  for key, field in fields {
    let copy = fields.copy()
    copy.remove(key)
    assert_eq(accepts(Json::object(copy)), optional.contains(key))
    copy[key] = Json::null()
    if !optional.contains(key) {
      assert_eq(accepts(Json::object(copy)), field is Null)
    }
    copy[key] = Json::boolean(true)
    if field is True || field is False {
      copy[key] = Json::string("true")
    }
    assert_false(accepts(Json::object(copy)))
  }
}

///|
test "wire example for ApiError" {
  check_fixture(
    (
      #|{"code":"future_code","message":"Reload"}
    ),
    value => (decode(value) : @v1.ApiError?) is Some(_),
  )
}

///|
test "wire example for Branch" {
  check_fixture(
    (
      #|{"name":"demo","sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}
    ),
    value => (decode(value) : @v1.Branch?) is Some(_),
  )
}

///|
test "wire example for BranchProtection" {
  check_fixture(
    (
      #|{"branch":"main","required_approvals":"0","allow_self_approval":false,"dismiss_stale_approvals":true,"require_last_push_approval":false,"check_policy":"candidate","required_checks":[],"merge_queue":null}
    ),
    value => (decode(value) : @v1.BranchProtection?) is Some(_),
  )
}

///|
test "wire example for ChangeDiscussionState" {
  check_fixture(
    (
      #|{"discussion":"1","state_version":"1"}
    ),
    value => (decode(value) : @v1.ChangeDiscussionState?) is Some(_),
  )
}

///|
test "wire example for CommentDetail" {
  check_fixture(
    (
      #|{"id":"1","actor_id":null,"actor":"example","kind":"comment","body":"","body_truncated":false,"version":"1","created_at":"2026-12-16T08:00:00Z","discussion_id":null}
    ),
    value => (decode(value) : @v1.CommentDetail?) is Some(_),
  )
}

///|
test "wire example for CommentPreview" {
  check_fixture(
    (
      #|{"id":"1","actor_id":null,"actor":"example","kind":"comment","body":"","body_truncated":false,"version":"1","created_at":"2026-12-16T08:00:00Z","discussion_id":null}
    ),
    value => (decode(value) : @v1.CommentPreview?) is Some(_),
  )
}

///|
test "wire example for CommitPage" {
  check_fixture(
    (
      #|{"sha":null,"items":[],"has_more":false}
    ),
    value => (decode(value) : @v1.CommitPage?) is Some(_),
  )
}

///|
test "wire example for CommitSummary" {
  check_fixture(
    (
      #|{"sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","subject":"example","author":"example","date":"2026-12-16T08:00:00Z"}
    ),
    value => (decode(value) : @v1.CommitSummary?) is Some(_),
  )
}

///|
test "wire example for CurrentUserResponse" {
  check_fixture(
    (
      #|{"id":"1","username":"alice","display_name":"Alice"}
    ),
    value => (decode(value) : @v1.CurrentUserResponse?) is Some(_),
  )
}

///|
test "wire example for Delivery" {
  check_fixture(
    (
      #|{"id":"1","event_id":"1","event":"example","status":"pending","attempts":"0","response_code":null,"error":"example","created_at":"2026-12-16T08:00:00Z","next_attempt_at":"2026-12-16T08:00:00Z"}
    ),
    value => (decode(value) : @v1.Delivery?) is Some(_),
  )
}

///|
test "wire example for DeliveryAttempt" {
  check_fixture(
    (
      #|{"attempt":"1","response_code":null,"error":"example","started_at":"2026-12-16T08:00:00Z","completed_at":null}
    ),
    value => (decode(value) : @v1.DeliveryAttempt?) is Some(_),
  )
}

///|
test "wire example for DeliveryDetail" {
  check_fixture(
    (
      #|{"payload":"{}","attempts":[]}
    ),
    value => (decode(value) : @v1.DeliveryDetail?) is Some(_),
  )
}

///|
test "wire example for DeploymentEnvironment" {
  check_fixture(
    (
      #|{"id":"1","name":"demo","version":"1","reviewers":[],"variables":[],"secrets":{}}
    ),
    value => (decode(value) : @v1.DeploymentEnvironment?) is Some(_),
  )
}

///|
test "wire example for DeploymentReviewRequest" {
  check_fixture(
    (
      #|{"environment_id":"1","policy_version":"1","decision":"approved"}
    ),
    value => (decode(value) : @v1.DeploymentReviewRequest?) is Some(_),
  )
}

///|
test "wire example for DiffMetadata" {
  check_fixture(
    (
      #|{"source_sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","target_sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","target":"main","comparison":"all","base_sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","head_sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","commit_sha":null,"parent_count":1}
    ),
    value => (decode(value) : @v1.DiffMetadata?) is Some(_),
  )
}

///|
test "wire example for DiscussionDetail" {
  check_fixture(
    (
      #|{"id":"1","resolved":false,"state_version":"1","root":{"id":"1","actor_id":null,"actor":"example","kind":"comment","body":"","body_truncated":false,"version":"1","created_at":"2026-12-16T08:00:00Z","discussion_id":null},"state_actor":"","state_changed_at":"","can_resolve":false,"anchor":null,"replies":[],"reply_count":"0"}
    ),
    value => (decode(value) : @v1.DiscussionDetail?) is Some(_),
  )
}

///|
test "wire example for DiscussionMutationResult" {
  check_fixture(
    (
      #|{"discussion_id":"1","reply_id":null,"resolved":false,"state_version":"1"}
    ),
    value => (decode(value) : @v1.DiscussionMutationResult?) is Some(_),
  )
}

///|
test "wire example for DiscussionPage" {
  check_fixture(
    (
      #|{"discussion":{"id":"1","resolved":false,"state_version":"1","root":{"id":"1","actor_id":null,"actor":"example","kind":"comment","body":"","body_truncated":false,"version":"1","created_at":"2026-12-16T08:00:00Z","discussion_id":null},"state_actor":"","state_changed_at":"","can_resolve":false,"anchor":null,"replies":[],"reply_count":"0"},"has_more":false}
    ),
    value => (decode(value) : @v1.DiscussionPage?) is Some(_),
  )
}

///|
test "wire example for DiscussionReply" {
  check_fixture(
    (
      #|{"discussion":"1","body":""}
    ),
    value => (decode(value) : @v1.DiscussionReply?) is Some(_),
  )
}

///|
test "wire example for DiscussionSummary" {
  check_fixture(
    (
      #|{"id":"1","resolved":false,"state_version":"1","root":{"id":"1","actor_id":null,"actor":"example","kind":"comment","body":"","body_truncated":false,"version":"1","created_at":"2026-12-16T08:00:00Z","discussion_id":null},"replies":[],"reply_count":"0"}
    ),
    value => (decode(value) : @v1.DiscussionSummary?) is Some(_),
  )
}

///|
test "wire example for EnvironmentVariable" {
  check_fixture(
    (
      #|{"name":"demo","value":"","version":"1"}
    ),
    value => (decode(value) : @v1.EnvironmentVariable?) is Some(_),
  )
}

///|
test "wire example for Hook" {
  check_fixture(
    (
      #|{"id":"1","url":"https://example.org","active":false,"events":[],"version":"1"}
    ),
    value => (decode(value) : @v1.Hook?) is Some(_),
  )
}

///|
test "wire example for HostCheck" {
  check_fixture(
    (
      #|{"challenge":"example","fingerprints":[]}
    ),
    value => (decode(value) : @v1.HostCheck?) is Some(_),
  )
}

///|
test "wire example for InboxPage" {
  check_fixture(
    (
      #|{"unread":"0","has_more":false,"items":[]}
    ),
    value => (decode(value) : @v1.InboxPage?) is Some(_),
  )
}

///|
test "wire example for IssuedRepositoryToken" {
  check_fixture(
    (
      #|{"id":"1","repository":"alice/demo","permission":"read","expires_at":"2026-12-16T08:00:00Z","token":"fixture"}
    ),
    value => (decode(value) : @v1.IssuedRepositoryToken[String]?) is Some(_),
  )
}

///|
test "wire example for LogPage" {
  check_fixture(
    (
      #|{"chunks":[],"next_cursor":"0","has_more":false,"complete":false}
    ),
    value => (decode(value) : @v1.LogPage?) is Some(_),
  )
}

///|
test "wire example for MergeCheck" {
  check_fixture(
    (
      #|{"workflow":"ci.yml","candidate_sha":null,"required":false,"status":"pending","conclusion":null,"run_number":null,"error":null}
    ),
    value => (decode(value) : @v1.MergeCheck?) is Some(_),
  )
}

///|
test "wire example for MergeChecksResponse" {
  check_fixture(
    (
      #|{"head":{"ref":"topic","sha":null},"base":{"ref":"main","sha":null},"candidate_sha":null,"checks":[],"merge_readiness":{"status":"ready"}}
    ),
    value => (decode(value) : @v1.MergeChecksResponse?) is Some(_),
  )
}

///|
test "wire example for MergeQueue" {
  check_fixture(
    (
      #|{"branch":"main","items":[]}
    ),
    value => (decode(value) : @v1.MergeQueue?) is Some(_),
  )
}

///|
test "wire example for MergeQueuePolicy" {
  check_fixture(
    (
      #|{"merge_method":"merge","build_concurrency":"1","timeout_minutes":"1","minimum_batch":"1","maximum_batch":"1","batch_wait_minutes":"0","only_passing":false}
    ),
    value => (decode(value) : @v1.MergeQueuePolicy?) is Some(_),
  )
}

///|
test "wire example for MergeRequestAction" {
  check_fixture(
    (
      #|{"sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","target":"main","merge_base_sha":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","check_generation":"2","edit_version":"1"}
    ),
    value => (decode(value) : @v1.MergeRequestAction?) is Some(_),
  )
}

///|
test "wire example for MergeRequestEdit" {
  check_fixture(
    (
      #|{"edit_version":"1","title":"Example","description":"","target":"main"}
    ),
    value => (decode(value) : @v1.MergeRequestEdit?) is Some(_),
    optional=["title", "description", "target"],
  )
}

///|
test "wire example for Mirror" {
  check_fixture(
    (
      #|{"id":"1","version":"1","url":"https://example.org","branch":null,"active":false,"force_push":false,"prune":false,"public_key":"example","fingerprints":[],"host_check":null,"status":"pending","attempts":"0","error":"example","last_success_at":null,"next_attempt_at":"2026-12-16T08:00:00Z"}
    ),
    value => (decode(value) : @v1.Mirror?) is Some(_),
  )
}

///|
test "wire example for MirrorAttempt" {
  check_fixture(
    (
      #|{"status":"pending","error":"example","started_at":"2026-12-16T08:00:00Z","completed_at":null}
    ),
    value => (decode(value) : @v1.MirrorAttempt?) is Some(_),
  )
}

///|
test "wire example for Notification" {
  check_fixture(
    (
      #|{"id":"1","repository":"alice/demo","number":"1","title":"Example","kind":"comment","read":false,"discussion_id":null,"comment_id":null,"url":"https://example.org"}
    ),
    value => (decode(value) : @v1.Notification?) is Some(_),
  )
}

///|
test "wire example for QueueItem" {
  check_fixture(
    (
      #|{"id":"1","number":"1","title":"Example","state":"pending","candidate_sha":"example","run_numbers":[]}
    ),
    value => (decode(value) : @v1.QueueItem?) is Some(_),
  )
}

///|
test "wire example for Release" {
  check_fixture(
    (
      #|{"id":"1","tag":"v1","commit_sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","title":"Example","body":"","draft":false,"prerelease":false,"revision":"1","author":"example","created_at":"2026-12-16T08:00:00Z","published_at":null,"web_url":"example","assets":[]}
    ),
    value => (decode(value) : @v1.Release?) is Some(_),
  )
}

///|
test "wire example for ReleaseAsset" {
  check_fixture(
    (
      #|{"id":"1","release_id":"1","name":"demo","label":"example","size":"0","media_type":"example","digest":"example","created_at":"2026-12-16T08:00:00Z"}
    ),
    value => (decode(value) : @v1.ReleaseAsset?) is Some(_),
  )
}

///|
test "wire example for RepositoryFile" {
  check_fixture(
    (
      #|{"path":"a.txt","sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","size":"7","encoding":"utf-8","content":"example"}
    ),
    value => (decode(value) : @v1.RepositoryFile?) is Some(_),
  )
}

///|
test "wire example for RepositoryTokenMetadata" {
  check_fixture(
    (
      #|{"id":"1","repository":"alice/demo","permission":"read","expires_at":"2026-12-16T08:00:00Z"}
    ),
    value => (decode(value) : @v1.RepositoryTokenMetadata?) is Some(_),
  )
}

///|
test "wire example for RepositoryTree" {
  check_fixture(
    (
      #|{"sha":null,"path":"a.txt","items":[],"has_more":false}
    ),
    value => (decode(value) : @v1.RepositoryTree?) is Some(_),
  )
}

///|
test "wire example for RequestReviewer" {
  check_fixture(
    (
      #|{"reviewer":"1"}
    ),
    value => (decode(value) : @v1.RequestReviewer?) is Some(_),
  )
}

///|
test "wire example for RequestReviewInput" {
  check_fixture(
    (
      #|{"reviewer":"1"}
    ),
    value => (decode(value) : @v1.RequestReviewInput?) is Some(_),
    optional=["reviewer"],
  )
  check_fixture(
    (
      #|{"team_slug":"backend"}
    ),
    value => (decode(value) : @v1.RequestReviewInput?) is Some(_),
    optional=["team_slug"],
  )
}

///|
test "wire example for ReviewRequest" {
  check_fixture(
    (
      #|{"commit_id":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","merge_base_sha":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","target":"main","check_generation":"2","decision":"approved","body":""}
    ),
    value => (decode(value) : @v1.ReviewRequest?) is Some(_),
    optional=["body"],
  )
}

///|
test "wire example for RunIdentity" {
  check_fixture(
    (
      #|{"number":"1","run_id":"1","run_attempt":"1","workflow":"ci.yml","name":"demo","branch":"main","commit_sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","created_at":"2026-12-16T08:00:00Z"}
    ),
    value => (decode(value) : @v1.RunIdentity?) is Some(_),
  )
}

///|
test "wire example for Schedule" {
  check_fixture(
    (
      #|{"enabled":false,"last_error":null}
    ),
    value => (decode(value) : @v1.Schedule?) is Some(_),
  )
}

///|
test "wire example for SecretMetadata" {
  check_fixture(
    (
      #|{"name":"demo","branch":"main","workflow":"ci.yml","version":"1","created_at":"2026-12-16T08:00:00Z","updated_at":"2026-12-16T08:00:00Z"}
    ),
    value => (decode(value) : @v1.SecretMetadata?) is Some(_),
  )
}

///|
test "wire example for SshKeyResponse" {
  check_fixture(
    (
      #|{"id":"1","title":"Example","fingerprint":"example","created_at":"2026-12-16T08:00:00Z","last_used_at":null,"revoked_at":null}
    ),
    value => (decode(value) : @v1.SshKeyResponse?) is Some(_),
  )
}

///|
test "wire example for TreeEntry" {
  check_fixture(
    (
      #|{"name":"demo","type":"blob","sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}
    ),
    value => (decode(value) : @v1.TreeEntry?) is Some(_),
  )
}

///|
test "wire example for UserSummary" {
  check_fixture(
    (
      #|{"id":"1","display_name":"Alice"}
    ),
    value => (decode(value) : @v1.UserSummary?) is Some(_),
  )
}

///|
test "wire example for Variable" {
  check_fixture(
    (
      #|{"name":"demo","value":"","version":"1","created_at":"2026-12-16T08:00:00Z","updated_at":"2026-12-16T08:00:00Z"}
    ),
    value => (decode(value) : @v1.Variable?) is Some(_),
  )
}

///|
test "wire example for DiscussionAnchor" {
  let source =
    #|{"comparison":"all","commit_sha":null,"base_sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","head_sha":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","old_path":"a","new_path":"a","side":"new","start_line":"1","end_line":"3","context":"test","context_truncated":false}
  check_fixture(source, value => {
    (decode(value) : @v1.DiscussionAnchor?) is Some(_)
  })
}
