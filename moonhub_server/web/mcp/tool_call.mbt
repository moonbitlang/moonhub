///|
priv struct Operation[Request, Response] {
  decode : (Arguments) -> Request raise
  handle : async (
    @database.Database,
    @domain.CurrentUser,
    @domain.RepoId,
    Request,
  ) -> Response
}

///|
priv struct VariableRequest {
  name : String
  value : String
  version : Int64
}

///|
priv enum ToolCall {
  GetUser
  ListRepositories
  ListSshKeys
  AddSshKey
  RevokeSshKey
  GetRepository
  ListRepositoryBranches
  GetRepositoryTree
  GetRepositoryFile
  ListRepositoryCommits
  ListBranchProtection
  SetBranchProtection
  RemoveBranchProtection
  CreateRepository
  ListInbox
  MarkNotificationRead
  Repository(RepositoryCall)
}

///|
fn ToolCall::name(self : ToolCall) -> String {
  match self {
    GetUser => "moonhub_get_user"
    ListRepositories => "moonhub_list_repositories"
    ListSshKeys => "moonhub_list_ssh_keys"
    AddSshKey => "moonhub_add_ssh_key"
    RevokeSshKey => "moonhub_revoke_ssh_key"
    GetRepository => "moonhub_get_repository"
    ListRepositoryBranches => "moonhub_list_repository_branches"
    GetRepositoryTree => "moonhub_get_repository_tree"
    GetRepositoryFile => "moonhub_get_repository_file"
    ListRepositoryCommits => "moonhub_list_repository_commits"
    ListBranchProtection => "moonhub_list_branch_protection"
    SetBranchProtection => "moonhub_set_branch_protection"
    RemoveBranchProtection => "moonhub_remove_branch_protection"
    CreateRepository => "moonhub_create_repository"
    ListInbox => "moonhub_list_inbox"
    MarkNotificationRead => "moonhub_mark_notification_read"
    Repository(action) => action.name()
  }
}

///|
priv enum RepositoryCall {
  ListMergeQueue
  JumpMergeQueue
  RemoveMergeQueueEntry
  ListMergeRequests
  GetMergeRequest
  GetMergeRequestDiff
  GetMergeRequestChecks
  WaitMergeRequestChecks
  ListMergeDiscussions
  ListIssues
  GetIssue
  ListRuns
  GetRun
  WatchRun
  GetRunLogs
  CreateIssue
  CommentIssue
  EditIssue
  CloseIssue
  ReopenIssue
  CreateMergeRequest
  CommentMergeRequest
  EditMergeRequest
  ReplyMergeDiscussion
  ResolveMergeDiscussion
  ReopenMergeDiscussion
  ListVariables
  SetVariable(Operation[VariableRequest, @v1.Variable])
  DeleteVariable
  CreateRun
  RerunRun
  CancelRun
  ApproveMergeChecks
  MergeMergeRequest
}

///|
fn RepositoryCall::name(self : RepositoryCall) -> String {
  match self {
    ListMergeQueue => "moonhub_list_merge_queue"
    JumpMergeQueue => "moonhub_jump_merge_queue"
    RemoveMergeQueueEntry => "moonhub_remove_merge_queue_entry"
    ListMergeRequests => "moonhub_list_merge_requests"
    GetMergeRequest => "moonhub_get_merge_request"
    GetMergeRequestDiff => "moonhub_get_merge_request_diff"
    GetMergeRequestChecks => "moonhub_get_merge_request_checks"
    WaitMergeRequestChecks => "moonhub_wait_merge_request_checks"
    ListMergeDiscussions => "moonhub_list_merge_discussions"
    ListIssues => "moonhub_list_issues"
    GetIssue => "moonhub_get_issue"
    ListRuns => "moonhub_list_runs"
    GetRun => "moonhub_get_run"
    WatchRun => "moonhub_watch_run"
    GetRunLogs => "moonhub_get_run_logs"
    CreateIssue => "moonhub_create_issue"
    CommentIssue => "moonhub_comment_issue"
    EditIssue => "moonhub_edit_issue"
    CloseIssue => "moonhub_close_issue"
    ReopenIssue => "moonhub_reopen_issue"
    CreateMergeRequest => "moonhub_create_merge_request"
    CommentMergeRequest => "moonhub_comment_merge_request"
    EditMergeRequest => "moonhub_edit_merge_request"
    ReplyMergeDiscussion => "moonhub_reply_merge_discussion"
    ResolveMergeDiscussion => "moonhub_resolve_merge_discussion"
    ReopenMergeDiscussion => "moonhub_reopen_merge_discussion"
    ListVariables => "moonhub_list_variables"
    SetVariable(_) => "moonhub_set_variable"
    DeleteVariable => "moonhub_delete_variable"
    CreateRun => "moonhub_create_run"
    RerunRun => "moonhub_rerun_run"
    CancelRun => "moonhub_cancel_run"
    ApproveMergeChecks => "moonhub_approve_merge_checks"
    MergeMergeRequest => "moonhub_merge_merge_request"
  }
}
