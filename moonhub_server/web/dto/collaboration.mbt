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
    author: { id: @v1.ResourceId::new(mr.author_id), display_name: mr.author, },
    source: mr.source,
    target: mr.target,
    draft: mr.draft,
    status: @v1.MergeRequestStatus::parse(mr.status),
    version: @v1.RevisionVersion::new(mr.version),
    edit_version: @v1.EditVersion::new(mr.edit_version),
    merged_sha: Nullable(nonempty(mr.merged_sha).map(@v1.CommitId::parse)),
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
    number: @v1.ResourceNumber::new(issue.number),
    title: issue.title,
    description: issue.description,
    author: {
      id: @v1.ResourceId::new(issue.author_id),
      display_name: issue.author,
    },
    assignee: Nullable(
      if issue.assignee_id == 0L {
        None
      } else {
        Some({
          id: @v1.ResourceId::new(issue.assignee_id),
          display_name: issue.assignee,
        })
      },
    ),
    status: @v1.IssueStatus::parse(issue.status),
    edit_version: @v1.EditVersion::new(issue.edit_version),
    updated_at: timestamp(issue.updated_at),
  }
}

///|
pub fn check_response(
  check : @collaboration.MergeCheck,
) -> @v1.MergeCheck raise {
  {
    workflow: check.workflow_path,
    required: check.required,
    status: @v1.CheckStatus::parse(check.state),
    conclusion: Nullable(
      nonempty(check.conclusion).map(@v1.JobConclusion::parse),
    ),
    run_number: Nullable(check.run_number.map(@v1.ResourceNumber::new)),
    error: Nullable(nonempty(check.error)),
  }
}

///|
pub fn merge_checks_response(
  version : Int64,
  checks : Array[@collaboration.MergeCheck],
  readiness : @collaboration.MergeReadiness,
) -> @v1.MergeChecksResponse raise {
  let status : @v1.MergeReadiness = match readiness {
    Ready => Ready
    Waiting(code, message) => Waiting(code~, message~)
    Blocked(code, message) => Blocked(code~, message~)
  }
  {
    version: @v1.RevisionVersion::new(version),
    checks: checks.map(check_response),
    merge_readiness: status,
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
    actor_id: optional_id(a.actor_id),
    actor: a.actor,
    kind: a.kind,
    body: excerpt,
    body_truncated: excerpt != body,
    version: @v1.RevisionVersion::new(a.version),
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
    version: @v1.RevisionVersion::new(d.version),
    resolved: d.resolved,
    state_version: @v1.DiscussionStateVersion::new(d.state_version),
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
  let result = page(rows, a => @v1.IssueActivity::{
    actor: a.actor,
    kind: a.kind,
    body: a.body,
    created_at: timestamp(a.created_at),
  })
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
