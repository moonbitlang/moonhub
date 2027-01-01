///|
priv enum Output {
  CurrentUserResponse
  RepositoryPage
  SshKeys
  KeyCreated
  KeyRevoked
  RepositoryResponse
  BranchPage
  RepositoryTree
  RepositoryFile
  CommitPage
  BranchRules
  ProtectionResult
  MergeQueue
  MergeRequestResponse
  MergeRequests
  CompactMergeRequest
  PatchDiff
  MergeCommits
  DiffManifest
  FileDiff
  MergeChecksResponse
  MergeStackResponse
  WaitChecks
  CheckTimeout
  RunTimeout
  Discussions
  DiscussionPage
  Issues
  IssueDetail
  Runs
  CompactRunDetail
  WatchRun
  LogPage
  RunAcceptanceReports
  RunReportsResponse
  InboxPage
  NotificationLink
  IssueResponse
  DiscussionMutationResult
  Variables
  Variable
  Acknowledgement
  RunResponse
  Orgs
  OrgSummary
  OrgMembers
  OrgMember
  OrgTeams
  OrgTeam
  OrgTeamMembers
  OrgTeamMember
  OrgTeamRepos
  OrgTeamRepo
  Collaborators
  Collaborator
}

///|
/// Every declared property is required unless the wire type omits it.
fn record_schema(
  fields : Map[String, JsonSchema],
  optional~ : Array[String] = [],
) -> JsonSchema {
  let required = fields.keys().filter(k => !optional.contains(k)).collect()
  {
    ..empty_schema,
    kind: Some(Single("object")),
    properties: Some(fields),
    required: Some(required),
  }
}

///|
fn array_schema(item : JsonSchema) -> JsonSchema {
  { ..empty_schema, kind: Some(Single("array")), items: Some(item), }
}

///|
fn nullable_schema(item : JsonSchema) -> JsonSchema {
  {
    ..empty_schema,
    alternatives: Some([item, { ..empty_schema, kind: Some(Single("null")), }]),
  }
}

///|
fn list_schema(item : JsonSchema) -> JsonSchema {
  record_schema({ "items": array_schema(item) })
}

///|
fn page_schema(item : JsonSchema) -> JsonSchema {
  record_schema({ "items": array_schema(item), "has_more": boolean_schema })
}

///|
let text_schema : JsonSchema = { ..empty_schema, kind: Some(Single("string")), }

///|
let boolean_schema : JsonSchema = {
  ..empty_schema,
  kind: Some(Single("boolean")),
}

///|
let integer_schema : JsonSchema = {
  ..empty_schema,
  kind: Some(Single("integer")),
}

///|
let number_schema : JsonSchema = {
  ..empty_schema,
  kind: Some(Single("number")),
}

///|
fn user_summary_schema() -> JsonSchema {
  record_schema({ "id": text_schema, "display_name": text_schema })
}

///|
fn comment_schema() -> JsonSchema {
  let s = text_schema
  let n = nullable_schema(s)
  record_schema({
    "id": s,
    "actor_id": n,
    "actor": s,
    "kind": s,
    "body": s,
    "body_truncated": boolean_schema,
    "version": s,
    "created_at": s,
    "discussion_id": n,
  })
}

///|
fn discussion_schema() -> JsonSchema {
  let s = text_schema
  let b = boolean_schema
  let anchor = record_schema({
    "comparison": s,
    "commit_sha": nullable_schema(s),
    "base_sha": s,
    "head_sha": s,
    "old_path": s,
    "new_path": s,
    "side": s,
    "start_line": s,
    "end_line": s,
    "context": s,
    "context_truncated": b,
  })
  record_schema({
    "id": s,
    "state_version": s,
    "state_actor": s,
    "state_changed_at": s,
    "can_resolve": b,
    "resolved": b,
    "anchor": nullable_schema(anchor),
    "root": comment_schema(),
    "replies": array_schema(comment_schema()),
    "reply_count": s,
  })
}

///|
fn checks_schema() -> JsonSchema {
  let s = text_schema
  let n = nullable_schema(s)
  array_schema(
    record_schema({
      "workflow": s,
      "candidate_sha": n,
      "required": boolean_schema,
      "status": s,
      "conclusion": n,
      "run_number": n,
      "error": n,
    }),
  )
}

///|
fn run_schema(compact~ : Bool = false) -> JsonSchema {
  let s = text_schema
  let fields : Map[String, JsonSchema] = {
    "number": s,
    "run_id": s,
    "run_attempt": s,
    "workflow": s,
    "name": s,
    "branch": s,
    "commit_sha": s,
    "created_at": s,
    "status": s,
    "conclusion": nullable_schema(s),
  }
  if !compact {
    fields["context"] = nullable_schema(
      record_schema(
        {
          "repository": s,
          "sha": s,
          "event_name": s,
          "head_ref": s,
          "base_ref": s,
          "inputs": { ..empty_schema, kind: Some(Single("object")), },
          "variables": {
            ..empty_schema,
            kind: Some(Single("object")),
            additional: Some(Values(s)),
          },
          "event": { ..empty_schema, kind: Some(Single("object")), },
          "release_tag": s,
        },
        optional=["event", "release_tag"],
      ),
    )
  }
  record_schema(fields)
}

///|
fn observation_schema() -> JsonSchema {
  let s = text_schema
  let review = record_schema({
    "actor_id": nullable_schema(s),
    "decision": s,
    "policy_version": s,
    "created_at": s,
  })
  let deployment = record_schema({
    "job_id": s,
    "job_key": s,
    "environment_id": s,
    "name": s,
    "url": s,
    "policy_version": s,
    "state": s,
    "can_review": boolean_schema,
    "reviews": array_schema(review),
  })
  record_schema({ "run": run_schema(), "deployments": array_schema(deployment) })
}

///|
fn branch_rule_schema() -> JsonSchema {
  let s = text_schema
  let b = boolean_schema
  let policy = record_schema(
    {
      "merge_method": s,
      "build_concurrency": s,
      "timeout_minutes": s,
      "minimum_batch": s,
      "maximum_batch": s,
      "batch_wait_minutes": s,
      "only_passing": b,
      "queue_mode": {
        ..empty_schema,
        choices: Some(["speculative", "batched"]),
      },
    },
    optional=["queue_mode"],
  )
  let workflow = record_schema({
    "kind": { ..empty_schema, choices: Some(["workflow"]), },
    "workflow": s,
  })
  let named = record_schema({
    "kind": { ..empty_schema, choices: Some(["job", "check"]), },
    "workflow": s,
    "name": s,
  })
  record_schema({
    "branch": s,
    "required_approvals": s,
    "allow_self_approval": b,
    "dismiss_stale_approvals": b,
    "require_last_push_approval": b,
    "preserve_approvals_on_equivalent_rebase": b,
    "check_policy": {
      ..empty_schema,
      choices: Some(["candidate", "strict", "loose"]),
    },
    "required_checks": array_schema({
      ..empty_schema,
      alternatives: Some([workflow, named]),
    }),
    "merge_queue": nullable_schema(policy),
  })
}

///|
fn Output::schema(self : Output) -> JsonSchema {
  let s = text_schema
  let b = boolean_schema
  let n = nullable_schema(s)
  match self {
    CurrentUserResponse =>
      record_schema({ "id": s, "username": s, "display_name": s })
    RepositoryPage => page_schema(s)
    SshKeys =>
      list_schema(
        record_schema({
          "id": s,
          "title": s,
          "fingerprint": s,
          "created_at": s,
          "last_used_at": n,
          "revoked_at": n,
        }),
      )
    KeyCreated => record_schema({ "id": s, "title": s, "fingerprint": s })
    KeyRevoked => record_schema({ "id": s, "revoked": b })
    RepositoryResponse =>
      record_schema({
        "owner": s,
        "name": s,
        "full_name": s,
        "visibility": s,
        "state": s,
        "default_branch": n,
        "clone_url": n,
      })
    BranchPage =>
      record_schema({
        "default_branch": n,
        "items": array_schema(record_schema({ "name": s, "sha": s })),
        "has_more": b,
      })
    RepositoryTree =>
      record_schema({
        "sha": n,
        "path": s,
        "items": array_schema(record_schema({ "name": s, "type": s, "sha": s })),
        "has_more": b,
      })
    RepositoryFile =>
      record_schema({
        "path": s,
        "sha": s,
        "size": s,
        "encoding": s,
        "content": s,
      })
    CommitPage =>
      record_schema({
        "sha": n,
        "items": array_schema(
          record_schema({ "sha": s, "subject": s, "author": s, "date": s }),
        ),
        "has_more": b,
      })
    BranchRules => list_schema(branch_rule_schema())
    ProtectionResult => record_schema({ "branch": s, "protected": b })
    MergeQueue =>
      record_schema({
        "branch": s,
        "items": array_schema(
          record_schema({
            "id": s,
            "number": s,
            "title": s,
            "state": s,
            "candidate_sha": s,
            "run_numbers": array_schema(s),
          }),
        ),
      })
    MergeRequestResponse =>
      record_schema({
        "number": s,
        "title": s,
        "description": s,
        "author": user_summary_schema(),
        "assignee": nullable_schema(user_summary_schema()),
        "head": record_schema({ "ref": s, "sha": n }),
        "base": record_schema({ "ref": s, "sha": n }),
        "merge_base_sha": n,
        "comparison_state": s,
        "check_generation": s,
        "draft": b,
        "status": s,
        "edit_version": s,
        "merged_sha": n,
        "merged_by": nullable_schema(user_summary_schema()),
        "merge_status": n,
        "merge_error": n,
        "linked_issue_number": n,
        "closing_issue_numbers": array_schema(s),
      })
    MergeRequests => page_schema(Output::MergeRequestResponse.schema())
    CompactMergeRequest =>
      record_schema({
        "mr": Output::MergeRequestResponse.schema(),
        "activity": array_schema(comment_schema()),
        "checks": checks_schema(),
        "has_more": b,
      })
    MergeCommits =>
      diff_schema({
        "items": array_schema(
          record_schema({ "sha": s, "subject": s, "author": s, "date": s }),
        ),
        "has_more": b,
      })
    PatchDiff => diff_schema({ "patch": s })
    DiffManifest => manifest_schema()
    FileDiff => file_document_schema()
    MergeChecksResponse => {
      let ready = record_schema({
        "status": { ..empty_schema, choices: Some(["ready"]), },
      })
      let reason = record_schema({
        "status": { ..empty_schema, choices: Some(["waiting", "blocked"]), },
        "code": s,
        "message": s,
      })
      let annotation = record_schema({
        "workflow": s,
        "run_number": s,
        "job_id": s,
        "job_name": s,
        "step_id": s,
        "file": s,
        "start_line": integer_schema,
        "end_line": integer_schema,
        "start_column": integer_schema,
        "end_column": integer_schema,
        "level": {
          ..empty_schema,
          choices: Some(["error", "warning", "notice"]),
        },
        "title": s,
        "message": s,
      })
      let deployment = record_schema({
        "environment": s,
        "url": s,
        "state": s,
        "job_id": s,
        "job_key": s,
        "run_number": s,
        "candidate_sha": s,
      })
      record_schema(
        {
          "head": record_schema({ "ref": s, "sha": n }),
          "base": record_schema({ "ref": s, "sha": n }),
          "candidate_sha": n,
          "checks": checks_schema(),
          "merge_readiness": {
            ..empty_schema,
            alternatives: Some([ready, reason]),
          },
          "annotations": array_schema(annotation),
          "deployments": array_schema(deployment),
        },
        optional=["annotations", "deployments"],
      )
    }
    MergeStackResponse =>
      record_schema({
        "base_branch": s,
        "current_index": integer_schema,
        "has_cycle": b,
        "has_fork": b,
        "truncated": b,
        "items": array_schema(
          record_schema({
            "number": s,
            "title": s,
            "source_branch": s,
            "target_branch": s,
            "draft": b,
            "current": b,
            "depth": integer_schema,
            "approvals": s,
            "requested_changes": s,
            "checks": s,
            "in_queue": b,
          }),
        ),
      })
    CheckTimeout =>
      record_schema({
        "status": { ..empty_schema, choices: Some(["timed_out"]), },
        "result": nullable_schema(Output::MergeChecksResponse.schema()),
      })
    RunTimeout =>
      record_schema({
        "status": { ..empty_schema, choices: Some(["timed_out"]), },
        "result": nullable_schema(observation_schema()),
      })
    WaitChecks =>
      record_schema({
        "status": { ..empty_schema, choices: Some(["ready", "blocked"]), },
        "result": Output::MergeChecksResponse.schema(),
      })
    Discussions => page_schema(discussion_schema())
    DiscussionPage =>
      record_schema({ "discussion": discussion_schema(), "has_more": b })
    DiscussionMutationResult =>
      record_schema({
        "discussion_id": s,
        "reply_id": n,
        "resolved": b,
        "state_version": s,
      })
    Issues => page_schema(Output::IssueResponse.schema())
    IssueResponse =>
      record_schema({
        "number": s,
        "title": s,
        "description": s,
        "author": user_summary_schema(),
        "status": s,
        "assignee": nullable_schema(user_summary_schema()),
        "edit_version": s,
        "updated_at": s,
      })
    IssueDetail =>
      record_schema({
        "issue": Output::IssueResponse.schema(),
        "activity": array_schema(
          record_schema({ "actor": s, "kind": s, "body": s, "created_at": s }),
        ),
        "has_more": b,
      })
    Runs => page_schema(run_schema())
    RunResponse => run_schema()
    CompactRunDetail =>
      record_schema({
        "run": run_schema(compact=true),
        "jobs": array_schema(
          record_schema({
            "key": s,
            "status": s,
            "conclusion": n,
            "actual_conclusion": n,
            "attempt_id": n,
            "reused_from": n,
          }),
        ),
      })
    WatchRun =>
      record_schema({
        "status": { ..empty_schema, choices: Some(["completed", "blocked"]), },
        "result": observation_schema(),
      })
    LogPage =>
      record_schema({
        "chunks": array_schema(
          record_schema({ "id": s, "step": s, "stream": s, "text": s }),
        ),
        "next_cursor": s,
        "has_more": b,
        "complete": b,
      })
    RunAcceptanceReports => {
      let evidence = record_schema(
        { "artifact_id": s, "label": s, "available": b, "download_path": s },
        optional=["download_path"],
      )
      let check = record_schema(
        {
          "id": s,
          "kind": {
            ..empty_schema,
            choices: Some(["metric", "assertion", "unavailable"]),
          },
          "status": {
            ..empty_schema,
            choices: Some(["pass", "fail", "unavailable"]),
          },
          "unit": s,
          "value": number_schema,
          "baseline": number_schema,
          "measured": number_schema,
          "basis": { ..empty_schema, choices: Some(["value", "delta"]), },
          "op": { ..empty_schema, choices: Some(["lte", "gte", "eq"]), },
          "target": number_schema,
          "actual": b,
          "expected": b,
          "reason": s,
          "evidence": array_schema(evidence),
        },
        optional=[
          "unit", "value", "baseline", "measured", "basis", "op", "target", "actual",
          "expected", "reason",
        ],
      )
      let report = record_schema(
        {
          "attempt_id": s,
          "reused_from_attempt_id": s,
          "job_id": s,
          "job_key": s,
          "job_name": s,
          "job_status": s,
          "job_conclusion": s,
          "step_id": s,
          "version": integer_schema,
          "suite": s,
          "profile": s,
          "candidate_sha": s,
          "baseline_sha": s,
          "summary_status": {
            ..empty_schema,
            choices: Some(["pass", "fail", "incomplete"]),
          },
          "created_at": s,
          "checks": array_schema(check),
        },
        optional=["reused_from_attempt_id", "baseline_sha"],
      )
      record_schema({
        "run_number": s,
        "commit_sha": s,
        "reports": array_schema(report),
      })
    }
    RunReportsResponse => {
      let annotation = record_schema({
        "file": s,
        "start_line": integer_schema,
        "end_line": integer_schema,
        "start_column": integer_schema,
        "end_column": integer_schema,
        "level": {
          ..empty_schema,
          choices: Some(["error", "warning", "notice"]),
        },
        "title": s,
        "message": s,
      })
      let step = record_schema({
        "step_id": s,
        "summary": s,
        "annotations": array_schema(annotation),
      })
      let job = record_schema(
        {
          "attempt_id": s,
          "reused_from_attempt_id": s,
          "job_id": s,
          "job_key": s,
          "job_name": s,
          "job_status": s,
          "job_conclusion": s,
          "truncated": b,
          "steps": array_schema(step),
        },
        optional=["reused_from_attempt_id"],
      )
      record_schema({
        "run_number": s,
        "commit_sha": s,
        "jobs": array_schema(job),
      })
    }
    InboxPage =>
      record_schema({
        "unread": s,
        "has_more": b,
        "items": array_schema(
          record_schema({
            "id": s,
            "repository": s,
            "number": s,
            "title": s,
            "kind": s,
            "read": b,
            "discussion_id": n,
            "comment_id": n,
            "url": s,
          }),
        ),
      })
    NotificationLink => record_schema({ "url": s })
    Variables => list_schema(Output::Variable.schema())
    Variable =>
      record_schema({
        "name": s,
        "value": s,
        "version": s,
        "created_at": s,
        "updated_at": s,
      })
    Acknowledgement => record_schema({ "ok": b })
    Orgs => list_schema(Output::OrgSummary.schema())
    OrgSummary =>
      record_schema(
        {
          "id": s,
          "name_key": s,
          "display_name": s,
          "kind": s,
          "default_repo_permission": s,
          "member_count": s,
          "repository_count": s,
          "role": s,
        },
        optional=["role"],
      )
    OrgMembers => list_schema(Output::OrgMember.schema())
    OrgMember =>
      record_schema({
        "user_id": s,
        "name_key": s,
        "display_name": s,
        "role": s,
      })
    OrgTeams => list_schema(Output::OrgTeam.schema())
    OrgTeam =>
      record_schema({
        "id": s,
        "slug": s,
        "display_name": s,
        "description": s,
        "member_count": s,
        "repository_count": s,
        "created_at": s,
        "updated_at": s,
      })
    OrgTeamMembers => list_schema(Output::OrgTeamMember.schema())
    OrgTeamMember =>
      record_schema({
        "user_id": s,
        "name_key": s,
        "display_name": s,
        "role": s,
        "created_at": s,
      })
    OrgTeamRepos => list_schema(Output::OrgTeamRepo.schema())
    OrgTeamRepo =>
      record_schema({
        "repository_id": s,
        "name": s,
        "visibility": s,
        "role": s,
        "created_at": s,
      })
    Collaborators => list_schema(Output::Collaborator.schema())
    Collaborator =>
      record_schema({
        "username": s,
        "display_name": s,
        "role": s,
        "created_at": s,
      })
  }
}

///|
fn Tool::output_schema(self : Tool) -> JsonSchema {
  let schemas = self.outputs.map(Output::schema)
  schemas.push(
    record_schema({
      "error": record_schema({
        "status": integer_schema,
        "code": text_schema,
        "message": text_schema,
      }),
    }),
  )
  { ..empty_schema, kind: Some(Single("object")), alternatives: Some(schemas), }
}

///|
fn diff_schema(
  content : Map[String, JsonSchema],
  optional~ : Array[String] = [],
) -> JsonSchema {
  let s = text_schema
  let fields : Map[String, JsonSchema] = {
    "source_sha": s,
    "target_sha": s,
    "target": s,
    "comparison": s,
    "base_sha": s,
    "head_sha": s,
    "commit_sha": nullable_schema(s),
    "parent_count": integer_schema,
  }
  for key, value in content {
    fields[key] = value
  }
  record_schema(fields, optional~)
}

///|
fn diff_file_schema() -> JsonSchema {
  let s = text_schema
  record_schema(
    {
      "id": s,
      "status": s,
      "old_path": s,
      "new_path": s,
      "old_mode": s,
      "new_mode": s,
      "old_blob": s,
      "new_blob": s,
      "path_error": s,
      "additions": integer_schema,
      "deletions": integer_schema,
      "stats_status": s,
    },
    optional=["path_error", "additions", "deletions", "stats_status"],
  )
}

///|
fn manifest_schema() -> JsonSchema {
  let s = text_schema
  let i = integer_schema
  let summary = record_schema(
    { "total_files": i, "binary_files": i, "additions": s, "deletions": s },
    optional=["additions", "deletions"],
  )
  diff_schema(
    {
      "protocol": s,
      "engine": s,
      "comparison_id": s,
      "page": i,
      "has_more": boolean_schema,
      "total_files": i,
      "summary": summary,
      "files": array_schema(diff_file_schema()),
    },
    optional=["total_files", "summary"],
  )
}

///|
fn file_document_schema() -> JsonSchema {
  let s = text_schema
  let i = integer_schema
  let b = boolean_schema
  let options = record_schema(
    { "mode": s, "ignore_comments": b, "ignore_tests": b, "context_lines": i },
    optional=["context_lines"],
  )
  let segment = record_schema({ "kind": s, "text": s })
  let line = record_schema({
    "number": i,
    "segments": array_schema(segment),
    "intraline": b,
  })
  let row = record_schema({ "kind": s, "old": line, "new": line }, optional=[
    "old", "new",
  ])
  let hunk = record_schema({ "id": s, "rows": array_schema(row) })
  let range = record_schema({ "start": i, "length": i })
  let section = record_schema(
    {
      "id": s,
      "kind": s,
      "old": range,
      "new": range,
      "old_context": s,
      "new_context": s,
      "hunks": array_schema(hunk),
      "fallbacks": array_schema(s),
    },
    optional=["old", "new", "old_context", "new_context"],
  )
  let document = record_schema(
    {
      "protocol": s,
      "engine": s,
      "options": options,
      "status": s,
      "kind": s,
      "ignore_reason": s,
      "reordered": b,
      "old_order": array_schema(i),
      "new_order": array_schema(i),
      "old_eol": s,
      "new_eol": s,
      "old_final_newline": b,
      "new_final_newline": b,
      "sections": array_schema(section),
    },
    optional=["ignore_reason", "old_final_newline", "new_final_newline"],
  )
  diff_schema({
    "protocol": s,
    "engine": s,
    "comparison_id": s,
    "document_id": s,
    "file": diff_file_schema(),
    "options": options,
    "document": nullable_schema(document),
    "error": nullable_schema(s),
  })
}
