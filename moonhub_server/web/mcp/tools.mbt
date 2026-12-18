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
  name : String
  outputs : Array[Output]
  description : String
  permission : String
  arguments : Array[ArgumentSpec]
}

///|
fn Tool::definition(self : Tool) -> ToolDefinition {
  let properties = properties(self.arguments)
  let access = if self.name == "moonhub_create_repository" {
    " and namespace management access."
  } else if self.name.has_suffix("_branch_protection") {
    " and repository team owner or administrator access."
  } else if self.name.has_suffix("_ssh_key") ||
    self.name == "moonhub_list_ssh_keys" {
    " for the authenticated account."
  } else {
    " and existing repository access."
  }
  {
    name: self.name,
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
      read_only_hint: self.permission == "read" ||
      self.name == "moonhub_list_ssh_keys",
      destructive_hint: self.permission != "read" &&
      self.name != "moonhub_list_ssh_keys",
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
      name: "moonhub_get_user",
      outputs: [CurrentUserResponse],
      description: "Get the authenticated account.",
      permission: "read",
      arguments: [],
    },
    {
      name: "moonhub_list_repositories",
      outputs: [RepositoryPage],
      description: "List ready repositories visible to the account. Filter by namespace and use page to continue when has_more is true.",
      permission: "read",
      arguments: [optional("namespace", Text), optional("page", Page)],
    },
    {
      name: "moonhub_list_ssh_keys",
      outputs: [SshKeys],
      description: "List the authenticated account's SSH public key fingerprints and status.",
      permission: "ssh",
      arguments: [],
    },
    {
      name: "moonhub_add_ssh_key",
      outputs: [KeyCreated],
      description: "Register an OpenSSH Ed25519 public key for this account. Requires explicit user intent.",
      permission: "ssh",
      arguments: [required("title", Text), required("public_key", Text)],
    },
    {
      name: "moonhub_revoke_ssh_key",
      outputs: [KeyRevoked],
      description: "Revoke an SSH key belonging to this account. Requires explicit user intent.",
      permission: "ssh",
      arguments: [required("key_id", Positive)],
    },
    {
      name: "moonhub_get_repository",
      outputs: [RepositoryResponse],
      description: "Read a repository's visibility, provisioning state, default branch and SSH clone URL. Namespace managers can also inspect pending and failed repositories.",
      permission: "read",
      arguments: [repository_arg],
    },
    {
      name: "moonhub_list_repository_branches",
      outputs: [BranchPage],
      description: "List branches in a repository. Use page to continue when has_more is true.",
      permission: "read",
      arguments: [repository_arg, optional("page", Page)],
    },
    {
      name: "moonhub_get_repository_tree",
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
      name: "moonhub_get_repository_file",
      outputs: [RepositoryFile],
      description: "Read a repository file of up to 256 KiB. Omit ref for the default branch. Inspect encoding for UTF-8 text or base64 bytes.",
      permission: "read",
      arguments: [repository_arg, required("path", Text), optional("ref", Text)],
    },
    {
      name: "moonhub_list_repository_commits",
      outputs: [CommitPage],
      description: "List commits starting from a branch, tag or full commit SHA. Omit ref for the default branch. Use page to continue when has_more is true.",
      permission: "read",
      arguments: [repository_arg, optional("ref", Text), optional("page", Page)],
    },
    {
      name: "moonhub_list_branch_protection",
      outputs: [BranchRules],
      description: "List branch protection rules and their approval and check requirements.",
      permission: "read",
      arguments: [repository_arg],
    },
    {
      name: "moonhub_set_branch_protection",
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
      name: "moonhub_remove_branch_protection",
      outputs: [ProtectionResult],
      description: "Remove the protection rule for an exact branch name. Requires explicit user intent.",
      permission: "write",
      arguments: [repository_arg, required("branch", Text)],
    },
    {
      name: "moonhub_create_repository",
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
      name: "moonhub_list_merge_queue",
      outputs: [MergeQueue],
      description: "List a protected branch's active merge queue and candidate workflow runs.",
      permission: "read",
      arguments: [repository_arg, required("branch", Text)],
    },
    {
      name: "moonhub_jump_merge_queue",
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
      name: "moonhub_remove_merge_queue_entry",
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
      name: "moonhub_list_merge_requests",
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
      name: "moonhub_get_merge_request",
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
      name: "moonhub_get_merge_request_diff",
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
      name: "moonhub_get_merge_request_checks",
      outputs: [MergeChecksResponse],
      description: "Read checks and merge readiness for the current MR version.",
      permission: "read",
      arguments: [repository_arg, required("number", Positive)],
    },
    {
      name: "moonhub_wait_merge_request_checks",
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
      name: "moonhub_list_merge_discussions",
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
      name: "moonhub_list_issues",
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
      name: "moonhub_get_issue",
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
      name: "moonhub_list_runs",
      outputs: [Runs],
      description: "List up to 50 CI runs per page.",
      permission: "read",
      arguments: [repository_arg, optional("page", Page)],
    },
    {
      name: "moonhub_get_run",
      outputs: [CompactRunDetail],
      description: "Read a CI run and its job attempt IDs.",
      permission: "read",
      arguments: [repository_arg, required("number", Positive)],
    },
    {
      name: "moonhub_watch_run",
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
      name: "moonhub_get_run_logs",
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
      name: "moonhub_list_inbox",
      outputs: [InboxPage],
      description: "Read notifications; filter defaults to unread.",
      permission: "read",
      arguments: [
        optional("filter", Choice(["unread", "all", "reviews", "assigned"])),
        optional("page", Page),
      ],
    },
    {
      name: "moonhub_mark_notification_read",
      outputs: [NotificationLink],
      description: "Mark an owned notification read.",
      permission: "write",
      arguments: [required("number", Positive)],
    },
    {
      name: "moonhub_create_issue",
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
      name: "moonhub_comment_issue",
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
      name: "moonhub_edit_issue",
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
      name: "moonhub_close_issue",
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
      name: "moonhub_reopen_issue",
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
      name: "moonhub_create_merge_request",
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
      name: "moonhub_comment_merge_request",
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
      name: "moonhub_edit_merge_request",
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
      name: "moonhub_reply_merge_discussion",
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
      name: "moonhub_resolve_merge_discussion",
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
      name: "moonhub_reopen_merge_discussion",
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
      name: "moonhub_list_variables",
      outputs: [Variables],
      description: "List readable repository configuration variables and their values. Values are not secrets.",
      permission: "read",
      arguments: [repository_arg],
    },
    {
      name: "moonhub_set_variable",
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
      name: "moonhub_delete_variable",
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
      name: "moonhub_create_run",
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
      name: "moonhub_rerun_run",
      outputs: [RunResponse],
      description: "Execute a CI run again. Requires explicit user intent to execute.",
      permission: "execute",
      arguments: [repository_arg, required("number", Positive)],
    },
    {
      name: "moonhub_cancel_run",
      outputs: [RunResponse],
      description: "Cancel a CI run.",
      permission: "execute",
      arguments: [repository_arg, required("number", Positive)],
    },
    {
      name: "moonhub_approve_merge_checks",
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
      name: "moonhub_merge_merge_request",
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
  name : String,
  decoded : Arguments,
  token~ : String,
) -> &ToJson {
  let args = decoded.fields
  let numbers = decoded.numbers
  match name {
    "moonhub_get_user" =>
      return @v1.CurrentUserResponse::{
        id: @v1.ResourceId::new(actor.id),
        username: actor.name_key,
        display_name: actor.display_name,
      }
    "moonhub_list_repositories" => {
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
    "moonhub_list_ssh_keys" =>
      return @v1.ListResponse::{
        items: @ssh.user_ssh_keys(pool, actor).map(@dto.ssh_key_response),
      }
    "moonhub_add_ssh_key" => {
      let title = string_arg(args, "title").trim().to_owned()
      let key = @ssh.parse_ssh_public_key(string_arg(args, "public_key"))
      let id = @ssh.add_ssh_key(pool, actor, title, key)
      return @v1.KeyCreated::{
        id: @v1.ResourceId::new(id),
        title,
        fingerprint: key.fingerprint,
      }
    }
    "moonhub_revoke_ssh_key" => {
      let id = numbers["key_id"]
      @ssh.revoke_own_ssh_key(pool, actor, id)
      return @v1.KeyRevoked::{ id: @v1.ResourceId::new(id), revoked: true, }
    }
    "moonhub_get_repository" =>
      return @repository.repository_details(
        pool,
        root,
        actor,
        tool_repo(args),
        addresses,
      )
    "moonhub_list_repository_branches"
    | "moonhub_get_repository_tree"
    | "moonhub_get_repository_file"
    | "moonhub_list_repository_commits" => {
      let repo = tool_repo(args)
      let revision = match args.get("ref") {
        Some(String(value)) => Some(value)
        _ => None
      }
      let request : @repository.ContentRequest = match name {
        "moonhub_list_repository_branches" =>
          Branches(numbers.get("page").unwrap_or(1L))
        "moonhub_get_repository_tree" =>
          Tree(
            revision,
            string_arg(args, "path", fallback=""),
            numbers.get("page").unwrap_or(1L),
          )
        "moonhub_get_repository_file" =>
          File(revision, string_arg(args, "path"))
        _ => Log(revision, numbers.get("page").unwrap_or(1L))
      }
      let scope = @repository.repository_scope(pool, actor, repo)
      return @repository.read_repository_content(
        pool, root, actor, scope, request,
      )
    }
    "moonhub_list_branch_protection" => {
      let scope = @repository.repository_scope(pool, actor, tool_repo(args))
      return @v1.ListResponse::{
        items: @collaboration.managed_branch_rules(pool, actor, scope).map(
          @dto.branch_rule_response,
        ),
      }
    }
    "moonhub_set_branch_protection" | "moonhub_remove_branch_protection" => {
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
    "moonhub_create_repository" => {
      let path = tool_repo(args)
      return @commands.create_repository(pool, root, actor, addresses, token, {
        owner: path.owner,
        name: path.name,
        visibility: args.get("visibility").map(value => @json.from_json(value)),
      })
    }
    "moonhub_list_inbox" => {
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
    "moonhub_mark_notification_read" =>
      return @v1.NotificationLink::{
        url: @collaboration.mark_notification_read(
          pool,
          actor,
          numbers["number"],
        ).url(),
      }
    _ => ()
  }
  let repo = tool_repo(args)
  let scope = @repository.repository_scope(pool, actor, repo)
  let id = if args.contains("number") { numbers["number"] } else { 0L }
  match name {
    "moonhub_list_merge_queue" => {
      let branch = string_arg(args, "branch")
      (
        @dto.merge_queue_response(
          branch,
          @collaboration.merge_queue_items(pool, scope, Some(actor), branch),
        ) : &ToJson)
    }
    "moonhub_list_merge_requests" => {
      let status = string_arg(args, "status", fallback="open")
      let rows = @collaboration.list_merge_requests(
        pool,
        scope,
        status,
        numbers.get("page").unwrap_or(1L),
      )
      @dto.page(rows, @dto.mr_response)
    }
    "moonhub_get_merge_request_checks" => {
      let (version, checks, readiness) = @collaboration.observe_merge_checks(
        pool, actor, scope, id,
      )
      @dto.merge_checks_response(version, checks, readiness)
    }
    "moonhub_wait_merge_request_checks" | "moonhub_watch_run" =>
      wait_for_tool(pool, token, scope, id, name, numbers)
    "moonhub_get_merge_request"
    | "moonhub_get_merge_request_diff"
    | "moonhub_list_merge_discussions" => {
      let mr = @collaboration.require_merge_request(pool, scope, id)
      match name {
        "moonhub_get_merge_request_diff" => {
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
        "moonhub_list_merge_discussions" => {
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
    "moonhub_list_issues" => {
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
    "moonhub_get_issue" => {
      let issue = @collaboration.require_issue(pool, scope, id)
      let rows = @collaboration.list_issue_activity(
        pool,
        issue,
        numbers.get("page").unwrap_or(1L),
      )
      @dto.issue_detail(issue, rows)
    }
    "moonhub_create_issue" =>
      @dto.issue_response(
        @commands.create_issue(pool, root, scope, actor, @commands.decode(args)),
      )
    "moonhub_edit_issue"
    | "moonhub_comment_issue"
    | "moonhub_close_issue"
    | "moonhub_reopen_issue" => {
      let op : @commands.IssueAction = match name {
        "moonhub_edit_issue" => Edit(@commands.decode(args))
        "moonhub_comment_issue" => Comment(@commands.decode(args))
        "moonhub_close_issue" => Close(@commands.decode(args))
        _ => Reopen(@commands.decode(args))
      }
      @dto.issue_response(
        @commands.change_issue(pool, root, scope, actor, id, op),
      )
    }
    "moonhub_create_merge_request" =>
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
    "moonhub_comment_merge_request"
    | "moonhub_edit_merge_request"
    | "moonhub_reply_merge_discussion"
    | "moonhub_resolve_merge_discussion"
    | "moonhub_reopen_merge_discussion"
    | "moonhub_approve_merge_checks"
    | "moonhub_merge_merge_request"
    | "moonhub_jump_merge_queue"
    | "moonhub_remove_merge_queue_entry" => {
      let op : @commands.MergeAction = match name {
        "moonhub_comment_merge_request" =>
          if args
            .keys()
            .any(key => {
              !["repository", "number", "version", "body"].contains(key)
            }) {
            Inline(@commands.decode(args))
          } else {
            Comment(@commands.decode(args))
          }
        "moonhub_edit_merge_request" => Edit(@commands.decode(args))
        "moonhub_reply_merge_discussion" => Reply(@commands.decode(args))
        "moonhub_resolve_merge_discussion" => Resolve(@commands.decode(args))
        "moonhub_reopen_merge_discussion" =>
          ReopenDiscussion(@commands.decode(args))
        "moonhub_approve_merge_checks" => ApproveChecks(@commands.decode(args))
        "moonhub_merge_merge_request" => Merge(@commands.decode(args))
        "moonhub_jump_merge_queue" => Jump(@commands.decode(args))
        "moonhub_remove_merge_queue_entry" => Dequeue(@commands.decode(args))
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
    "moonhub_list_variables" =>
      @v1.ListResponse::{
        items: @runtime.list_variables(pool, actor, repo).map(
          @dto.variable_response,
        ),
      }
    "moonhub_set_variable" => {
      let name = string_arg(args, "name").to_upper()
      @runtime.save_variable(
        pool,
        actor,
        repo,
        name,
        string_arg(args, "value"),
        numbers["version"],
      )
      let variable = @runtime.list_variables(pool, actor, repo)
        .iter()
        .find_first(variable => variable.name == name)
      guard variable is Some(variable) else {
        raise @domain.NotFound(message="Variable changed. Reload its value.")
      }
      @dto.variable_response(variable)
    }
    "moonhub_delete_variable" => {
      @runtime.delete_variable(
        pool,
        actor,
        repo,
        string_arg(args, "name"),
        numbers["version"],
      )
      @v1.Acknowledgement::{ ok: true, }
    }
    "moonhub_list_runs" =>
      @dto.page(
        @runtime.list_runs(
          pool,
          actor,
          repo,
          page=numbers.get("page").unwrap_or(1L),
        ),
        @dto.run_response,
      )
    "moonhub_get_run" =>
      @v1.CompactRunDetail::{
        run: @dto.compact_run(@runtime.get_run(pool, actor, repo, id)),
        jobs: @runtime.list_jobs(pool, actor, repo, id).map(@dto.job_response),
      }
    "moonhub_get_run_logs" => {
      let logs = coordinator.read_log_page(
        actor,
        repo,
        id,
        numbers["attempt"],
        after=numbers.get("after").unwrap_or(0L),
      )
      @dto.log_page(logs)
    }
    "moonhub_create_run" =>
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
    "moonhub_rerun_run" =>
      @dto.run_response(@pipeline.rerun_run(pool, root, actor, repo, id))
    "moonhub_cancel_run" => {
      coordinator.cancel_run(actor, repo, id)
      @dto.run_response(@runtime.get_run(pool, actor, repo, id))
    }
    _ => raise @domain.BadRequest(message="Unsupported tool")
  }
}
