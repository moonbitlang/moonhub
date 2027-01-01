///|
#derive(ToJson(fields(output_schema(rename="outputSchema"), input_schema(rename="inputSchema"))))
priv struct ToolDefinition {
  name : String
  description : String
  output_schema : JsonSchema
  input_schema : JsonSchema
  annotations : ToolAnnotations
}

///|
#derive(ToJson(fields(read_only_hint(rename="readOnlyHint"), destructive_hint(rename="destructiveHint"), open_world_hint(rename="openWorldHint"))))
priv struct ToolAnnotations {
  read_only_hint : Bool
  destructive_hint : Bool
  open_world_hint : Bool
}

///|
priv struct Tool {
  call : ToolKind
  outputs : Array[Output]
  description : String
  permission : String
  arguments : Array[ArgumentSpec]
}

///|
fn Tool::definition(self : Tool) -> ToolDefinition {
  let properties = properties(self.arguments)
  let access = match self.call {
    CreateRepository => " and namespace management access."
    SetRepositoryVisibility
    | ListBranchProtection
    | SetBranchProtection
    | RemoveBranchProtection =>
      " and repository team owner or administrator access."
    ListSshKeys | AddSshKey | RevokeSshKey | ListOrgs | CreateOrg =>
      " for the authenticated account."
    GetOrg
    | ListOrgMembers
    | ListOrgTeams
    | GetOrgTeam
    | ListOrgTeamMembers
    | ListOrgTeamRepos => " and organization membership."
    RenameOrg
    | SetOrgMemberRole
    | RemoveOrgMember
    | CreateOrgTeam
    | UpdateOrgTeam
    | DeleteOrgTeam
    | SetOrgTeamRepo
    | RemoveOrgTeamRepo => " and organization owner or administrator access."
    SetOrgTeamMember | RemoveOrgTeamMember =>
      " and organization administrator or team maintainer access."
    ListCollaborators | SetCollaborator | RemoveCollaborator =>
      " and repository administrator or maintainer access."
    _ => " and existing repository access."
  }
  let read_only = self.permission == "read" || self.call is ListSshKeys
  {
    name: self.call.name(),
    description: self.description +
    " Requires " +
    self.permission +
    " token permission" +
    access,
    output_schema: self.output_schema(),
    input_schema: {
      ..empty_schema,
      kind: Some(Single("object")),
      properties: Some(properties),
      required: Some(self.arguments.filter(a => a.required).map(a => a.name)),
      additional: Some(Closed),
    },
    annotations: {
      read_only_hint: read_only,
      destructive_hint: !read_only,
      open_world_hint: self.permission == "execute",
    },
  }
}

///|
let repository_arg : ArgumentSpec = required(
  "repository",
  Text,
  description="Repository path, owner/name",
)

///|
let merge_confirmation_arg : ArgumentSpec = required(
  "edit_version",
  Edit,
  description="Observed MR metadata version as a canonical decimal string. Confirm closing_issue_numbers from the same moonhub_get_merge_request result, even when empty. Stale metadata is rejected.",
)

///|
let mr_description_arg : ArgumentSpec = optional(
  "description",
  Text,
  description="MR Markdown description. Use Closes #123, Fixes #123 or Resolves #123 to close same-repository issues only after successful merge. Keywords are case-insensitive; comma/and-separated numbers are supported. Code, quoted lines and HTML comments are ignored. Response closing_issue_numbers lists parsed references; missing/already closed issues are skipped.",
)

///|
// One deterministic catalog supplies both discovery and input validation. Tools
// never accept arbitrary URLs, paths, SQL, or commands from the caller.
fn tool_catalog() -> Array[Tool] {
  [
    {
      call: GetUser,
      outputs: [CurrentUserResponse],
      description: "Get the authenticated account.",
      permission: "read",
      arguments: [],
    },
    {
      call: ListRepositories,
      outputs: [RepositoryPage],
      description: "List ready repositories visible to the account. Filter by namespace and use page to continue when has_more is true.",
      permission: "read",
      arguments: [optional("namespace", Text), optional("page", Page)],
    },
    {
      call: ListSshKeys,
      outputs: [SshKeys],
      description: "List the authenticated account's SSH public key fingerprints and status.",
      permission: "ssh",
      arguments: [],
    },
    {
      call: AddSshKey,
      outputs: [KeyCreated],
      description: "Register an OpenSSH Ed25519 public key for this account. Requires explicit user intent.",
      permission: "ssh",
      arguments: [required("title", Text), required("public_key", Text)],
    },
    {
      call: RevokeSshKey,
      outputs: [KeyRevoked],
      description: "Revoke an SSH key belonging to this account. Requires explicit user intent.",
      permission: "ssh",
      arguments: [required("key_id", Positive)],
    },
    {
      call: GetRepository,
      outputs: [RepositoryResponse],
      description: "Read a repository's visibility, provisioning state, default branch and SSH clone URL. Namespace managers can also inspect pending and failed repositories.",
      permission: "read",
      arguments: [repository_arg],
    },
    {
      call: ListRepositoryBranches,
      outputs: [BranchPage],
      description: "List branches in a repository. Use page to continue when has_more is true.",
      permission: "read",
      arguments: [repository_arg, optional("page", Page)],
    },
    {
      call: GetRepositoryTree,
      outputs: [RepositoryTree],
      description: "List one directory at a branch, tag or full commit SHA. Omit ref for the default branch and path for the root. The returned SHA pins subsequent reads.",
      permission: "read",
      arguments: [
        repository_arg,
        optional("ref", Text),
        optional("path", Text),
        optional("page", Page),
      ],
    },
    {
      call: GetRepositoryFile,
      outputs: [RepositoryFile],
      description: "Read a repository file of up to 256 KiB. Omit ref for the default branch. Inspect encoding for UTF-8 text or base64 bytes.",
      permission: "read",
      arguments: [repository_arg, required("path", Text), optional("ref", Text)],
    },
    {
      call: ListRepositoryCommits,
      outputs: [CommitPage],
      description: "List commits starting from a branch, tag or full commit SHA. Omit ref for the default branch. Use page to continue when has_more is true.",
      permission: "read",
      arguments: [repository_arg, optional("ref", Text), optional("page", Page)],
    },
    {
      call: ListBranchProtection,
      outputs: [BranchRules],
      description: "List branch protection rules and their approval and check requirements.",
      permission: "read",
      arguments: [repository_arg],
    },
    {
      call: SetBranchProtection,
      outputs: [ProtectionResult],
      description: "Create or replace the entire protection rule for an exact branch name. Read the current rule before editing. Requires explicit user intent.",
      permission: "write",
      arguments: [
        repository_arg,
        required("branch", Text),
        required("required_approvals", Choice(["0", "1"])),
        required("allow_self_approval", Flag),
        optional("dismiss_stale_approvals", Flag),
        optional("require_last_push_approval", Flag),
        optional("preserve_approvals_on_equivalent_rebase", Flag),
        optional("check_policy", Choice(["candidate", "strict", "loose"])),
        required(
          "required_checks",
          Checks,
          description="Required workflow or named job/check selectors. Use an empty array to clear them.",
        ),
        optional(
          "merge_queue",
          Queue,
          description="Omit to preserve, null to disable, or supply an object to enable with defaults.",
        ),
      ],
    },
    {
      call: RemoveBranchProtection,
      outputs: [ProtectionResult],
      description: "Remove the protection rule for an exact branch name. Requires explicit user intent.",
      permission: "write",
      arguments: [repository_arg, required("branch", Text)],
    },
    {
      call: CreateRepository,
      outputs: [RepositoryResponse],
      description: "Queue an empty repository in a personal or organization namespace. Visibility defaults to private. Poll moonhub_get_repository until state is ready before pushing.",
      permission: "write",
      arguments: [
        repository_arg,
        optional(
          "visibility",
          Choice(["private", "public"]),
          default_value="private",
        ),
      ],
    },
    {
      call: SetRepositoryVisibility,
      outputs: [RepositoryResponse],
      description: "Change a repository's visibility between private and public. Making a repository public exposes its code, issues, merge requests and releases to anonymous readers; making it private revokes anonymous access. Requires explicit user intent.",
      permission: "write",
      arguments: [
        repository_arg,
        required("visibility", Choice(["private", "public"])),
      ],
    },
    {
      call: Repository(ListMergeQueue),
      outputs: [MergeQueue],
      description: "List a protected branch's active merge queue and candidate workflow runs.",
      permission: "read",
      arguments: [repository_arg, required("branch", Text)],
    },
    {
      call: Repository(JumpMergeQueue),
      outputs: [MergeRequestResponse],
      description: "Add an eligible merge request to the front of the queue using the same observed comparison and edit_version as merge. Requires explicit user intent to merge.",
      permission: "merge",
      arguments: [
        repository_arg,
        required("number", Positive),
        required("sha", Sha),
        required("target", Text),
        required(
          "merge_base_sha",
          Sha,
          description="Merge base of the inspected comparison.",
        ),
        required(
          "check_generation",
          Version,
          description="Generation from the same observation as sha and target.",
        ),
        merge_confirmation_arg,
      ],
    },
    {
      call: Repository(RemoveMergeQueueEntry),
      outputs: [MergeRequestResponse],
      description: "Remove a merge request from the queue using its observed entry ID.",
      permission: "write",
      arguments: [
        repository_arg,
        required("number", Positive),
        required("queue_entry", Positive),
      ],
    },
    {
      call: Repository(ListMergeRequests),
      outputs: [MergeRequests],
      description: "List merge requests; status is open (default), closed or merged.",
      permission: "read",
      arguments: [
        repository_arg,
        optional("status", Choice(["open", "closed", "merged"])),
        optional("page", Page),
      ],
    },
    {
      call: Repository(GetMergeRequest),
      outputs: [CompactMergeRequest],
      description: "Read a merge request, activity and checks, including head, base, merge_base_sha, check_generation, edit_version and closing_issue_numbers parsed from its description. Existing open issues in that list close only after successful merge.",
      permission: "read",
      arguments: [
        repository_arg,
        required("number", Positive),
        optional("page", Page),
      ],
    },
    {
      call: Repository(ListMergeRequestCommits),
      outputs: [MergeCommits],
      description: "List commits in the current or saved comparison. Use page to continue when has_more is true.",
      permission: "read",
      arguments: [
        repository_arg,
        required("number", Positive),
        optional("base_sha", Sha),
        optional("head_sha", Sha),
        optional("target", Text),
        optional("target_sha", Sha),
        optional("commit", Sha),
        optional("page", Page),
      ],
    },
    {
      call: Repository(GetMergeRequestDiff),
      outputs: [PatchDiff, DiffManifest, FileDiff],
      description: "Read the current three-dot diff, one commit, or a fixed range identified by base_sha, head_sha and target.",
      permission: "read",
      arguments: [
        repository_arg,
        required("number", Positive),
        optional("base_sha", Sha),
        optional("head_sha", Sha),
        optional("target", Text),
        optional("target_sha", Sha),
        optional("commit", Sha),
        optional("format", Choice(["patch", "structured"])),
        optional("file_id", Text),
        optional("page", Page),
        optional("mode", Choice(["lexical", "ast", "line"])),
        optional("ignore_comments", Flag),
        optional("ignore_tests", Flag),
        optional("context_lines", Context),
      ],
    },
    {
      call: Repository(GetMergeRequestChecks),
      outputs: [MergeChecksResponse],
      description: "Read checks and merge readiness for the current head and target.",
      permission: "read",
      arguments: [repository_arg, required("number", Positive)],
    },
    {
      call: Repository(GetMergeRequestStack),
      outputs: [MergeStackResponse],
      description: "Read the implicit stacked PR chain (up to depth 16) containing a merge request, including cycle/fork/depth flags.",
      permission: "read",
      arguments: [repository_arg, required("number", Positive)],
    },
    {
      call: Repository(WaitMergeRequestChecks),
      outputs: [WaitChecks, CheckTimeout],
      description: "Wait for the observed head and target branch to become ready or blocked. Timeout is 1 to 25 seconds (default 25). A timed_out result can be followed by another wait with the same sha and target.",
      permission: "read",
      arguments: [
        repository_arg,
        required("number", Positive),
        optional("timeout", Timeout),
        optional("sha", Sha),
        optional("target", Text),
      ],
    },
    {
      call: Repository(ListMergeDiscussions),
      outputs: [Discussions, DiscussionPage],
      description: "List MR discussions, or read a full discussion by ID; page selects the list page or the 50-reply detail page. filter is all (default), unresolved or resolved.",
      permission: "read",
      arguments: [
        repository_arg,
        required("number", Positive),
        optional("page", Page),
        optional("filter", Choice(["all", "unresolved", "resolved"])),
        optional("discussion", Positive),
      ],
    },
    {
      call: Repository(ListIssues),
      outputs: [Issues],
      description: "List issues; status is open (default) or closed; assigned may be me.",
      permission: "read",
      arguments: [
        repository_arg,
        optional("status", Choice(["open", "closed"])),
        optional("page", Page),
        optional("q", Text),
        optional("assigned", Choice(["me", ""])),
      ],
    },
    {
      call: Repository(GetIssue),
      outputs: [IssueDetail],
      description: "Read an issue and activity, including its edit_version.",
      permission: "read",
      arguments: [
        repository_arg,
        required("number", Positive),
        optional("page", Page),
      ],
    },
    {
      call: Repository(ListRuns),
      outputs: [Runs],
      description: "List up to 50 CI runs per page.",
      permission: "read",
      arguments: [repository_arg, optional("page", Page)],
    },
    {
      call: Repository(GetRun),
      outputs: [CompactRunDetail],
      description: "Read a CI run and its job attempt IDs.",
      permission: "read",
      arguments: [repository_arg, required("number", Positive)],
    },
    {
      call: Repository(WatchRun),
      outputs: [WatchRun, RunTimeout],
      description: "Wait for a CI run to finish or require deployment approval. Returns success, failure, cancellation, deployment block or timeout. Timeout is 1 to 25 seconds (default 25).",
      permission: "read",
      arguments: [
        repository_arg,
        required("number", Positive),
        optional("timeout", Timeout),
      ],
    },
    {
      call: Repository(GetRunLogs),
      outputs: [LogPage],
      description: "Read a bounded CI log page; after defaults to 0.",
      permission: "read",
      arguments: [
        repository_arg,
        required("number", Positive),
        required("attempt", Positive),
        optional("after", Nonnegative),
      ],
    },
    {
      call: Repository(GetRunAcceptanceReports),
      outputs: [RunAcceptanceReports],
      description: "Read structured RFC 0004 acceptance reports and live evidence availability for a CI run. Optionally pass attempt to inspect one historical attempt within that run. Reports are read-only data and never authorize merge or code changes.",
      permission: "read",
      arguments: [
        repository_arg,
        required("number", Positive),
        optional("attempt", Positive),
      ],
    },
    {
      call: Repository(GetRunReports),
      outputs: [RunReportsResponse],
      description: "Read persisted structured CI step summaries and file/line annotations (compiler errors, test failures, warnings) for a workflow run. Optionally pass attempt to inspect one historical attempt.",
      permission: "read",
      arguments: [
        repository_arg,
        required("number", Positive),
        optional("attempt", Positive),
      ],
    },
    {
      call: ListInbox,
      outputs: [InboxPage],
      description: "Read notifications; filter defaults to unread.",
      permission: "read",
      arguments: [
        optional("filter", Choice(["unread", "all", "reviews", "assigned"])),
        optional("page", Page),
      ],
    },
    {
      call: MarkNotificationRead,
      outputs: [NotificationLink],
      description: "Mark an owned notification read.",
      permission: "write",
      arguments: [required("number", Positive)],
    },
    {
      call: Repository(CreateIssue),
      outputs: [IssueResponse],
      description: "Create an issue; assignee defaults to 0 (unassigned).",
      permission: "write",
      arguments: [
        repository_arg,
        required("title", Text),
        optional("description", Text),
        optional("assignee", NullableId),
      ],
    },
    {
      call: Repository(CommentIssue),
      outputs: [IssueResponse],
      description: "Add an issue comment.",
      permission: "write",
      arguments: [
        repository_arg,
        required("number", Positive),
        required("body", Text),
      ],
    },
    {
      call: Repository(EditIssue),
      outputs: [IssueResponse],
      description: "Edit an issue using the last observed edit_version.",
      permission: "write",
      arguments: [
        repository_arg,
        required("number", Positive),
        required("edit_version", Edit),
        optional("title", Text),
        optional("description", Text),
        optional("assignee", NullableId),
      ],
    },
    {
      call: Repository(CloseIssue),
      outputs: [IssueResponse],
      description: "Close an issue using the last observed edit_version.",
      permission: "write",
      arguments: [
        repository_arg,
        required("number", Positive),
        required("edit_version", Edit),
      ],
    },
    {
      call: Repository(ReopenIssue),
      outputs: [IssueResponse],
      description: "Reopen an issue using the last observed edit_version.",
      permission: "write",
      arguments: [
        repository_arg,
        required("number", Positive),
        required("edit_version", Edit),
      ],
    },
    {
      call: Repository(CreateMergeRequest),
      outputs: [MergeRequestResponse],
      description: "Create an MR without authorizing CI execution; draft is true or false (default). To close issues on successful merge, put Closes #123, Fixes #123 or Resolves #123 in description. The optional issue argument only links an issue. Returns closing_issue_numbers.",
      permission: "write",
      arguments: [
        repository_arg,
        required("title", Text),
        required("source", Text),
        required("target", Text),
        mr_description_arg,
        optional("draft", Flag),
        optional(
          "issue",
          Positive,
          description="Optional related issue number as a canonical decimal string. This only links the issue; use Closes #123 in description to close it on merge.",
        ),
      ],
    },
    {
      call: Repository(ReviewMergeRequest),
      outputs: [MergeRequestResponse],
      description: "Submit a review using commit_id, merge_base_sha, target and check_generation from one observation. Inspect the diff again after a conflict.",
      permission: "write",
      arguments: [
        repository_arg,
        required("number", Positive),
        required("commit_id", Sha),
        required("merge_base_sha", Sha),
        required("target", Text),
        required(
          "check_generation",
          Version,
          description="Generation observed with the reviewed commit, target and merge base.",
        ),
        required(
          "decision",
          Choice(["approved", "changes_requested", "withdrawn", "comment"]),
        ),
        optional("body", Text),
      ],
    },
    {
      call: Repository(RequestMergeReview),
      outputs: [MergeRequestResponse],
      description: "Request a review from a contributor or an organization team (expanding eligible team members). Repeating a pending request is idempotent.",
      permission: "write",
      arguments: [
        repository_arg,
        required("number", Positive),
        optional(
          "reviewer",
          Positive,
          description="Account ID of an eligible repository contributor.",
        ),
        optional(
          "team_slug",
          Text,
          description="Organization team slug (or @org/team) granted access to this repository.",
        ),
      ],
    },
    {
      call: Repository(CommentMergeRequest),
      outputs: [MergeRequestResponse, DiscussionMutationResult],
      description: "Comment on a merge request. Include the observed range, target and line coordinates for an inline discussion.",
      permission: "write",
      arguments: [
        repository_arg,
        required("number", Positive),
        optional("base_sha", Sha),
        optional("head_sha", Sha),
        optional("target", Text),
        optional("target_sha", Sha),
        required("body", Text),
        optional("commit", Sha),
        optional("path", Text),
        optional("side", Choice(["old", "new"])),
        optional("start_line", Positive),
        optional("end_line", Positive),
        optional("document_id", Text),
        optional("file_id", Text),
        optional("hunk_id", Text),
        optional("diff_page", Page),
        optional("mode", Choice(["lexical", "ast", "line"])),
        optional("ignore_comments", Flag),
        optional("ignore_tests", Flag),
        optional("context_lines", Context),
      ],
    },
    {
      call: Repository(EditMergeRequest),
      outputs: [MergeRequestResponse],
      description: "Edit MR title, description or target branch using the last observed edit_version. Add or remove Closes #123 / Fixes #123 / Resolves #123 in description to change which issues close on successful merge. Returns closing_issue_numbers.",
      permission: "write",
      arguments: [
        repository_arg,
        required("number", Positive),
        required("edit_version", Edit),
        optional("title", Text),
        mr_description_arg,
        optional("target", Text),
      ],
    },
    {
      call: Repository(ReplyMergeDiscussion),
      outputs: [DiscussionMutationResult],
      description: "Reply to an MR discussion.",
      permission: "write",
      arguments: [
        repository_arg,
        required("number", Positive),
        required("discussion", Positive),
        required("body", Text),
      ],
    },
    {
      call: Repository(ResolveMergeDiscussion),
      outputs: [DiscussionMutationResult],
      description: "Resolve an MR discussion using its observed state_version.",
      permission: "write",
      arguments: [
        repository_arg,
        required("number", Positive),
        required("discussion", Positive),
        required("state_version", State),
      ],
    },
    {
      call: Repository(ReopenMergeDiscussion),
      outputs: [DiscussionMutationResult],
      description: "Reopen an MR discussion using its observed state_version.",
      permission: "write",
      arguments: [
        repository_arg,
        required("number", Positive),
        required("discussion", Positive),
        required("state_version", State),
      ],
    },
    {
      call: Repository(ListVariables),
      outputs: [Variables],
      description: "List readable repository configuration variables and their values. Values are not secrets.",
      permission: "read",
      arguments: [repository_arg],
    },
    {
      call: Repository(
        SetVariable({
          decode: args => {
            name: string_arg(args, "name"),
            value: string_arg(args, "value"),
            version: argument(args, "version"),
          },
          handle: (pool, actor, repo, request) => {
            let saved = @runtime.save_variable(
              pool,
              actor,
              repo,
              request.name,
              request.value,
              request.version.0,
            )
            @dto.variable_response(saved)
          },
        }),
      ),
      outputs: [Variable],
      description: "Save a nonsecret repository configuration variable using its observed version (0 creates). Requires repository owner/admin access; use secrets for credentials.",
      permission: "write",
      arguments: [
        repository_arg,
        required("name", Text),
        required("value", Text),
        required("version", Nonnegative),
      ],
    },
    {
      call: Repository(DeleteVariable),
      outputs: [Acknowledgement],
      description: "Delete a repository configuration variable using its observed version. Requires repository owner/admin access.",
      permission: "write",
      arguments: [
        repository_arg,
        required("name", Text),
        required("version", Version),
      ],
    },
    {
      call: Repository(CreateRun),
      outputs: [RunResponse],
      description: "Execute repository workflow code in CI. Requires explicit user intent to execute.",
      permission: "execute",
      arguments: [
        repository_arg,
        required("branch", Text),
        required("workflow", Text),
        optional(
          "inputs",
          Inputs,
          description="Dispatch inputs allow up to \{@dispatch.MaxBytes} UTF-8 bytes. The selected workflow determines defaults and types.",
        ),
        optional(
          "jobs",
          Jobs,
          description="Original workflow job IDs to run, including dependencies, without modifying repository files.",
        ),
      ],
    },
    {
      call: Repository(RerunRun),
      outputs: [RunResponse],
      description: "Execute a CI run again. Requires explicit user intent to execute.",
      permission: "execute",
      arguments: [repository_arg, required("number", Positive)],
    },
    {
      call: Repository(CancelRun),
      outputs: [RunResponse],
      description: "Cancel a CI run.",
      permission: "execute",
      arguments: [repository_arg, required("number", Positive)],
    },
    {
      call: Repository(ApproveMergeChecks),
      outputs: [MergeRequestResponse],
      description: "Authorize workflow code execution for the observed head, target and check generation.",
      permission: "execute",
      arguments: [
        repository_arg,
        required("number", Positive),
        required("sha", Sha),
        required("target", Text),
        required("check_generation", Version),
      ],
    },
    {
      call: ListOrgs,
      outputs: [Orgs],
      description: "List organizations the authenticated account belongs to.",
      permission: "read",
      arguments: [],
    },
    {
      call: GetOrg,
      outputs: [OrgSummary],
      description: "Read an organization's metadata, member count, repository count, and caller role.",
      permission: "read",
      arguments: [required("org", Text, description="Organization handle.")],
    },
    {
      call: CreateOrg,
      outputs: [OrgSummary],
      description: "Create a new organization namespace owned by the authenticated account. Requires explicit user intent.",
      permission: "write",
      arguments: [
        required("org", Text, description="Organization handle."),
        required(
          "display_name",
          Text,
          description="Organization display name (1-100 characters).",
        ),
      ],
    },
    {
      call: RenameOrg,
      outputs: [OrgSummary],
      description: "Update an organization's display name or default repository permission. Requires explicit user intent.",
      permission: "write",
      arguments: [
        required("org", Text, description="Organization handle."),
        optional(
          "display_name",
          Text,
          description="New display name (1-100 characters).",
        ),
        optional(
          "default_repo_permission",
          Choice(["none", "read", "write"]),
          description="Default repository permission for organization members.",
        ),
      ],
    },
    {
      call: ListOrgMembers,
      outputs: [OrgMembers],
      description: "List members and roles of an organization.",
      permission: "read",
      arguments: [required("org", Text, description="Organization handle.")],
    },
    {
      call: SetOrgMemberRole,
      outputs: [OrgMember],
      description: "Change an organization member's role. Enforces owner/admin boundaries and last-owner protection. Requires explicit user intent.",
      permission: "write",
      arguments: [
        required("org", Text, description="Organization handle."),
        required("username", Text, description="Member username."),
        required(
          "role",
          Choice(["owner", "admin", "member"]),
          description="Target organization role.",
        ),
      ],
    },
    {
      call: RemoveOrgMember,
      outputs: [Acknowledgement],
      description: "Remove a member from an organization. Enforces owner/admin boundaries and last-owner protection. Requires explicit user intent.",
      permission: "write",
      arguments: [
        required("org", Text, description="Organization handle."),
        required("username", Text, description="Member username."),
      ],
    },
    {
      call: ListOrgTeams,
      outputs: [OrgTeams],
      description: "List flat teams within an organization.",
      permission: "read",
      arguments: [required("org", Text, description="Organization handle.")],
    },
    {
      call: GetOrgTeam,
      outputs: [OrgTeam],
      description: "Get metadata and counts for a team within an organization.",
      permission: "read",
      arguments: [
        required("org", Text, description="Organization handle."),
        required("team", Text, description="Team slug."),
      ],
    },
    {
      call: CreateOrgTeam,
      outputs: [OrgTeam],
      description: "Create a flat team within an organization. Requires explicit user intent.",
      permission: "write",
      arguments: [
        required("org", Text, description="Organization handle."),
        required(
          "slug",
          Text,
          description="Lowercase team slug (1-40 chars, letters/numbers/hyphens).",
        ),
        required(
          "display_name",
          Text,
          description="Team display name (1-100 characters).",
        ),
        optional(
          "description",
          Text,
          description="Optional team description (up to 500 characters).",
        ),
      ],
    },
    {
      call: UpdateOrgTeam,
      outputs: [OrgTeam],
      description: "Update a team's slug, display name, or description. Requires explicit user intent.",
      permission: "write",
      arguments: [
        required("org", Text, description="Organization handle."),
        required("team", Text, description="Current team slug."),
        optional("slug", Text, description="Updated team slug."),
        optional("display_name", Text, description="Updated team display name."),
        optional("description", Text, description="Updated team description."),
      ],
    },
    {
      call: DeleteOrgTeam,
      outputs: [Acknowledgement],
      description: "Delete a team from an organization. Requires explicit user intent.",
      permission: "write",
      arguments: [
        required("org", Text, description="Organization handle."),
        required("team", Text, description="Team slug."),
      ],
    },
    {
      call: ListOrgTeamMembers,
      outputs: [OrgTeamMembers],
      description: "List members and roles of an organization team.",
      permission: "read",
      arguments: [
        required("org", Text, description="Organization handle."),
        required("team", Text, description="Team slug."),
      ],
    },
    {
      call: SetOrgTeamMember,
      outputs: [OrgTeamMember],
      description: "Add an organization member to a team or update their team role. Requires explicit user intent.",
      permission: "write",
      arguments: [
        required("org", Text, description="Organization handle."),
        required("team", Text, description="Team slug."),
        required("username", Text, description="Organization member username."),
        optional(
          "role",
          Choice(["member", "maintainer"]),
          description="Team role (default: member).",
        ),
      ],
    },
    {
      call: RemoveOrgTeamMember,
      outputs: [Acknowledgement],
      description: "Remove a member from an organization team. Requires explicit user intent.",
      permission: "write",
      arguments: [
        required("org", Text, description="Organization handle."),
        required("team", Text, description="Team slug."),
        required("username", Text, description="Member username."),
      ],
    },
    {
      call: ListOrgTeamRepos,
      outputs: [OrgTeamRepos],
      description: "List repositories assigned to an organization team.",
      permission: "read",
      arguments: [
        required("org", Text, description="Organization handle."),
        required("team", Text, description="Team slug."),
      ],
    },
    {
      call: SetOrgTeamRepo,
      outputs: [OrgTeamRepo],
      description: "Grant or update a team's permission on a repository in the same organization. Requires explicit user intent.",
      permission: "write",
      arguments: [
        required("org", Text, description="Organization handle."),
        required("team", Text, description="Team slug."),
        required(
          "repo",
          Text,
          description="Repository name in the organization.",
        ),
        required(
          "role",
          Choice(["read", "write", "maintain"]),
          description="Repository permission level.",
        ),
      ],
    },
    {
      call: RemoveOrgTeamRepo,
      outputs: [Acknowledgement],
      description: "Revoke a team's permission on a repository. Requires explicit user intent.",
      permission: "write",
      arguments: [
        required("org", Text, description="Organization handle."),
        required("team", Text, description="Team slug."),
        required(
          "repo",
          Text,
          description="Repository name in the organization.",
        ),
      ],
    },
    {
      call: ListCollaborators,
      outputs: [Collaborators],
      description: "List external single-repository collaborators and their roles.",
      permission: "read",
      arguments: [repository_arg],
    },
    {
      call: SetCollaborator,
      outputs: [Collaborator],
      description: "Add or update an external single-repository collaborator role. Requires explicit user intent.",
      permission: "write",
      arguments: [
        repository_arg,
        required("username", Text, description="Collaborator username."),
        required(
          "role",
          Choice(["read", "write", "maintain"]),
          description="Single-repository collaborator role.",
        ),
      ],
    },
    {
      call: RemoveCollaborator,
      outputs: [Acknowledgement],
      description: "Remove an external single-repository collaborator. Requires explicit user intent.",
      permission: "write",
      arguments: [
        repository_arg,
        required("username", Text, description="Collaborator username."),
      ],
    },
    {
      call: Repository(MergeMergeRequest),
      outputs: [MergeRequestResponse],
      description: "Submit an MR merge for the observed head, target, merge base and generation, subject to branch rules and checks. Successful merge closes existing open same-repository issues declared by Closes/Fixes/Resolves #123 in description; inspect closing_issue_numbers and pass the observed edit_version to confirm closures. Requires explicit user intent to merge.",
      permission: "merge",
      arguments: [
        repository_arg,
        required("number", Positive),
        required("sha", Sha),
        required("target", Text),
        required(
          "merge_base_sha",
          Sha,
          description="Merge base of the inspected comparison.",
        ),
        required(
          "check_generation",
          Version,
          description="Generation from the same observation as sha and target.",
        ),
        merge_confirmation_arg,
      ],
    },
  ]
}

///|
async fn mcp_require_org(
  pool : @database.Database,
  org : String,
) -> @identity.TeamSummary {
  guard @identity.get_team_by_name_key(pool, org.trim().to_owned())
    is Some(team) &&
    team.kind == "org" else {
    raise @domain.NotFound(message="organization not found")
  }
  team
}

///|
async fn mcp_org_summary(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  team : @identity.TeamSummary,
) -> @v1.OrgSummary {
  let member_count = @identity.count_team_members(pool, team)
  let repos = @repository.namespace_repositories(pool, Some(actor), team, false)
  let role = @identity.team_role(pool, actor, team.id)
  {
    id: @v1.ResourceId::new(team.organization_id.unwrap_or(team.id)),
    name_key: team.name_key,
    display_name: team.display_name,
    kind: team.kind,
    default_repo_permission: team.default_repo_permission,
    member_count: @v1.Count::new(member_count),
    repository_count: @v1.Count::new(repos.length().to_int64()),
    role,
  }
}

///|
fn string_arg(
  args : Map[String, Json],
  key : String,
  fallback? : String,
) -> String raise {
  match args.get(key) {
    Some(String(value)) => value
    None if fallback is Some(value) => value
    _ => raise @domain.BadRequest(message="String argument required: " + key)
  }
}

///|
fn tool_repo(args : Map[String, Json]) -> @domain.RepoId raise {
  guard string_arg(args, "repository").split_once("/") is Some((owner, name)) &&
    @domain.valid_repo_owner(owner.to_owned()) &&
    @domain.valid_repo_name(name.to_owned()) else {
    raise @domain.BadRequest(message="repository must be owner/name")
  }
  { owner: owner.to_owned(), name: name.to_owned(), }
}

///|
async fn invoke_tool(
  pool : @database.Database,
  root : String,
  coordinator : @runtime.Coordinator,
  diff_executor : @gitops.DiffExecutor,
  addresses : @repository.SshAddressConfig,
  actor : @domain.CurrentUser,
  call : ToolCall,
  token~ : String,
) -> &ToJson {
  let (repo, action) = match call {
    GetUser => {
      let info = @identity.authenticate_access_token_summary(
        pool, token, "read",
      )
      return @v1.CurrentUserResponse::{
        id: info.actor.id,
        username: info.actor.name_key,
        display_name: info.actor.display_name,
        token: Some({
          permissions: info.permissions,
          expires_at: @dto.timestamp(info.expires_at),
          repository: Nullable(None),
        }),
      }
    }
    ListRepositories(namespace_filter, page) => {
      let (items, has_more) = @repository.list_accessible_repositories(
        pool, actor, namespace_filter, page,
      )
      return @v1.PageResponse::{
        items: items.map(repo => repo.path()),
        has_more,
      }
    }
    ListSshKeys =>
      return @v1.ListResponse::{
        items: @ssh.user_ssh_keys(pool, actor).map(@dto.ssh_key_response),
      }
    AddSshKey(title, public_key) => {
      let title = title.trim().to_owned()
      let key = @ssh.parse_ssh_public_key(public_key)
      let id = @ssh.add_ssh_key(pool, actor, title, key)
      return @v1.KeyCreated::{
        id: @v1.ResourceId::new(id),
        title,
        fingerprint: key.fingerprint,
      }
    }
    RevokeSshKey(id) => {
      @ssh.revoke_own_ssh_key(pool, actor, id.0)
      return @v1.KeyRevoked::{ id, revoked: true, }
    }
    GetRepository(repo) =>
      return @repository.repository_details(pool, root, actor, repo, addresses)
    Content(repo, request) => {
      let scope = @repository.repository_scope(pool, actor, repo)
      return @repository.read_repository_content(
        pool, root, actor, scope, request,
      )
    }
    ListBranchProtection(repo) => {
      let scope = @repository.repository_scope(pool, actor, repo)
      return @v1.ListResponse::{
        items: @collaboration.managed_branch_rules(pool, actor, scope).map(
          @dto.branch_rule_response,
        ),
      }
    }
    Protection(repo, branch, input) => {
      let scope = @repository.repository_scope(pool, actor, repo)
      return @commands.protect_branch(
        pool, root, actor, scope, branch, token, input,
      )
    }
    CreateRepository(input) =>
      return @commands.create_repository(
        pool, root, actor, addresses, token, input,
      )
    SetRepositoryVisibility(repo, input) =>
      return @repository.set_repository_visibility(
        pool,
        root,
        actor,
        repo,
        input.visibility,
        addresses,
        write_token=token,
      )
    ListInbox(filter, page) => {
      let rows = @collaboration.inbox_items(pool, actor, filter, page)
      return @dto.inbox_page(
        rows,
        @collaboration.unread_notification_count(pool, actor),
      )
    }
    MarkNotificationRead(number) =>
      return @v1.NotificationLink::{
        url: @collaboration.mark_notification_read(pool, actor, number.0).url(),
      }
    ListOrgs => {
      let teams = @identity.list_teams(pool, actor)
      let items : Array[@v1.OrgSummary] = []
      for team in teams {
        items.push(mcp_org_summary(pool, actor, team))
      }
      return @v1.ListResponse::{ items, }
    }
    GetOrg(org) => {
      let team = mcp_require_org(pool, org)
      @identity.require_team_member_access(pool, actor, team)
      return mcp_org_summary(pool, actor, team)
    }
    CreateOrg(org, display_name) => {
      let name_key = org.trim().to_owned()
      let display_name = display_name.trim().to_owned()
      guard @domain.valid_name_key(name_key) else {
        raise @domain.BadRequest(
          message="Invalid namespace name; assets, api and twirp are reserved for system routes.",
        )
      }
      guard @identity.create_team(pool, actor, name_key, display_name) else {
        raise @commands.MergeConflict(
          code="conflict",
          message="organization already exists",
        )
      }
      let team = mcp_require_org(pool, name_key)
      return mcp_org_summary(pool, actor, team)
    }
    RenameOrg(org, display_name, default_repo_permission) => {
      let team = mcp_require_org(pool, org)
      let updated = @identity.update_org_settings(
        pool,
        actor,
        team,
        display_name.unwrap_or(team.display_name),
        default_repo_permission.unwrap_or(team.default_repo_permission),
      )
      return mcp_org_summary(pool, actor, updated)
    }
    ListOrgMembers(org) => {
      let team = mcp_require_org(pool, org)
      @identity.require_team_member_access(pool, actor, team)
      let members = @identity.list_team_members(pool, team)
      return @v1.ListResponse::{
        items: members.map(item => {
          (
            {
              user_id: item.user_id,
              name_key: item.name_key,
              display_name: item.display_name,
              role: item.role,
            } : @v1.OrgMember)
        }),
      }
    }
    SetOrgMemberRole(org, username, role) => {
      let team = mcp_require_org(pool, org)
      let target = @identity.active_user_by_name(pool, username)
      @identity.update_team_member_role(pool, actor, team, target.id, role)
      let updated_role = @identity.team_role(pool, target, team.id).unwrap_or(
        role,
      )
      return @v1.OrgMember::{
        user_id: target.id,
        name_key: target.name_key,
        display_name: target.display_name,
        role: updated_role,
      }
    }
    RemoveOrgMember(org, username) => {
      let team = mcp_require_org(pool, org)
      let target = @identity.active_user_by_name(pool, username)
      @identity.remove_team_member(pool, actor, team, target.id)
      return @v1.Acknowledgement::{ ok: true, }
    }
    ListOrgTeams(org) => {
      let team = mcp_require_org(pool, org)
      let items = @identity.list_org_teams(pool, actor, team)
      return @v1.ListResponse::{
        items: items.map(item => {
          (
            {
              id: @v1.ResourceId::new(item.id),
              slug: item.slug,
              display_name: item.display_name,
              description: item.description,
              member_count: @v1.Count::new(item.member_count),
              repository_count: @v1.Count::new(item.repository_count),
              created_at: @dto.timestamp(item.created_at),
              updated_at: @dto.timestamp(item.updated_at),
            } : @v1.OrgTeamSummary)
        }),
      }
    }
    GetOrgTeam(org, slug) => {
      let team = mcp_require_org(pool, org)
      let item = @identity.get_org_team(pool, actor, team, slug)
      return @v1.OrgTeamSummary::{
        id: @v1.ResourceId::new(item.id),
        slug: item.slug,
        display_name: item.display_name,
        description: item.description,
        member_count: @v1.Count::new(item.member_count),
        repository_count: @v1.Count::new(item.repository_count),
        created_at: @dto.timestamp(item.created_at),
        updated_at: @dto.timestamp(item.updated_at),
      }
    }
    CreateOrgTeam(org, slug, display_name, description) => {
      let team = mcp_require_org(pool, org)
      let item = @identity.create_org_team(
        pool,
        actor,
        team,
        slug,
        display_name,
        description~,
      )
      return @v1.OrgTeamSummary::{
        id: @v1.ResourceId::new(item.id),
        slug: item.slug,
        display_name: item.display_name,
        description: item.description,
        member_count: @v1.Count::new(item.member_count),
        repository_count: @v1.Count::new(item.repository_count),
        created_at: @dto.timestamp(item.created_at),
        updated_at: @dto.timestamp(item.updated_at),
      }
    }
    UpdateOrgTeam(org, slug, new_slug, display_name, description) => {
      let team = mcp_require_org(pool, org)
      let item = @identity.update_org_team(
        pool,
        actor,
        team,
        slug,
        new_slug~,
        display_name~,
        description~,
      )
      return @v1.OrgTeamSummary::{
        id: @v1.ResourceId::new(item.id),
        slug: item.slug,
        display_name: item.display_name,
        description: item.description,
        member_count: @v1.Count::new(item.member_count),
        repository_count: @v1.Count::new(item.repository_count),
        created_at: @dto.timestamp(item.created_at),
        updated_at: @dto.timestamp(item.updated_at),
      }
    }
    DeleteOrgTeam(org, slug) => {
      let team = mcp_require_org(pool, org)
      @identity.delete_org_team(pool, actor, team, slug)
      return @v1.Acknowledgement::{ ok: true, }
    }
    ListOrgTeamMembers(org, slug) => {
      let team = mcp_require_org(pool, org)
      let items = @identity.list_org_team_members(pool, actor, team, slug)
      return @v1.ListResponse::{
        items: items.map(item => {
          (
            {
              user_id: item.user_id,
              name_key: item.name_key,
              display_name: item.display_name,
              role: item.role,
              created_at: @dto.timestamp(item.created_at),
            } : @v1.OrgTeamMember)
        }),
      }
    }
    SetOrgTeamMember(org, slug, username, role) => {
      let team = mcp_require_org(pool, org)
      let item = @identity.set_org_team_member(
        pool, actor, team, slug, username, role,
      )
      return @v1.OrgTeamMember::{
        user_id: item.user_id,
        name_key: item.name_key,
        display_name: item.display_name,
        role: item.role,
        created_at: @dto.timestamp(item.created_at),
      }
    }
    RemoveOrgTeamMember(org, slug, username) => {
      let team = mcp_require_org(pool, org)
      @identity.remove_org_team_member(pool, actor, team, slug, username)
      return @v1.Acknowledgement::{ ok: true, }
    }
    ListOrgTeamRepos(org, slug) => {
      let team = mcp_require_org(pool, org)
      let items = @identity.list_org_team_repositories(pool, actor, team, slug)
      return @v1.ListResponse::{
        items: items.map(item => {
          (
            {
              repository_id: @v1.ResourceId::new(item.repository_id.0),
              name: item.name,
              visibility: item.visibility,
              role: item.role,
              created_at: @dto.timestamp(item.created_at),
            } : @v1.OrgTeamRepository)
        }),
      }
    }
    SetOrgTeamRepo(org, slug, repo_name, role) => {
      let team = mcp_require_org(pool, org)
      let item = @identity.set_org_team_repository(
        pool, actor, team, slug, repo_name, role,
      )
      return @v1.OrgTeamRepository::{
        repository_id: @v1.ResourceId::new(item.repository_id.0),
        name: item.name,
        visibility: item.visibility,
        role: item.role,
        created_at: @dto.timestamp(item.created_at),
      }
    }
    RemoveOrgTeamRepo(org, slug, repo_name) => {
      let team = mcp_require_org(pool, org)
      @identity.remove_org_team_repository(pool, actor, team, slug, repo_name)
      return @v1.Acknowledgement::{ ok: true, }
    }
    ListCollaborators(repo) => {
      let items = @repository.list_repository_collaborators(pool, actor, repo)
      return @v1.ListResponse::{
        items: items.map(item => {
          (
            {
              username: item.username,
              display_name: item.display_name,
              role: item.role,
              created_at: item.created_at,
            } : @v1.RepositoryCollaborator)
        }),
      }
    }
    SetCollaborator(repo, username, role) => {
      let saved = @repository.upsert_repository_collaborator(
        pool, actor, repo, username, role,
      )
      return @v1.RepositoryCollaborator::{
        username: saved.username,
        display_name: saved.display_name,
        role: saved.role,
        created_at: saved.created_at,
      }
    }
    RemoveCollaborator(repo, username) => {
      @repository.remove_repository_collaborator(pool, actor, repo, username)
      return @v1.Acknowledgement::{ ok: true, }
    }
    Repository(repo, action) => (repo, action)
  }
  let scope = @repository.repository_scope(pool, actor, repo)
  match action {
    ListMergeQueue(branch) =>
      (
        @v1.MergeQueue::{
          branch,
          items: @collaboration.merge_queue_items(
            pool,
            scope,
            Some(actor),
            branch,
          ),
        } : &ToJson)
    ListMergeRequests(status, page) => {
      let rows = @collaboration.list_merge_requests(pool, scope, status, page)
      @dto.page(rows, @dto.mr_response)
    }
    GetMergeRequestChecks(id) => {
      let (mr, checks, readiness) = @collaboration.observe_merge_checks(
        pool,
        actor,
        scope,
        id.0,
      )
      let annotations = @collaboration.current_merge_check_annotations(
        pool, scope, mr,
      )
      let deployments = @collaboration.current_merge_check_deployment_links(
        pool, scope, mr,
      )
      @dto.merge_checks_response(
        mr,
        checks,
        readiness,
        annotations~,
        deployments~,
      )
    }
    GetMergeRequestStack(id) => {
      let mr = @collaboration.require_merge_request(pool, scope, id.0)
      @dto.merge_stack_response(@collaboration.merge_stack(pool, scope, mr))
    }
    Wait(watch, seconds) => wait_for_tool(pool, token, scope, watch, seconds)
    GetMergeRequestDiff(id, base, head, target, target_sha, commit, format) => {
      let mr = @collaboration.require_merge_request(pool, scope, id.0)
      let (reader, dir) = @repository.open_repository_read(
        pool,
        root,
        Some(actor),
        scope,
      )
      defer reader.close()
      let revision = @commands.mr_range(
        dir, pool, mr, base, head, target, target_sha,
      )
      let comparison = @gitops.revision_comparison(dir, revision, commit)
      let metadata = @dto.diff_metadata(
        source_sha=revision.source_sha,
        target_sha=revision.target_sha,
        target=revision.target_branch,
        base_sha=comparison.base_sha,
        head_sha=comparison.head_sha,
        commit=comparison.commit.map(c => c.hash),
        parent_count=comparison.parent_count,
      )
      if format is Commits(page) {
        let content = @commands.mr_commits(dir, revision, comparison, page)
        ignore(@identity.authenticate_access_token(pool, token, "read"))
        @repository.require_repository_read(pool, Some(actor), scope)
        return (@v1.DiffResponse::{ metadata, content, } : &ToJson)
      }
      if format is Structured(options, page, file_id) {
        let result = diff_executor.structured(
          dir,
          comparison.base_sha,
          comparison.head_sha,
          options,
          page~,
          file_id~,
          object_mode=RawObjects,
        )
        ignore(@identity.authenticate_access_token(pool, token, "read"))
        @repository.require_repository_read(pool, Some(actor), scope)
        return (@v1.DiffResponse::{ metadata, content: result, } : &ToJson)
      }
      let patch = @gitops.merge_git(
        dir,
        [
          "diff",
          "--no-ext-diff",
          "--no-textconv",
          "--find-renames",
          "--unified=3",
          "--no-color",
          comparison.base_sha,
          comparison.head_sha,
          "--",
        ],
        object_mode=RawObjects,
      )
      ignore(@identity.authenticate_access_token(pool, token, "read"))
      @repository.require_repository_read(pool, Some(actor), scope)
      (
        @v1.DiffResponse::{ metadata, content: @v1.PatchContent::{ patch, }, } :
        &ToJson)
    }
    ListMergeDiscussions(id, page, discussion, filter) => {
      let mr = @collaboration.require_merge_request(pool, scope, id.0)
      if discussion is Some(did) {
        let discussion = @collaboration.merge_discussion(
          pool,
          scope,
          actor,
          mr,
          did.0,
          page~,
        )
        (@dto.discussion_page(discussion, page) : &ToJson)
      } else {
        let rows = @collaboration.list_merge_discussions(
          pool,
          scope,
          actor,
          mr,
          page,
          filter~,
        )
        @dto.page(rows, d => @dto.discussion_response(d, preview=true))
      }
    }
    GetMergeRequest(id, page) => {
      let mr = @collaboration.require_merge_request(pool, scope, id.0)
      let rows = @collaboration.list_merge_activity(pool, mr, page)
      @dto.compact_mr(mr, rows, @collaboration.merge_checks(pool, mr))
    }
    ListIssues(status, page, assigned, query) => {
      let rows = @collaboration.list_issues(
        pool,
        scope,
        status,
        page,
        assigned,
        actor.id,
        query,
      )
      @dto.page(rows, @dto.issue_response)
    }
    GetIssue(id, page) => {
      let issue = @collaboration.require_issue(pool, scope, id)
      let rows = @collaboration.list_issue_activity(pool, issue, page)
      @dto.issue_detail(issue, rows)
    }
    CreateIssue(request) =>
      @dto.issue_response(
        @commands.create_issue(pool, root, scope, actor, request),
      )
    ChangeIssue(id, op) =>
      @dto.issue_response(
        @commands.change_issue(pool, root, scope, actor, id, op),
      )
    CreateMergeRequest(request) =>
      @dto.mr_response(
        @commands.create_mr(pool, root, scope, actor, token, request),
      )
    ChangeMergeRequest(id, op) => {
      let (discussion, reply_id) = match
        @commands.change_mr(
          pool,
          root,
          scope,
          actor,
          token,
          id.0,
          diff_executor,
          op,
        ) {
        Updated(mr) => return @dto.mr_response(mr)
        Created(d) => (d, None)
        Changed(d, reply) => (d, reply)
      }
      @v1.DiscussionMutationResult::{
        discussion_id: @v1.ResourceId::new(discussion.id),
        reply_id: @dto.optional_id(reply_id),
        resolved: discussion.resolved,
        state_version: discussion.state_version,
      }
    }
    ListVariables =>
      @v1.ListResponse::{
        items: @runtime.list_variables(pool, actor, repo).map(
          @dto.variable_response,
        ),
      }
    SetVariable(operation, request) =>
      (operation.handle)(pool, actor, repo, request)
    DeleteVariable(name, version) => {
      @runtime.delete_variable(pool, actor, repo, name, version.0)
      @v1.Acknowledgement::{ ok: true, }
    }
    ListRuns(page) =>
      @dto.page(@runtime.list_runs(pool, actor, repo, page~), @dto.run_response)
    GetRun(id) =>
      @v1.CompactRunDetail::{
        run: @dto.compact_run(@runtime.get_run(pool, actor, repo, id)),
        jobs: @runtime.list_jobs(pool, actor, repo, id).map(@dto.job_response),
      }
    GetRunLogs(id, attempt, after) =>
      coordinator.read_log_page(
        actor,
        repo,
        id,
        attempt,
        after=after.map(c => c.0).unwrap_or(0L),
      )
    GetRunAcceptanceReports(id, attempt) =>
      coordinator.read_acceptance_reports(actor, repo, id, attempt_id?=attempt)
    GetRunReports(id, attempt) =>
      coordinator.read_run_reports(actor, repo, id, attempt_id?=attempt)
    CreateRun(branch, workflow, jobs, inputs) =>
      @dto.run_response(
        @pipeline.create_run(
          pool,
          root,
          actor,
          repo,
          branch,
          workflow,
          jobs~,
          inputs~,
        ),
      )
    RerunRun(id) =>
      @dto.run_response(@pipeline.rerun_run(pool, root, actor, repo, id))
    CancelRun(id) => {
      coordinator.cancel_run(actor, repo, id)
      @dto.run_response(@runtime.get_run(pool, actor, repo, id))
    }
  }
}
