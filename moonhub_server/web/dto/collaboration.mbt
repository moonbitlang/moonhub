///|
pub fn mr_response(
  mr : @collaboration.MergeRequest,
) -> @v1.MergeRequestResponse raise {
  {
    number: @v1.ResourceNumber::new(mr.number),
    title: mr.title,
    description: mr.description,
    linked_issue_number: Nullable(
      if mr.issue_number == 0L {
        None
      } else {
        Some(@v1.ResourceNumber::new(mr.issue_number))
      },
    ),
    closing_issue_numbers: @collaboration.closing_issue_numbers(mr.description).map(
      @v1.ResourceNumber::new,
    ),
    author: { id: mr.author_id, display_name: mr.author, },
    assignee: Some(
      Nullable(
        mr.assignee_id.map(id => @v1.UserSummary::{
          id,
          display_name: mr.assignee,
        }),
      ),
    ),
    head: {
      reference: mr.source,
      sha: Nullable(mr.head_sha.map(@v1.CommitId::parse)),
    },
    base: {
      reference: mr.target,
      sha: Nullable(mr.target_sha.map(@v1.CommitId::parse)),
    },
    merge_base_sha: Nullable(mr.merge_base_sha.map(@v1.CommitId::parse)),
    comparison_state: @collaboration.merge_comparison_status(mr),
    check_generation: @v1.Version::new(mr.check_generation),
    draft: mr.draft,
    status: @v1.MergeRequestStatus::parse(mr.status),
    edit_version: mr.edit_version,
    merged_sha: Nullable(nonempty(mr.merged_sha).map(@v1.CommitId::parse)),
    merged_by: Some(
      Nullable(
        mr.merged_by.map(actor => @v1.UserSummary::{
          id: actor.id,
          display_name: actor.display_name,
        }),
      ),
    ),
    merge_status: Nullable(
      nonempty(mr.job_status).map(@v1.MergeJobStatus::parse),
    ),
    merge_error: Nullable(
      nonempty(@domain.public_merge_job_error(mr.job_error)),
    ),
  }
}

///|
pub fn issue_response(issue : @collaboration.Issue) -> @v1.IssueResponse raise {
  {
    number: issue.number,
    title: issue.title,
    description: issue.description,
    author: { id: issue.author_id, display_name: issue.author, },
    assignee: Nullable(
      issue.assignee_id.map(id => { id, display_name: issue.assignee, }),
    ),
    status: @v1.IssueStatus::parse(issue.status),
    edit_version: issue.edit_version,
    updated_at: timestamp(issue.updated_at),
  }
}

///|
pub fn issue_summary(
  issue : @collaboration.IssueSummary,
) -> @v1.IssueSummary raise {
  {
    number: issue.number,
    title: issue.title,
    author: { id: issue.author_id, display_name: issue.author, },
    assignee: Nullable(
      issue.assignee_id.map(id => { id, display_name: issue.assignee, }),
    ),
    status: @v1.IssueStatus::parse(issue.status),
    edit_version: issue.edit_version,
    updated_at: timestamp(issue.updated_at),
  }
}

///|
pub fn check_response(
  check : @collaboration.MergeCheck,
) -> @v1.MergeCheck raise {
  {
    workflow: check.workflow_path,
    candidate_sha: Nullable(check.candidate_sha.map(@v1.CommitId::parse)),
    required: check.required,
    status: @v1.CheckStatus::parse(check.state),
    conclusion: Nullable(
      nonempty(check.conclusion).map(@v1.JobConclusion::parse),
    ),
    run_number: Nullable(check.run_number),
    error: Nullable(nonempty(check.error)),
  }
}

///|
pub fn merge_stack_response(
  stack : @collaboration.MergeStack,
) -> @v1.MergeStackResponse raise {
  {
    base_branch: stack.base_branch,
    current_index: stack.current_index,
    has_cycle: stack.has_cycle,
    has_fork: stack.has_fork,
    truncated: stack.truncated,
    items: stack.items.map(item => {
      number: @v1.ResourceNumber::new(item.number),
      title: item.title,
      source_branch: item.source,
      target_branch: item.target,
      draft: item.draft,
      current: item.current,
      depth: item.depth,
      approvals: @v1.Count::new(item.approvals),
      requested_changes: @v1.Count::new(item.requested_changes),
      checks: item.checks,
      in_queue: item.in_queue,
    }),
  }
}

///|
pub fn merge_checks_response(
  mr : @collaboration.MergeRequest,
  checks : Array[@collaboration.MergeCheck],
  readiness : @collaboration.MergeReadiness,
  annotations~ : Array[@collaboration.MergeCheckAnnotation] = [],
  deployments~ : Array[@collaboration.MergeDeploymentLink] = [],
) -> @v1.MergeChecksResponse raise {
  let mapped = annotations.map(item => @v1.MergeCheckAnnotationItem::{
    workflow: item.workflow,
    run_number: @v1.RunNumber::new(item.run_number),
    job_id: @v1.JobId::new(item.job_id),
    job_name: item.job_name,
    step_id: item.step_id,
    file: item.file,
    start_line: item.line,
    end_line: item.end_line,
    start_column: item.column,
    end_column: item.end_column,
    level: item.severity,
    title: item.title,
    message: item.message,
  })
  let mapped_deployments = deployments.map(item => @v1.MergeDeploymentLink::{
    environment: item.environment,
    url: item.url,
    state: item.state,
    job_id: @v1.JobId::new(item.job_id),
    job_key: item.job_key,
    run_number: @v1.RunNumber::new(item.run_number),
    candidate_sha: @v1.CommitId::parse(item.candidate_sha),
  })
  {
    head: {
      reference: mr.source,
      sha: Nullable(mr.head_sha.map(@v1.CommitId::parse)),
    },
    base: {
      reference: mr.target,
      sha: Nullable(mr.target_sha.map(@v1.CommitId::parse)),
    },
    candidate_sha: Nullable(mr.test_merge_sha.map(@v1.CommitId::parse)),
    checks: checks.map(check_response),
    merge_readiness: readiness,
    annotations: if mapped.is_empty() {
      None
    } else {
      Some(mapped)
    },
    deployments: if mapped_deployments.is_empty() {
      None
    } else {
      Some(mapped_deployments)
    },
  }
}

///|
fn activity_response(
  a : @collaboration.MergeActivity,
  preview~ : Bool,
) -> @v1.CommentDetail raise {
  let body = if a.kind == "merge_failed" {
    @domain.merge_error_message
  } else {
    a.body
  }
  let excerpt = excerpt(body, preview)
  {
    id: @v1.ResourceId::new(a.id),
    actor_id: Nullable(a.actor_id),
    actor: a.actor,
    kind: a.kind,
    body: excerpt,
    body_truncated: excerpt != body,
    version: @v1.Count::new(a.version),
    created_at: timestamp(a.created_at),
    discussion_id: optional_id(a.discussion_id),
  }
}

///|
pub fn discussion_response(
  d : @collaboration.MergeDiscussion,
  preview~ : Bool = false,
) -> @v1.DiscussionDetail raise {
  {
    id: @v1.ResourceId::new(d.id),
    resolved: d.resolved,
    state_version: d.state_version,
    state_actor: d.state_actor,
    state_changed_at: timestamp(d.state_changed_at),
    can_resolve: d.can_resolve,
    root: activity_response(d.root, preview~),
    replies: d.replies.map(reply => activity_response(reply, preview~)),
    reply_count: @v1.Count::new(d.reply_count),
    anchor: Nullable(
      d.anchor.map(anchor => {
        let context = excerpt(anchor.context, preview)
        (
          {
            comparison: if anchor.commit_sha.is_empty() {
              All
            } else {
              Commit
            },
            commit_sha: Nullable(
              nonempty(anchor.commit_sha).map(@v1.CommitId::parse),
            ),
            base_sha: @v1.CommitId::parse(anchor.base_sha),
            head_sha: @v1.CommitId::parse(anchor.head_sha),
            old_path: anchor.old_path,
            new_path: anchor.new_path,
            side: anchor.side,
            start_line: @v1.ResourceNumber::new(anchor.start_line),
            end_line: @v1.ResourceNumber::new(anchor.end_line),
            context,
            context_truncated: context != anchor.context,
          } : @v1.DiscussionAnchor)
      }),
    ),
  }
}

///|
pub fn inbox_page(
  rows : Array[@collaboration.InboxItem],
  unread : Int64,
) -> @v1.InboxPage raise {
  let result = page(rows, item => {
    (
      {
        id: @v1.ResourceId::new(item.id),
        repository: item.repo.path(),
        number: @v1.ResourceNumber::new(item.number),
        title: item.title,
        kind: item.kind,
        read: item.read,
        discussion_id: optional_id(item.discussion_id),
        comment_id: optional_id(item.comment_id),
        url: item.url(),
      } : @v1.Notification)
  })
  {
    unread: @v1.Count::new(unread),
    items: result.items,
    has_more: result.has_more,
  }
}

///|
/// Limit previews to 512 Unicode scalars to fit the CLI response budget.
fn excerpt(body : String, preview : Bool) -> String {
  if !preview {
    return body
  }
  let text = StringBuilder()
  for ch in body.iter().take(512) {
    text.write_char(ch)
  }
  text.to_string()
}

///|
pub fn issue_detail(
  issue : @collaboration.Issue,
  rows : Array[@collaboration.IssueActivity],
) -> @v1.IssueDetail raise {
  let result = page(rows, a => { ..a, created_at: timestamp(a.created_at), })
  {
    issue: issue_response(issue),
    activity: result.items,
    has_more: result.has_more,
  }
}

///|
pub fn compact_mr(
  mr : @collaboration.MergeRequest,
  rows : Array[@collaboration.MergeActivity],
  checks : Array[@collaboration.MergeCheck],
) -> @v1.CompactMergeRequest raise {
  let result = page(rows, a => activity_response(a, preview=false))
  {
    mr: mr_response(mr),
    activity: result.items,
    has_more: result.has_more,
    checks: checks.map(check_response),
  }
}

///|
pub fn discussion_page(
  d : @collaboration.MergeDiscussion,
  current : Int64,
) -> @v1.DiscussionPage raise {
  {
    discussion: discussion_response(d),
    has_more: current * 50L < d.reply_count,
  }
}
