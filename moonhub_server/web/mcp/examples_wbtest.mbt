///|
fn[T : ToJson] encode_fixture(
  source : String,
  decode : (Json) -> T raise,
) -> Json raise {
  ToJson::to_json(decode(@json.parse(source)))
}

///|
/// Exercise the production encoders with independent wire samples.
fn Output::encoded_example(self : Output) -> Json raise {
  match self {
    CurrentUserResponse =>
      encode_fixture(
        (
          #|{"id":"1","username":"alice","display_name":"Alice"}
        ),
        value => (@json.from_json(value) : @v1.CurrentUserResponse),
      )
    RepositoryPage =>
      encode_fixture(
        (
          #|{"items":["alice/demo"],"has_more":false}
        ),
        value => (@json.from_json(value) : @v1.PageResponse[String]),
      )
    SshKeys =>
      encode_fixture(
        (
          #|{"items":[{"id":"1","title":"Example","fingerprint":"example","created_at":"2026-12-16T08:00:00Z","last_used_at":null,"revoked_at":null}]}
        ),
        value => (@json.from_json(value) : @v1.ListResponse[@v1.SshKeyResponse]),
      )
    KeyCreated =>
      encode_fixture(
        (
          #|{"id":"2","title":"laptop","fingerprint":"SHA256:example"}
        ),
        value => (@json.from_json(value) : @v1.KeyCreated),
      )
    KeyRevoked =>
      encode_fixture(
        (
          #|{"id":"2","revoked":true}
        ),
        value => (@json.from_json(value) : @v1.KeyRevoked),
      )
    RepositoryResponse =>
      encode_fixture(
        (
          #|{"owner":"alice","name":"demo","full_name":"alice/demo","visibility":"private","state":"ready","default_branch":null,"clone_url":null}
        ),
        value => (@json.from_json(value) : @v1.RepositoryResponse),
      )
    BranchPage =>
      encode_fixture(
        (
          #|{"default_branch":null,"items":[{"name":"demo","sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}],"has_more":false}
        ),
        value => (@json.from_json(value) : @v1.BranchPage),
      )
    RepositoryTree =>
      encode_fixture(
        (
          #|{"sha":null,"path":"a.txt","items":[{"name":"demo","type":"blob","sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}],"has_more":false}
        ),
        value => (@json.from_json(value) : @v1.RepositoryTree),
      )
    RepositoryFile =>
      encode_fixture(
        (
          #|{"path":"a.txt","sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","size":"7","encoding":"utf-8","content":"example"}
        ),
        value => (@json.from_json(value) : @v1.RepositoryFile),
      )
    CommitPage =>
      encode_fixture(
        (
          #|{"sha":null,"items":[{"sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","subject":"example","author":"example","date":"2026-12-16T08:00:00Z"}],"has_more":false}
        ),
        value => (@json.from_json(value) : @v1.CommitPage),
      )
    BranchRules =>
      encode_fixture(
        (
          #|{"items":[{"branch":"main","required_approvals":"0","allow_self_approval":false,"dismiss_stale_approvals":true,"require_last_push_approval":false,"preserve_approvals_on_equivalent_rebase":false,"check_policy":"candidate","required_checks":[{"workflow":"ci","kind":"workflow"},{"workflow":"ci","kind":"job","name":"build"}],"merge_queue":{"merge_method":"merge","build_concurrency":"1","timeout_minutes":"1","minimum_batch":"1","maximum_batch":"1","batch_wait_minutes":"0","only_passing":false}}]}
        ),
        value => {
          (@json.from_json(value) : @v1.ListResponse[@v1.BranchProtection])
        },
      )
    ProtectionResult =>
      encode_fixture(
        (
          #|{"branch":"main","protected":true}
        ),
        value => (@json.from_json(value) : @v1.ProtectionResult),
      )
    MergeQueue =>
      encode_fixture(
        (
          #|{"branch":"main","items":[{"id":"1","number":"1","title":"Example","state":"pending","candidate_sha":"example","run_numbers":[]}]}
        ),
        value => (@json.from_json(value) : @v1.MergeQueue),
      )
    MergeRequestResponse =>
      encode_fixture(
        (
          #|{"number":"1","title":"Example","description":"","status":"open","author":{"id":"1","display_name":"Alice"},"assignee":null,"edit_version":"1","draft":false,"head":{"ref":"topic","sha":null},"base":{"ref":"main","sha":null},"comparison_state":"pending","merge_base_sha":null,"check_generation":"1","merged_sha":null,"merged_by":null,"merge_status":null,"merge_error":null,"linked_issue_number":null,"closing_issue_numbers":["2"]}
        ),
        value => (@json.from_json(value) : @v1.MergeRequestResponse),
      )
    MergeRequests =>
      encode_fixture(
        (
          #|{"items":[{"number":"1","title":"Example","description":"","status":"open","author":{"id":"1","display_name":"Alice"},"assignee":null,"edit_version":"1","draft":false,"head":{"ref":"topic","sha":null},"base":{"ref":"main","sha":null},"comparison_state":"pending","merge_base_sha":null,"check_generation":"1","merged_sha":null,"merged_by":null,"merge_status":null,"merge_error":null,"linked_issue_number":null,"closing_issue_numbers":["2"]}],"has_more":false}
        ),
        value => {
          (@json.from_json(value) : @v1.PageResponse[@v1.MergeRequestResponse])
        },
      )
    CompactMergeRequest =>
      encode_fixture(
        (
          #|{"mr":{"number":"1","title":"Example","description":"","status":"open","author":{"id":"1","display_name":"Alice"},"assignee":null,"edit_version":"1","draft":false,"head":{"ref":"topic","sha":null},"base":{"ref":"main","sha":null},"comparison_state":"pending","merge_base_sha":null,"check_generation":"1","merged_sha":null,"merged_by":null,"merge_status":null,"merge_error":null,"linked_issue_number":null,"closing_issue_numbers":["2"]},"activity":[{"id":"1","actor_id":null,"actor":"example","kind":"comment","body":"","body_truncated":false,"version":"1","created_at":"2026-12-16T08:00:00Z","discussion_id":null}],"checks":[{"workflow":"ci.yml","candidate_sha":null,"required":false,"status":"pending","conclusion":null,"run_number":null,"error":null}],"has_more":false}
        ),
        value => (@json.from_json(value) : @v1.CompactMergeRequest),
      )
    PatchDiff =>
      encode_fixture(
        (
          #|{"source_sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","target_sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","target":"main","comparison":"all","base_sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","head_sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","commit_sha":null,"parent_count":1,"patch":"example"}
        ),
        value => (@json.from_json(value) : @v1.DiffResponse[@v1.PatchContent]),
      )
    MergeCommits =>
      encode_fixture(
        (
          #|{"source_sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","target_sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","target":"main","comparison":"all","base_sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","head_sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","commit_sha":null,"parent_count":1,"items":[],"has_more":false}
        ),
        value => {
          (
            @json.from_json(value) :
            @v1.DiffResponse[@v1.PageResponse[@v1.CommitSummary]])
        },
      )
    DiffManifest =>
      encode_fixture(
        (
          #|{"source_sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","target_sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","target":"main","comparison":"all","base_sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","head_sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","commit_sha":null,"parent_count":1,"protocol":"moonhub-diff/1","engine":"test","comparison_id":"abc","page":1,"has_more":false,"files":[{"id":"f","status":"A","old_path":"","new_path":"test","old_mode":"","new_mode":"100644","old_blob":"","new_blob":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}]}
        ),
        value => {
          (@json.from_json(value) : @v1.DiffResponse[@gitops.DiffManifest])
        },
      )
    FileDiff =>
      encode_fixture(
        (
          #|{"source_sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","target_sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","target":"main","comparison":"all","base_sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","head_sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","commit_sha":null,"parent_count":1,"protocol":"moonhub-diff/1","engine":"test","comparison_id":"abc","document_id":"doc","file":{"id":"f","status":"A","old_path":"","new_path":"test","old_mode":"","new_mode":"100644","old_blob":"","new_blob":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"},"options":{"mode":"lexical","ignore_comments":true,"ignore_tests":true},"document":null,"error":"unavailable"}
        ),
        value => (@json.from_json(value) : @v1.DiffResponse[@gitops.FileDiff]),
      )
    MergeChecksResponse =>
      encode_fixture(
        (
          #|{"head":{"ref":"topic","sha":null},"base":{"ref":"main","sha":null},"candidate_sha":null,"checks":[{"workflow":"ci.yml","candidate_sha":null,"required":false,"status":"pending","conclusion":null,"run_number":null,"error":null}],"merge_readiness":{"status":"ready"}}
        ),
        value => (@json.from_json(value) : @v1.MergeChecksResponse),
      )
    MergeStackResponse =>
      encode_fixture(
        (
          #|{"base_branch":"main","current_index":1,"has_cycle":false,"has_fork":false,"truncated":false,"items":[{"number":"1","title":"Base","source_branch":"feat-a","target_branch":"main","draft":false,"current":false,"depth":0,"approvals":"1","requested_changes":"0","checks":"success","in_queue":false},{"number":"2","title":"Top","source_branch":"feat-b","target_branch":"feat-a","draft":true,"current":true,"depth":1,"approvals":"0","requested_changes":"0","checks":"","in_queue":false}]}
        ),
        value => (@json.from_json(value) : @v1.MergeStackResponse),
      )
    CheckTimeout =>
      ToJson::to_json(@v1.WaitResult::{
        status: "timed_out",
        result: (@v1.Nullable(None) : @v1.Nullable[@v1.MergeChecksResponse]),
      })
    RunTimeout =>
      ToJson::to_json(@v1.WaitResult::{
        status: "timed_out",
        result: (@v1.Nullable(None) : @v1.Nullable[@v1.RunObservation]),
      })
    WaitChecks =>
      encode_fixture(
        (
          #|{"status":"ready","result":{"head":{"ref":"topic","sha":null},"base":{"ref":"main","sha":null},"candidate_sha":null,"checks":[{"workflow":"ci.yml","candidate_sha":null,"required":false,"status":"pending","conclusion":null,"run_number":null,"error":null}],"merge_readiness":{"status":"ready"}}}
        ),
        value => {
          (@json.from_json(value) : @v1.WaitResult[@v1.MergeChecksResponse])
        },
      )
    Discussions =>
      encode_fixture(
        (
          #|{"items":[{"id":"1","resolved":false,"state_version":"1","root":{"id":"1","actor_id":null,"actor":"example","kind":"comment","body":"","body_truncated":false,"version":"1","created_at":"2026-12-16T08:00:00Z","discussion_id":null},"state_actor":"","state_changed_at":"","can_resolve":false,"anchor":{"comparison":"all","commit_sha":null,"base_sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","head_sha":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","old_path":"a","new_path":"a","side":"new","start_line":"1","end_line":"3","context":"test","context_truncated":false},"replies":[{"id":"1","actor_id":null,"actor":"example","kind":"comment","body":"","body_truncated":false,"version":"1","created_at":"2026-12-16T08:00:00Z","discussion_id":null}],"reply_count":"0"}],"has_more":false}
        ),
        value => {
          (@json.from_json(value) : @v1.PageResponse[@v1.DiscussionDetail])
        },
      )
    DiscussionPage =>
      encode_fixture(
        (
          #|{"discussion":{"id":"1","resolved":false,"state_version":"1","root":{"id":"1","actor_id":null,"actor":"example","kind":"comment","body":"","body_truncated":false,"version":"1","created_at":"2026-12-16T08:00:00Z","discussion_id":null},"state_actor":"","state_changed_at":"","can_resolve":false,"anchor":null,"replies":[],"reply_count":"0"},"has_more":false}
        ),
        value => (@json.from_json(value) : @v1.DiscussionPage),
      )
    Issues =>
      encode_fixture(
        (
          #|{"items":[{"number":"1","title":"Example","description":"","status":"open","author":{"id":"1","display_name":"Alice"},"assignee":null,"edit_version":"1","updated_at":"today"}],"has_more":false}
        ),
        value => (@json.from_json(value) : @v1.PageResponse[@v1.IssueResponse]),
      )
    IssueDetail =>
      encode_fixture(
        (
          #|{"issue":{"number":"1","title":"Example","description":"","status":"open","author":{"id":"1","display_name":"Alice"},"assignee":null,"edit_version":"1","updated_at":"today"},"activity":[{"actor":"Alice","kind":"comment","body":"hello","created_at":"today"}],"has_more":false}
        ),
        value => (@json.from_json(value) : @v1.IssueDetail),
      )
    Runs =>
      encode_fixture(
        (
          #|{"items":[{"number":"1","run_id":"1","run_attempt":"1","workflow":"ci.yml","name":"demo","branch":"main","commit_sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","created_at":"2026-12-16T08:00:00Z","status":"queued","conclusion":null,"context":{"repository":"alice/demo","sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","event_name":"push","head_ref":"main","base_ref":"","inputs":{},"variables":{}}}],"has_more":false}
        ),
        value => (@json.from_json(value) : @v1.PageResponse[@v1.RunResponse]),
      )
    CompactRunDetail =>
      encode_fixture(
        (
          #|{"run":{"number":"1","run_id":"1","run_attempt":"1","workflow":"ci.yml","name":"demo","branch":"main","commit_sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","created_at":"2026-12-16T08:00:00Z","status":"queued","conclusion":null},"jobs":[{"key":"test","status":"queued","conclusion":null,"actual_conclusion":null,"attempt_id":null,"reused_from":null}]}
        ),
        value => (@json.from_json(value) : @v1.CompactRunDetail),
      )
    WatchRun =>
      encode_fixture(
        (
          #|{"status":"blocked","result":{"run":{"number":"1","run_id":"1","run_attempt":"1","workflow":"ci.yml","name":"demo","branch":"main","commit_sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","created_at":"2026-12-16T08:00:00Z","status":"queued","conclusion":null,"context":{"repository":"alice/demo","sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","event_name":"push","head_ref":"main","base_ref":"","inputs":{},"variables":{}}},"deployments":[{"job_id":"1","job_key":"publish","environment_id":"1","name":"prod","url":"","policy_version":"2","state":"cancelled","can_review":false,"reviews":[{"actor_id":null,"decision":"cancelled","policy_version":"2","created_at":"today"}]}]}}
        ),
        value => (@json.from_json(value) : @v1.WaitResult[@v1.RunObservation]),
      )
    LogPage =>
      encode_fixture(
        (
          #|{"chunks":[{"id":"1","step":"build","stream":"stdout","text":"ok"}],"next_cursor":"0","has_more":false,"complete":false}
        ),
        value => (@json.from_json(value) : @v1.LogPage),
      )
    RunAcceptanceReports =>
      encode_fixture(
        (
          #|{"run_number":"1","commit_sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","reports":[{"attempt_id":"10","job_id":"2","job_key":"verify","job_name":"Verify","job_status":"completed","job_conclusion":"failure","step_id":"check","version":1,"suite":"office.export","profile":"linux-x64.v1","candidate_sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","baseline_sha":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","summary_status":"fail","created_at":"2026-12-31T00:00:00Z","checks":[{"id":"page3.changed-pixels","kind":"metric","status":"fail","unit":"pixels","value":124,"baseline":80,"measured":44,"basis":"delta","op":"lte","target":20,"evidence":[{"artifact_id":"731","label":"diff","available":true,"download_path":"/alice/demo/actions/runs/1/artifacts/731"}]}]}]}
        ),
        value => (@json.from_json(value) : @v1.RunAcceptanceReports),
      )
    RunReportsResponse =>
      encode_fixture(
        (
          #|{"run_number":"1","commit_sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","jobs":[{"attempt_id":"10","job_id":"2","job_key":"check","job_name":"MoonBit Check","job_status":"completed","job_conclusion":"failure","truncated":false,"steps":[{"step_id":"check","summary":"1 error","annotations":[{"file":"src/main.mbt","start_line":12,"end_line":12,"start_column":5,"end_column":9,"level":"error","title":"Error [4014]","message":"Expr Type Mismatch"}]}]}]}
        ),
        value => (@json.from_json(value) : @v1.RunReportsResponse),
      )
    InboxPage =>
      encode_fixture(
        (
          #|{"unread":"0","has_more":false,"items":[{"id":"1","repository":"alice/demo","number":"1","title":"Example","kind":"comment","read":false,"discussion_id":null,"comment_id":null,"url":"https://example.org"}]}
        ),
        value => (@json.from_json(value) : @v1.InboxPage),
      )
    NotificationLink =>
      encode_fixture(
        (
          #|{"url":"/issue"}
        ),
        value => (@json.from_json(value) : @v1.NotificationLink),
      )
    IssueResponse =>
      encode_fixture(
        (
          #|{"number":"1","title":"Example","description":"","status":"open","author":{"id":"1","display_name":"Alice"},"assignee":null,"edit_version":"1","updated_at":"today"}
        ),
        value => (@json.from_json(value) : @v1.IssueResponse),
      )
    DiscussionMutationResult =>
      encode_fixture(
        (
          #|{"discussion_id":"1","reply_id":null,"resolved":false,"state_version":"1"}
        ),
        value => (@json.from_json(value) : @v1.DiscussionMutationResult),
      )
    Variables =>
      encode_fixture(
        (
          #|{"items":[{"name":"demo","value":"","version":"1","created_at":"2026-12-16T08:00:00Z","updated_at":"2026-12-16T08:00:00Z"}]}
        ),
        value => (@json.from_json(value) : @v1.ListResponse[@v1.Variable]),
      )
    Variable =>
      encode_fixture(
        (
          #|{"name":"demo","value":"","version":"1","created_at":"2026-12-16T08:00:00Z","updated_at":"2026-12-16T08:00:00Z"}
        ),
        value => (@json.from_json(value) : @v1.Variable),
      )
    Acknowledgement =>
      encode_fixture(
        (
          #|{"ok":true}
        ),
        value => (@json.from_json(value) : @v1.Acknowledgement),
      )
    RunResponse =>
      encode_fixture(
        (
          #|{"number":"1","run_id":"1","run_attempt":"1","workflow":"ci.yml","name":"demo","branch":"main","commit_sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","created_at":"2026-12-16T08:00:00Z","status":"queued","conclusion":null,"context":{"repository":"alice/demo","sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","event_name":"push","head_ref":"main","base_ref":"","inputs":{},"variables":{}}}
        ),
        value => (@json.from_json(value) : @v1.RunResponse),
      )
    Orgs =>
      encode_fixture(
        (
          #|{"items":[{"id":"1","name_key":"acme","display_name":"Acme","kind":"org","default_repo_permission":"write","member_count":"2","repository_count":"1","role":"owner"}]}
        ),
        value => (@json.from_json(value) : @v1.ListResponse[@v1.OrgSummary]),
      )
    OrgSummary =>
      encode_fixture(
        (
          #|{"id":"1","name_key":"acme","display_name":"Acme","kind":"org","default_repo_permission":"write","member_count":"2","repository_count":"1"}
        ),
        value => (@json.from_json(value) : @v1.OrgSummary),
      )
    OrgMembers =>
      encode_fixture(
        (
          #|{"items":[{"user_id":"1","name_key":"alice","display_name":"Alice","role":"owner"}]}
        ),
        value => (@json.from_json(value) : @v1.ListResponse[@v1.OrgMember]),
      )
    OrgMember =>
      encode_fixture(
        (
          #|{"user_id":"1","name_key":"alice","display_name":"Alice","role":"owner"}
        ),
        value => (@json.from_json(value) : @v1.OrgMember),
      )
    OrgTeams =>
      encode_fixture(
        (
          #|{"items":[{"id":"1","slug":"compiler","display_name":"Compiler","description":"Compiler team","member_count":"2","repository_count":"1","created_at":"2026-12-16T08:00:00Z","updated_at":"2026-12-16T08:00:00Z"}]}
        ),
        value => (@json.from_json(value) : @v1.ListResponse[@v1.OrgTeamSummary]),
      )
    OrgTeam =>
      encode_fixture(
        (
          #|{"id":"1","slug":"compiler","display_name":"Compiler","description":"Compiler team","member_count":"2","repository_count":"1","created_at":"2026-12-16T08:00:00Z","updated_at":"2026-12-16T08:00:00Z"}
        ),
        value => (@json.from_json(value) : @v1.OrgTeamSummary),
      )
    OrgTeamMembers =>
      encode_fixture(
        (
          #|{"items":[{"user_id":"1","name_key":"alice","display_name":"Alice","role":"maintainer","created_at":"2026-12-16T08:00:00Z"}]}
        ),
        value => (@json.from_json(value) : @v1.ListResponse[@v1.OrgTeamMember]),
      )
    OrgTeamMember =>
      encode_fixture(
        (
          #|{"user_id":"1","name_key":"alice","display_name":"Alice","role":"maintainer","created_at":"2026-12-16T08:00:00Z"}
        ),
        value => (@json.from_json(value) : @v1.OrgTeamMember),
      )
    OrgTeamRepos =>
      encode_fixture(
        (
          #|{"items":[{"repository_id":"1","name":"demo","visibility":"private","role":"write","created_at":"2026-12-16T08:00:00Z"}]}
        ),
        value => {
          (@json.from_json(value) : @v1.ListResponse[@v1.OrgTeamRepository])
        },
      )
    OrgTeamRepo =>
      encode_fixture(
        (
          #|{"repository_id":"1","name":"demo","visibility":"private","role":"write","created_at":"2026-12-16T08:00:00Z"}
        ),
        value => (@json.from_json(value) : @v1.OrgTeamRepository),
      )
    Collaborators =>
      encode_fixture(
        (
          #|{"items":[{"username":"bob","display_name":"Bob","role":"write","created_at":"2026-12-16 08:00:00"}]}
        ),
        value => {
          (@json.from_json(value) : @v1.ListResponse[@v1.RepositoryCollaborator])
        },
      )
    Collaborator =>
      encode_fixture(
        (
          #|{"username":"bob","display_name":"Bob","role":"write","created_at":"2026-12-16 08:00:00"}
        ),
        value => (@json.from_json(value) : @v1.RepositoryCollaborator),
      )
  }
}
