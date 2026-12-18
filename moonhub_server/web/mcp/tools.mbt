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
  call : ToolCall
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
    ListBranchProtection | SetBranchProtection | RemoveBranchProtection =>
      " and repository team owner or administrator access."
    ListSshKeys | AddSshKey | RevokeSshKey => " for the authenticated account."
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
let merge_confirmation_arg : ArgumentSpec = optional(
  "edit_version",
  Edit,
  description="Observed MR metadata version as a canonical decimal string. Required when closing_issue_numbers is nonempty, to confirm the issue closures inspected with moonhub_get_merge_request. Stale metadata is rejected.",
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
      call: Repository(ListMergeQueue),
      outputs: [MergeQueue],
      description: "List a protected branch's active merge queue and candidate workflow runs.",
      permission: "read",
      arguments: [repository_arg, required("branch", Text)],
    },
    {
      call: Repository(JumpMergeQueue),
      outputs: [MergeRequestResponse],
      description: "Add an eligible merge request to the front of the queue. Requires explicit user intent to merge.",
      permission: "merge",
      arguments: [
        repository_arg,
        required("number", Positive),
        required("version", Version),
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
      description: "Read a merge request, activity and checks, including current version, edit_version and closing_issue_numbers parsed from its description. Existing open issues in that list close only after successful merge.",
      permission: "read",
      arguments: [
        repository_arg,
        required("number", Positive),
        optional("page", Page),
      ],
    },
    {
      call: Repository(GetMergeRequestDiff),
      outputs: [PatchDiff, DiffManifest, FileDiff],
      description: "Read the diff for an immutable MR version (defaults to current).",
      permission: "read",
      arguments: [
        repository_arg,
        required("number", Positive),
        optional("version", Version),
        optional("commit", Text),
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
      description: "Read checks and merge readiness for the current MR version.",
      permission: "read",
      arguments: [repository_arg, required("number", Positive)],
    },
    {
      call: Repository(WaitMergeRequestChecks),
      outputs: [WaitChecks, CheckTimeout],
      description: "Wait for this MR version to become ready or blocked. Timeout is 1 to 25 seconds (default 25). A timed_out result can be followed by another wait with the same version.",
      permission: "read",
      arguments: [
        repository_arg,
        required("number", Positive),
        optional("timeout", Timeout),
        optional("version", Revision),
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
      call: Repository(CommentMergeRequest),
      outputs: [MergeRequestResponse, DiscussionMutationResult],
      description: "Comment on an observed MR version; optional source coordinates and structured document identity start an inline discussion.",
      permission: "write",
      arguments: [
        repository_arg,
        required("number", Positive),
        required("version", Version),
        required("body", Text),
        optional("commit", Text),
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
            name: string_arg(args.fields, "name"),
            value: string_arg(args.fields, "value"),
            version: args.numbers["version"],
          },
          handle: (pool, actor, repo, request) => {
            let saved = @runtime.save_variable(
              pool,
              actor,
              repo,
              request.name,
              request.value,
              request.version,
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
      description: "Authorize workflow code execution for the explicitly observed MR version.",
      permission: "execute",
      arguments: [
        repository_arg,
        required("number", Positive),
        required("version", Version),
      ],
    },
    {
      call: Repository(MergeMergeRequest),
      outputs: [MergeRequestResponse],
      description: "Submit an MR merge for the explicitly observed version, subject to branch rules and checks. Successful merge closes existing open same-repository issues declared by Closes/Fixes/Resolves #123 in description; inspect closing_issue_numbers and pass the observed edit_version to confirm closures. Requires explicit user intent to merge.",
      permission: "merge",
      arguments: [
        repository_arg,
        required("number", Positive),
        required("version", Version),
        merge_confirmation_arg,
      ],
    },
  ]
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
  decoded : Arguments,
  token~ : String,
) -> &ToJson {
  let args = decoded.fields
  let numbers = decoded.numbers
  let action = match call {
    GetUser =>
      return @v1.CurrentUserResponse::{
        id: @v1.ResourceId::new(actor.id),
        username: actor.name_key,
        display_name: actor.display_name,
      }
    ListRepositories => {
      let namespace_filter = if args.contains("namespace") {
        Some(string_arg(args, "namespace"))
      } else {
        None
      }
      let (items, has_more) = @repository.list_accessible_repositories(
        pool,
        actor,
        namespace_filter,
        numbers.get("page").unwrap_or(1L),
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
    AddSshKey => {
      let title = string_arg(args, "title").trim().to_owned()
      let key = @ssh.parse_ssh_public_key(string_arg(args, "public_key"))
      let id = @ssh.add_ssh_key(pool, actor, title, key)
      return @v1.KeyCreated::{
        id: @v1.ResourceId::new(id),
        title,
        fingerprint: key.fingerprint,
      }
    }
    RevokeSshKey => {
      let id = numbers["key_id"]
      @ssh.revoke_own_ssh_key(pool, actor, id)
      return @v1.KeyRevoked::{ id: @v1.ResourceId::new(id), revoked: true, }
    }
    GetRepository =>
      return @repository.repository_details(
        pool,
        root,
        actor,
        tool_repo(args),
        addresses,
      )
    ListRepositoryBranches
    | GetRepositoryTree
    | GetRepositoryFile
    | ListRepositoryCommits => {
      let repo = tool_repo(args)
      let revision = match args.get("ref") {
        Some(String(value)) => Some(value)
        _ => None
      }
      let request : @repository.ContentRequest = match call {
        ListRepositoryBranches => Branches(numbers.get("page").unwrap_or(1L))
        GetRepositoryTree =>
          Tree(
            revision,
            string_arg(args, "path", fallback=""),
            numbers.get("page").unwrap_or(1L),
          )
        GetRepositoryFile => File(revision, string_arg(args, "path"))
        _ => Log(revision, numbers.get("page").unwrap_or(1L))
      }
      let scope = @repository.repository_scope(pool, actor, repo)
      return @repository.read_repository_content(
        pool, root, actor, scope, request,
      )
    }
    ListBranchProtection => {
      let scope = @repository.repository_scope(pool, actor, tool_repo(args))
      return @v1.ListResponse::{
        items: @collaboration.managed_branch_rules(pool, actor, scope).map(
          @dto.branch_rule_response,
        ),
      }
    }
    SetBranchProtection | RemoveBranchProtection => {
      let scope = @repository.repository_scope(pool, actor, tool_repo(args))
      let branch = string_arg(args, "branch")
      return @commands.protect_branch(
        pool,
        root,
        actor,
        scope,
        branch,
        token,
        decoded.protection,
      )
    }
    CreateRepository => {
      let path = tool_repo(args)
      return @commands.create_repository(pool, root, actor, addresses, token, {
        owner: path.owner,
        name: path.name,
        visibility: args.get("visibility").map(value => @json.from_json(value)),
      })
    }
    ListInbox => {
      let rows = @collaboration.inbox_items(
        pool,
        actor,
        string_arg(args, "filter", fallback="unread"),
        numbers.get("page").unwrap_or(1L),
      )
      return @dto.inbox_page(
        rows,
        @collaboration.unread_notification_count(pool, actor),
      )
    }
    MarkNotificationRead =>
      return @v1.NotificationLink::{
        url: @collaboration.mark_notification_read(
          pool,
          actor,
          numbers["number"],
        ).url(),
      }
    Repository(action) => action
  }
  let repo = tool_repo(args)
  let scope = @repository.repository_scope(pool, actor, repo)
  let id = if args.contains("number") { numbers["number"] } else { 0L }
  match action {
    ListMergeQueue => {
      let branch = string_arg(args, "branch")
      (
        @dto.merge_queue_response(
          branch,
          @collaboration.merge_queue_items(pool, scope, Some(actor), branch),
        ) : &ToJson)
    }
    ListMergeRequests => {
      let status = string_arg(args, "status", fallback="open")
      let rows = @collaboration.list_merge_requests(
        pool,
        scope,
        status,
        numbers.get("page").unwrap_or(1L),
      )
      @dto.page(rows, @dto.mr_response)
    }
    GetMergeRequestChecks => {
      let (version, checks, readiness) = @collaboration.observe_merge_checks(
        pool, actor, scope, id,
      )
      @dto.merge_checks_response(version, checks, readiness)
    }
    WaitMergeRequestChecks | WatchRun =>
      wait_for_tool(pool, token, scope, id, action, numbers)
    GetMergeRequest | GetMergeRequestDiff | ListMergeDiscussions => {
      let mr = @collaboration.require_merge_request(pool, scope, id)
      match action {
        GetMergeRequestDiff => {
          let version = numbers.get("version").unwrap_or(mr.version)
          let revision = @collaboration.merge_revision(pool, mr, version~)
          let (reader, dir) = @repository.open_repository_read(
            pool,
            root,
            Some(actor),
            scope,
          )
          defer reader.close()
          let comparison = @gitops.revision_comparison(
            dir,
            revision,
            args.get("commit").map(_ => string_arg(args, "commit")),
          )
          let format = string_arg(args, "format", fallback="patch")
          let metadata = @dto.diff_metadata(
            revision.version,
            source_sha=revision.source_sha,
            target_sha=revision.target_sha,
            target=revision.target_branch,
            base_sha=comparison.base_sha,
            head_sha=comparison.head_sha,
            commit=comparison.commit.map(c => c.hash),
            parent_count=comparison.parent_count,
          )
          if format == "structured" {
            let page = numbers.get("page").unwrap_or(1L)
            let result = diff_executor.structured(
              dir,
              comparison.base_sha,
              comparison.head_sha,
              @gitops.diff_options(
                mode=string_arg(args, "mode", fallback="lexical"),
                ignore_comments=(args.get("ignore_comments") !=
                Some(Json::boolean(false))).to_string(),
                ignore_tests=(args.get("ignore_tests") !=
                Some(Json::boolean(false))).to_string(),
                context_lines=numbers
                  .get("context_lines")
                  .unwrap_or(3L)
                  .to_int(),
              ),
              page=page.to_int(),
              file_id=string_arg(args, "file_id", fallback=""),
            )
            ignore(@identity.authenticate_access_token(pool, token, "read"))
            @repository.require_repository_read(pool, Some(actor), scope)
            return (@v1.DiffResponse::{ metadata, content: result, } : &ToJson)
          }
          let patch = @gitops.merge_git(dir, [
            "diff",
            "--no-ext-diff",
            "--no-textconv",
            "--find-renames",
            "--unified=3",
            "--no-color",
            comparison.base_sha,
            comparison.head_sha,
            "--",
          ])
          ignore(@identity.authenticate_access_token(pool, token, "read"))
          @repository.require_repository_read(pool, Some(actor), scope)
          (
            @v1.DiffResponse::{
              metadata,
              content: @v1.PatchContent::{ patch, },
            } : &ToJson)
        }
        ListMergeDiscussions => {
          let page = numbers.get("page").unwrap_or(1L)
          if args.get("discussion") is Some(_) {
            let discussion = @collaboration.merge_discussion(
              pool,
              scope,
              actor,
              mr,
              numbers["discussion"],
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
              filter=string_arg(args, "filter", fallback="all"),
            )
            @dto.page(rows, d => @dto.discussion_response(d, preview=true))
          }
        }
        _ => {
          let rows = @collaboration.list_merge_activity(
            pool,
            mr,
            numbers.get("page").unwrap_or(1L),
          )
          @dto.compact_mr(mr, rows, @collaboration.merge_checks(pool, mr))
        }
      }
    }
    ListIssues => {
      let status = string_arg(args, "status", fallback="open")
      let assigned = args.get("assigned") == Some(Json("me"))
      let rows = @collaboration.list_issues(
        pool,
        scope,
        status,
        numbers.get("page").unwrap_or(1L),
        assigned,
        actor.id,
        string_arg(args, "q", fallback=""),
      )
      @dto.page(rows, @dto.issue_response)
    }
    GetIssue => {
      let issue = @collaboration.require_issue(pool, scope, id)
      let rows = @collaboration.list_issue_activity(
        pool,
        issue,
        numbers.get("page").unwrap_or(1L),
      )
      @dto.issue_detail(issue, rows)
    }
    CreateIssue =>
      @dto.issue_response(
        @commands.create_issue(pool, root, scope, actor, @commands.decode(args)),
      )
    EditIssue | CommentIssue | CloseIssue | ReopenIssue => {
      let op : @commands.IssueAction = match action {
        EditIssue => Edit(@commands.decode(args))
        CommentIssue => Comment(@commands.decode(args))
        CloseIssue => Close(@commands.decode(args))
        _ => Reopen(@commands.decode(args))
      }
      @dto.issue_response(
        @commands.change_issue(pool, root, scope, actor, id, op),
      )
    }
    CreateMergeRequest =>
      @dto.mr_response(
        @commands.create_mr(
          pool,
          root,
          scope,
          actor,
          token,
          @commands.decode(args),
        ),
      )
    CommentMergeRequest
    | EditMergeRequest
    | ReplyMergeDiscussion
    | ResolveMergeDiscussion
    | ReopenMergeDiscussion
    | ApproveMergeChecks
    | MergeMergeRequest
    | JumpMergeQueue
    | RemoveMergeQueueEntry => {
      let op : @commands.MergeAction = match action {
        CommentMergeRequest =>
          if args
            .keys()
            .any(key => {
              !["repository", "number", "version", "body"].contains(key)
            }) {
            Inline(@commands.decode(args))
          } else {
            Comment(@commands.decode(args))
          }
        EditMergeRequest => Edit(@commands.decode(args))
        ReplyMergeDiscussion => Reply(@commands.decode(args))
        ResolveMergeDiscussion => Resolve(@commands.decode(args))
        ReopenMergeDiscussion => ReopenDiscussion(@commands.decode(args))
        ApproveMergeChecks => ApproveChecks(@commands.decode(args))
        MergeMergeRequest => Merge(@commands.decode(args))
        JumpMergeQueue => Jump(@commands.decode(args))
        RemoveMergeQueueEntry => Dequeue(@commands.decode(args))
        _ => raise @domain.BadRequest(message="unsupported MR action")
      }
      let (discussion, reply_id) = match
        @commands.change_mr(
          pool, root, scope, actor, token, id, diff_executor, op,
        ) {
        Updated(mr) => return @dto.mr_response(mr)
        Created(d) => (d, None)
        Changed(d, reply) => (d, reply)
      }
      @v1.DiscussionMutationResult::{
        discussion_id: @v1.ResourceId::new(discussion.id),
        reply_id: @dto.optional_id(reply_id),
        resolved: discussion.resolved,
        state_version: @v1.DiscussionStateVersion::new(discussion.state_version),
      }
    }
    ListVariables =>
      @v1.ListResponse::{
        items: @runtime.list_variables(pool, actor, repo).map(
          @dto.variable_response,
        ),
      }
    SetVariable(operation) =>
      (operation.handle)(pool, actor, repo, (operation.decode)(decoded))
    DeleteVariable => {
      @runtime.delete_variable(
        pool,
        actor,
        repo,
        string_arg(args, "name"),
        numbers["version"],
      )
      @v1.Acknowledgement::{ ok: true, }
    }
    ListRuns =>
      @dto.page(
        @runtime.list_runs(
          pool,
          actor,
          repo,
          page=numbers.get("page").unwrap_or(1L),
        ),
        @dto.run_response,
      )
    GetRun =>
      @v1.CompactRunDetail::{
        run: @dto.compact_run(@runtime.get_run(pool, actor, repo, id)),
        jobs: @runtime.list_jobs(pool, actor, repo, id).map(@dto.job_response),
      }
    GetRunLogs =>
      coordinator.read_log_page(
        actor,
        repo,
        id,
        numbers["attempt"],
        after=numbers.get("after").unwrap_or(0L),
      )
    CreateRun =>
      @dto.run_response(
        @pipeline.create_run(
          pool,
          root,
          actor,
          repo,
          string_arg(args, "branch"),
          string_arg(args, "workflow"),
          jobs=decoded.jobs,
          inputs=decoded.inputs,
        ),
      )
    RerunRun =>
      @dto.run_response(@pipeline.rerun_run(pool, root, actor, repo, id))
    CancelRun => {
      coordinator.cancel_run(actor, repo, id)
      @dto.run_response(@runtime.get_run(pool, actor, repo, id))
    }
  }
}
