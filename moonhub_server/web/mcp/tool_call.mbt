///|
priv struct Operation[Request, Response] {
  decode : (Map[String, Json]) -> Request raise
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
  version : @v1.WriteVersion
}

///|
priv enum ToolKind {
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
  SetRepositoryVisibility
  ListInbox
  MarkNotificationRead
  ListOrgs
  GetOrg
  CreateOrg
  RenameOrg
  ListOrgMembers
  SetOrgMemberRole
  RemoveOrgMember
  ListOrgTeams
  GetOrgTeam
  CreateOrgTeam
  UpdateOrgTeam
  DeleteOrgTeam
  ListOrgTeamMembers
  SetOrgTeamMember
  RemoveOrgTeamMember
  ListOrgTeamRepos
  SetOrgTeamRepo
  RemoveOrgTeamRepo
  ListCollaborators
  SetCollaborator
  RemoveCollaborator
  Repository(RepositoryKind)
}

///|
fn ToolKind::name(self : ToolKind) -> String {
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
    SetRepositoryVisibility => "moonhub_set_repository_visibility"
    ListInbox => "moonhub_list_inbox"
    MarkNotificationRead => "moonhub_mark_notification_read"
    ListOrgs => "moonhub_list_orgs"
    GetOrg => "moonhub_get_org"
    CreateOrg => "moonhub_create_org"
    RenameOrg => "moonhub_rename_org"
    ListOrgMembers => "moonhub_list_org_members"
    SetOrgMemberRole => "moonhub_set_org_member_role"
    RemoveOrgMember => "moonhub_remove_org_member"
    ListOrgTeams => "moonhub_list_org_teams"
    GetOrgTeam => "moonhub_get_org_team"
    CreateOrgTeam => "moonhub_create_org_team"
    UpdateOrgTeam => "moonhub_update_org_team"
    DeleteOrgTeam => "moonhub_delete_org_team"
    ListOrgTeamMembers => "moonhub_list_org_team_members"
    SetOrgTeamMember => "moonhub_set_org_team_member"
    RemoveOrgTeamMember => "moonhub_remove_org_team_member"
    ListOrgTeamRepos => "moonhub_list_org_team_repos"
    SetOrgTeamRepo => "moonhub_set_org_team_repo"
    RemoveOrgTeamRepo => "moonhub_remove_org_team_repo"
    ListCollaborators => "moonhub_list_collaborators"
    SetCollaborator => "moonhub_set_collaborator"
    RemoveCollaborator => "moonhub_remove_collaborator"
    Repository(action) => action.name()
  }
}

///|
priv enum RepositoryKind {
  ListMergeQueue
  JumpMergeQueue
  RemoveMergeQueueEntry
  ListMergeRequests
  GetMergeRequest
  GetMergeRequestDiff
  ListMergeRequestCommits
  GetMergeRequestChecks
  GetMergeRequestStack
  WaitMergeRequestChecks
  ListMergeDiscussions
  ListIssues
  GetIssue
  ListRuns
  GetRun
  WatchRun
  GetRunLogs
  GetRunAcceptanceReports
  GetRunReports
  CreateIssue
  CommentIssue
  EditIssue
  CloseIssue
  ReopenIssue
  CreateMergeRequest
  CommentMergeRequest
  ReviewMergeRequest
  RequestMergeReview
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
fn RepositoryKind::name(self : RepositoryKind) -> String {
  match self {
    ListMergeQueue => "moonhub_list_merge_queue"
    JumpMergeQueue => "moonhub_jump_merge_queue"
    RemoveMergeQueueEntry => "moonhub_remove_merge_queue_entry"
    ListMergeRequests => "moonhub_list_merge_requests"
    GetMergeRequest => "moonhub_get_merge_request"
    GetMergeRequestDiff => "moonhub_get_merge_request_diff"
    ListMergeRequestCommits => "moonhub_list_merge_request_commits"
    GetMergeRequestChecks => "moonhub_get_merge_request_checks"
    GetMergeRequestStack => "moonhub_get_merge_request_stack"
    WaitMergeRequestChecks => "moonhub_wait_merge_request_checks"
    ListMergeDiscussions => "moonhub_list_merge_discussions"
    ListIssues => "moonhub_list_issues"
    GetIssue => "moonhub_get_issue"
    ListRuns => "moonhub_list_runs"
    GetRun => "moonhub_get_run"
    WatchRun => "moonhub_watch_run"
    GetRunLogs => "moonhub_get_run_logs"
    GetRunAcceptanceReports => "moonhub_get_run_acceptance_reports"
    GetRunReports => "moonhub_get_run_reports"
    CreateIssue => "moonhub_create_issue"
    CommentIssue => "moonhub_comment_issue"
    EditIssue => "moonhub_edit_issue"
    CloseIssue => "moonhub_close_issue"
    ReopenIssue => "moonhub_reopen_issue"
    CreateMergeRequest => "moonhub_create_merge_request"
    CommentMergeRequest => "moonhub_comment_merge_request"
    ReviewMergeRequest => "moonhub_review_merge_request"
    RequestMergeReview => "moonhub_request_merge_review"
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

///|
priv enum ToolCall {
  GetUser
  ListRepositories(String?, Int64)
  ListSshKeys
  AddSshKey(String, String)
  RevokeSshKey(@v1.ResourceId)
  GetRepository(@domain.RepoId)
  Content(@domain.RepoId, @repository.ContentRequest)
  ListBranchProtection(@domain.RepoId)
  Protection(@domain.RepoId, String, @v1.SetBranchProtection?)
  CreateRepository(@v1.CreateRepositoryRequest)
  SetRepositoryVisibility(@domain.RepoId, @v1.SetRepositoryVisibilityRequest)
  ListInbox(String, Int64)
  MarkNotificationRead(@v1.ResourceNumber)
  ListOrgs
  GetOrg(String)
  CreateOrg(String, String)
  RenameOrg(String, String?, String?)
  ListOrgMembers(String)
  SetOrgMemberRole(String, String, String)
  RemoveOrgMember(String, String)
  ListOrgTeams(String)
  GetOrgTeam(String, String)
  CreateOrgTeam(String, String, String, String)
  UpdateOrgTeam(String, String, String?, String?, String?)
  DeleteOrgTeam(String, String)
  ListOrgTeamMembers(String, String)
  SetOrgTeamMember(String, String, String, String)
  RemoveOrgTeamMember(String, String, String)
  ListOrgTeamRepos(String, String)
  SetOrgTeamRepo(String, String, String, String)
  RemoveOrgTeamRepo(String, String, String)
  ListCollaborators(@domain.RepoId)
  SetCollaborator(@domain.RepoId, String, String)
  RemoveCollaborator(@domain.RepoId, String)
  Repository(@domain.RepoId, RepositoryCall)
}

///|
priv enum DiffFormat {
  Commits(Int64)
  Patch
  Structured(@diff_protocol.Options, Int32, String)
}

///|
priv enum Watch {
  Checks(@v1.ResourceNumber, String?, String?)
  Run(@v1.RunNumber)
}

///|
priv enum RepositoryCall {
  ListMergeQueue(String)
  ListMergeRequests(String, Int64)
  GetMergeRequest(@v1.ResourceNumber, Int64)
  GetMergeRequestDiff(
    @v1.ResourceNumber,
    String?,
    String?,
    String?,
    String?,
    String?,
    DiffFormat,
  )
  GetMergeRequestChecks(@v1.ResourceNumber)
  GetMergeRequestStack(@v1.ResourceNumber)
  Wait(Watch, Int32)
  ListMergeDiscussions(@v1.ResourceNumber, Int64, @v1.ResourceId?, String)
  ListIssues(String, Int64, Bool, String)
  GetIssue(@v1.IssueNumber, Int64)
  CreateIssue(@v1.CreateIssue)
  ChangeIssue(@v1.IssueNumber, @commands.IssueAction)
  CreateMergeRequest(@v1.CreateMergeRequest)
  ChangeMergeRequest(@v1.ResourceNumber, @commands.MergeAction)
  ListVariables
  SetVariable(Operation[VariableRequest, @v1.Variable], VariableRequest)
  DeleteVariable(String, @v1.Version)
  ListRuns(Int64)
  GetRun(@v1.RunNumber)
  GetRunLogs(@v1.RunNumber, @v1.AttemptId, @v1.Cursor?)
  GetRunAcceptanceReports(@v1.RunNumber, @v1.AttemptId?)
  GetRunReports(@v1.RunNumber, @v1.AttemptId?)
  CreateRun(String, String, @dispatch.SelectedJobs?, @dispatch.DispatchInputs?)
  RerunRun(@v1.RunNumber)
  CancelRun(@v1.RunNumber)
}

///|
fn[T : @json.FromJson] argument(
  fields : Map[String, Json],
  key : String,
) -> T raise {
  guard fields.get(key) is Some(value) else {
    raise @domain.BadRequest(message="Missing argument: " + key)
  }
  @json.from_json(value) catch {
    _ => raise @domain.BadRequest(message="Invalid argument: " + key)
  }
}

///|
fn ToolKind::bind(self : ToolKind, args : Map[String, Json]) -> ToolCall raise {
  let page = if args.contains("page") {
    (argument(args, "page") : @v1.Page).0
  } else {
    1L
  }
  let revision : String? = args.get("ref").map(v => @json.from_json(v))
  match self {
    GetUser => GetUser
    ListRepositories =>
      ListRepositories(args.get("namespace").map(v => @json.from_json(v)), page)
    ListSshKeys => ListSshKeys
    AddSshKey =>
      AddSshKey(argument(args, "title"), argument(args, "public_key"))
    RevokeSshKey => RevokeSshKey(argument(args, "key_id"))
    GetRepository => GetRepository(tool_repo(args))
    ListRepositoryBranches => Content(tool_repo(args), Branches(page))
    GetRepositoryTree =>
      Content(
        tool_repo(args),
        Tree(revision, string_arg(args, "path", fallback=""), page),
      )
    GetRepositoryFile =>
      Content(tool_repo(args), File(revision, argument(args, "path")))
    ListRepositoryCommits => Content(tool_repo(args), Log(revision, page))
    ListBranchProtection => ListBranchProtection(tool_repo(args))
    SetBranchProtection =>
      Protection(
        tool_repo(args),
        argument(args, "branch"),
        Some(@commands.decode(args)),
      )
    RemoveBranchProtection =>
      Protection(tool_repo(args), argument(args, "branch"), None)
    CreateRepository => {
      let repo = tool_repo(args)
      CreateRepository({
        owner: repo.owner,
        name: repo.name,
        visibility: args.get("visibility").map(v => @json.from_json(v)),
      })
    }
    SetRepositoryVisibility =>
      SetRepositoryVisibility(tool_repo(args), {
        visibility: argument(args, "visibility"),
      })
    ListInbox => ListInbox(string_arg(args, "filter", fallback="unread"), page)
    MarkNotificationRead => MarkNotificationRead(argument(args, "number"))
    ListOrgs => ListOrgs
    GetOrg => GetOrg(argument(args, "org"))
    CreateOrg =>
      CreateOrg(argument(args, "org"), argument(args, "display_name"))
    RenameOrg =>
      RenameOrg(
        argument(args, "org"),
        args.get("display_name").map(v => @json.from_json(v)),
        args.get("default_repo_permission").map(v => @json.from_json(v)),
      )
    ListOrgMembers => ListOrgMembers(argument(args, "org"))
    SetOrgMemberRole =>
      SetOrgMemberRole(
        argument(args, "org"),
        argument(args, "username"),
        argument(args, "role"),
      )
    RemoveOrgMember =>
      RemoveOrgMember(argument(args, "org"), argument(args, "username"))
    ListOrgTeams => ListOrgTeams(argument(args, "org"))
    GetOrgTeam => GetOrgTeam(argument(args, "org"), argument(args, "team"))
    CreateOrgTeam =>
      CreateOrgTeam(
        argument(args, "org"),
        argument(args, "slug"),
        argument(args, "display_name"),
        string_arg(args, "description", fallback=""),
      )
    UpdateOrgTeam =>
      UpdateOrgTeam(
        argument(args, "org"),
        argument(args, "team"),
        args.get("slug").map(v => @json.from_json(v)),
        args.get("display_name").map(v => @json.from_json(v)),
        args.get("description").map(v => @json.from_json(v)),
      )
    DeleteOrgTeam =>
      DeleteOrgTeam(argument(args, "org"), argument(args, "team"))
    ListOrgTeamMembers =>
      ListOrgTeamMembers(argument(args, "org"), argument(args, "team"))
    SetOrgTeamMember =>
      SetOrgTeamMember(
        argument(args, "org"),
        argument(args, "team"),
        argument(args, "username"),
        string_arg(args, "role", fallback="member"),
      )
    RemoveOrgTeamMember =>
      RemoveOrgTeamMember(
        argument(args, "org"),
        argument(args, "team"),
        argument(args, "username"),
      )
    ListOrgTeamRepos =>
      ListOrgTeamRepos(argument(args, "org"), argument(args, "team"))
    SetOrgTeamRepo =>
      SetOrgTeamRepo(
        argument(args, "org"),
        argument(args, "team"),
        argument(args, "repo"),
        argument(args, "role"),
      )
    RemoveOrgTeamRepo =>
      RemoveOrgTeamRepo(
        argument(args, "org"),
        argument(args, "team"),
        argument(args, "repo"),
      )
    ListCollaborators => ListCollaborators(tool_repo(args))
    SetCollaborator =>
      SetCollaborator(
        tool_repo(args),
        argument(args, "username"),
        argument(args, "role"),
      )
    RemoveCollaborator =>
      RemoveCollaborator(tool_repo(args), argument(args, "username"))
    Repository(kind) => {
      let repo = tool_repo(args)
      let request : RepositoryCall = match kind {
        ListMergeQueue => ListMergeQueue(argument(args, "branch"))
        ListMergeRequests =>
          ListMergeRequests(string_arg(args, "status", fallback="open"), page)
        GetMergeRequest => GetMergeRequest(argument(args, "number"), page)
        GetMergeRequestChecks => GetMergeRequestChecks(argument(args, "number"))
        GetMergeRequestStack => GetMergeRequestStack(argument(args, "number"))
        WaitMergeRequestChecks | WatchRun => {
          let timeout = if args.contains("timeout") {
            (argument(args, "timeout") : @v1.Count).0
          } else {
            25L
          }
          guard timeout >= 1L && timeout <= 25L else {
            raise @domain.BadRequest(
              message="timeout must be a decimal string from 1 to 25",
            )
          }
          let watch : Watch = if kind is WatchRun {
            Run(argument(args, "number"))
          } else {
            Checks(
              argument(args, "number"),
              args.get("sha").map(v => @json.from_json(v)),
              args.get("target").map(v => @json.from_json(v)),
            )
          }
          Wait(watch, timeout.to_int())
        }
        GetMergeRequestDiff | ListMergeRequestCommits => {
          let context = if args.contains("context_lines") {
            (argument(args, "context_lines") : @v1.Count).0
          } else {
            3L
          }
          guard context <= @diff_protocol.line_limit.to_int64() else {
            raise @domain.BadRequest(message="invalid context_lines")
          }
          let format : DiffFormat = if kind is ListMergeRequestCommits {
            Commits(page)
          } else if string_arg(args, "format", fallback="patch") == "structured" {
            Structured(
              @gitops.diff_options(
                mode=string_arg(args, "mode", fallback="lexical"),
                ignore_comments=(args.get("ignore_comments") !=
                Some(Json::boolean(false))).to_string(),
                ignore_tests=(args.get("ignore_tests") !=
                Some(Json::boolean(false))).to_string(),
                context_lines=context.to_int(),
              ),
              page.to_int(),
              string_arg(args, "file_id", fallback=""),
            )
          } else {
            Patch
          }
          GetMergeRequestDiff(
            argument(args, "number"),
            args.get("base_sha").map(v => @json.from_json(v)),
            args.get("head_sha").map(v => @json.from_json(v)),
            args.get("target").map(v => @json.from_json(v)),
            args.get("target_sha").map(v => @json.from_json(v)),
            args.get("commit").map(v => @json.from_json(v)),
            format,
          )
        }
        ListMergeDiscussions =>
          ListMergeDiscussions(
            argument(args, "number"),
            page,
            if args.contains("discussion") {
              Some(argument(args, "discussion"))
            } else {
              None
            },
            string_arg(args, "filter", fallback="all"),
          )
        ListIssues =>
          ListIssues(
            string_arg(args, "status", fallback="open"),
            page,
            args.get("assigned") == Some(Json("me")),
            string_arg(args, "q", fallback=""),
          )
        GetIssue => GetIssue(argument(args, "number"), page)
        CreateIssue => CreateIssue(@commands.decode(args))
        EditIssue =>
          ChangeIssue(argument(args, "number"), Edit(@commands.decode(args)))
        CommentIssue =>
          ChangeIssue(argument(args, "number"), Comment(@commands.decode(args)))
        CloseIssue =>
          ChangeIssue(argument(args, "number"), Close(@commands.decode(args)))
        ReopenIssue =>
          ChangeIssue(argument(args, "number"), Reopen(@commands.decode(args)))
        CreateMergeRequest => CreateMergeRequest(@commands.decode(args))
        ReviewMergeRequest =>
          ChangeMergeRequest(
            argument(args, "number"),
            Review(@commands.decode(args)),
          )
        RequestMergeReview =>
          ChangeMergeRequest(
            argument(args, "number"),
            Invite(@commands.decode(args)),
          )
        CommentMergeRequest => {
          let action : @commands.MergeAction = if args
            .keys()
            .any(key => !["repository", "number", "body"].contains(key)) {
            let inline : @v1.InlineComment = @commands.decode(args)
            if inline.context_lines is Some(n) &&
              n.0 > @diff_protocol.line_limit.to_int64() {
              raise @domain.BadRequest(message="invalid context_lines")
            }
            Inline(inline)
          } else {
            Comment(@commands.decode(args))
          }
          ChangeMergeRequest(argument(args, "number"), action)
        }
        EditMergeRequest =>
          ChangeMergeRequest(
            argument(args, "number"),
            Edit(@commands.decode(args)),
          )
        ReplyMergeDiscussion =>
          ChangeMergeRequest(
            argument(args, "number"),
            Reply(@commands.decode(args)),
          )
        ResolveMergeDiscussion =>
          ChangeMergeRequest(
            argument(args, "number"),
            Resolve(@commands.decode(args)),
          )
        ReopenMergeDiscussion =>
          ChangeMergeRequest(
            argument(args, "number"),
            ReopenDiscussion(@commands.decode(args)),
          )
        ApproveMergeChecks =>
          ChangeMergeRequest(
            argument(args, "number"),
            ApproveChecks(@commands.decode(args)),
          )
        MergeMergeRequest =>
          ChangeMergeRequest(
            argument(args, "number"),
            Merge(@commands.decode(args)),
          )
        JumpMergeQueue =>
          ChangeMergeRequest(
            argument(args, "number"),
            Jump(@commands.decode(args)),
          )
        RemoveMergeQueueEntry =>
          ChangeMergeRequest(
            argument(args, "number"),
            Dequeue(@commands.decode(args)),
          )
        ListVariables => ListVariables
        SetVariable(operation) =>
          SetVariable(operation, (operation.decode)(args))
        DeleteVariable =>
          DeleteVariable(argument(args, "name"), argument(args, "version"))
        ListRuns => ListRuns(page)
        GetRun => GetRun(argument(args, "number"))
        GetRunLogs =>
          GetRunLogs(
            argument(args, "number"),
            argument(args, "attempt"),
            if args.contains("after") {
              Some(argument(args, "after"))
            } else {
              None
            },
          )
        GetRunAcceptanceReports =>
          GetRunAcceptanceReports(
            argument(args, "number"),
            if args.contains("attempt") {
              Some(argument(args, "attempt"))
            } else {
              None
            },
          )
        GetRunReports =>
          GetRunReports(
            argument(args, "number"),
            if args.contains("attempt") {
              Some(argument(args, "attempt"))
            } else {
              None
            },
          )
        CreateRun =>
          CreateRun(
            argument(args, "branch"),
            argument(args, "workflow"),
            args.get("jobs").map(v => @dispatch.SelectedJobs::decode(v)),
            args.get("inputs").map(v => @dispatch.DispatchInputs::decode(v)),
          )
        RerunRun => RerunRun(argument(args, "number"))
        CancelRun => CancelRun(argument(args, "number"))
      }
      Repository(repo, request)
    }
  }
}
