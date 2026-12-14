///|
priv struct Tool {
  name : String
  description : String
  permission : String
  required : Array[String]
  optional : Array[String]
}

///|
fn Tool::definition(self : Tool) -> Json {
  let properties : Map[String, Json] = Map([])
  for key in self.required + self.optional {
    properties[key] = { "type": "string" }
  }
  if self.name == "moonhub_set_branch_protection" {
    properties["required_approvals"] = { "type": "string", "enum": ["0", "1"] }
    properties["allow_self_approval"] = { "type": "boolean" }
    properties["merge_queue"] = {
      "type": ["boolean", "object"],
      "description": "Enable or disable the merge queue, or specify its build, merge and batch settings.",
    }
    properties["required_checks"] = {
      "type": "array",
      "maxItems": 16,
      "items": { "type": "string" },
      "description": "Required workflow paths or named job/check selectors. Use an empty array to clear them.",
    }
  }
  if self.name == "moonhub_create_run" {
    properties["jobs"] = {
      "type": "array",
      "maxItems": 16,
      "items": { "type": "string" },
      "description": "Original workflow job IDs to run, including dependencies, without modifying repository files.",
    }
    properties["inputs"] = {
      "type": "object",
      "description": "Workflow dispatch input values; defaults and types are validated against the selected revision.",
      "maxProperties": 25,
      "additionalProperties": { "type": ["string", "boolean", "number"] },
    }
  }
  if properties.contains("repository") {
    properties["repository"] = {
      "type": "string",
      "description": "Repository path, owner/name",
    }
  }
  if self.name == "moonhub_create_repository" {
    properties["visibility"] = {
      "type": "string",
      "enum": ["private", "public"],
      "default": "private",
    }
  }
  if ["moonhub_create_merge_request", "moonhub_edit_merge_request"].contains(
      self.name,
    ) {
    properties["description"] = {
      "type": "string",
      "description": "MR Markdown description. Use Closes #123, Fixes #123 or Resolves #123 to close same-repository issues only after successful merge. Keywords are case-insensitive; comma/and-separated numbers are supported. Code, quoted lines and HTML comments are ignored. Response closing_issue_numbers lists parsed references; missing/already closed issues are skipped.",
    }
  }
  for
    key in [
      "number", "version", "edit_version", "discussion", "state_version", "attempt",
      "page", "assignee", "after", "issue", "reviewer", "timeout", "key_id", "queue_entry",
    ] {
    if properties.contains(key) {
      properties[key] = {
        "type": "string",
        "description": "Canonical decimal string (not a JSON number)",
      }
    }
  }
  if self.name == "moonhub_create_merge_request" {
    properties["issue"] = {
      "type": "string",
      "description": "Optional related issue number as a canonical decimal string. This only links the issue; use Closes #123 in description to close it on merge.",
    }
  }
  if ["moonhub_merge_merge_request", "moonhub_jump_merge_queue"].contains(
      self.name,
    ) {
    properties["edit_version"] = {
      "type": "string",
      "description": "Observed MR metadata version as a canonical decimal string. Required when closing_issue_numbers is nonempty, to confirm the issue closures inspected with moonhub_get_merge_request. Stale metadata is rejected.",
    }
  }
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
    "name": self.name,
    "description": self.description +
    " Requires " +
    self.permission +
    " token permission" +
    access,
    "inputSchema": {
      "type": "object",
      "properties": Json(properties),
      "required": self.required,
      "additionalProperties": false,
    },
    "annotations": {
      "readOnlyHint": self.permission == "read" ||
      self.name == "moonhub_list_ssh_keys",
      "destructiveHint": self.permission != "read" &&
      self.name != "moonhub_list_ssh_keys",
      "openWorldHint": self.permission == "execute",
    },
  }
}

///|
fn Tool::validate(self : Tool, args : Map[String, Json]) -> Unit raise {
  for key in self.required {
    guard args.contains(key) else {
      raise ProtocolError(400, -32602, "Missing argument: " + key, None)
    }
  }
  for key, value in args {
    guard self.required.contains(key) || self.optional.contains(key) else {
      raise ProtocolError(400, -32602, "Unsupported argument: " + key, None)
    }
    if self.name == "moonhub_set_branch_protection" &&
      ["allow_self_approval", "required_checks", "merge_queue"].contains(key) {
      // The shared REST/MCP policy parser validates these JSON values.
      continue
    }
    if self.name == "moonhub_create_run" && key == "jobs" {
      guard value is Array(jobs) &&
        jobs.length() <= 16 &&
        jobs.all(job => job is String(_)) else {
        raise ProtocolError(
          400,
          -32602,
          "jobs must be an array of up to 16 job IDs",
          None,
        )
      }
      continue
    }
    if self.name == "moonhub_create_run" && key == "inputs" {
      guard value is Object(inputs) &&
        inputs.length() <= 25 &&
        inputs
        .values()
        .all(value => {
          match value {
            String(_) | True | False | Number(_, ..) => true
            _ => false
          }
        }) else {
        raise ProtocolError(
          400,
          -32602,
          "inputs must be an object of string, boolean or number values",
          None,
        )
      }
      continue
    }
    guard value is String(_) else {
      raise ProtocolError(
        400,
        -32602,
        "Argument must be a string: " + key,
        None,
      )
    }
  }
}

///|
// One deterministic catalog supplies both discovery and input validation. Tools
// never accept arbitrary URLs, paths, SQL, or commands from the caller.
fn tool_catalog() -> Array[Tool] {
  [
    {
      name: "moonhub_get_user",
      description: "Get the authenticated account.",
      permission: "read",
      required: [],
      optional: [],
    },
    {
      name: "moonhub_list_repositories",
      description: "List ready repositories visible to the account. Filter by namespace and use page to continue when has_more is true.",
      permission: "read",
      required: [],
      optional: ["namespace", "page"],
    },
    {
      name: "moonhub_list_ssh_keys",
      description: "List the authenticated account's SSH public key fingerprints and status.",
      permission: "ssh",
      required: [],
      optional: [],
    },
    {
      name: "moonhub_add_ssh_key",
      description: "Register an OpenSSH Ed25519 public key for this account. Requires explicit user intent.",
      permission: "ssh",
      required: ["title", "public_key"],
      optional: [],
    },
    {
      name: "moonhub_revoke_ssh_key",
      description: "Revoke an SSH key belonging to this account. Requires explicit user intent.",
      permission: "ssh",
      required: ["key_id"],
      optional: [],
    },
    {
      name: "moonhub_get_repository",
      description: "Read a repository's visibility, provisioning state, default branch and SSH clone URL. Namespace managers can also inspect pending and failed repositories.",
      permission: "read",
      required: ["repository"],
      optional: [],
    },
    {
      name: "moonhub_list_repository_branches",
      description: "List branches in a repository. Use page to continue when has_more is true.",
      permission: "read",
      required: ["repository"],
      optional: ["page"],
    },
    {
      name: "moonhub_get_repository_tree",
      description: "List one directory at a branch, tag or full commit SHA. Omit ref for the default branch and path for the root. The returned SHA pins subsequent reads.",
      permission: "read",
      required: ["repository"],
      optional: ["ref", "path", "page"],
    },
    {
      name: "moonhub_get_repository_file",
      description: "Read a repository file of up to 256 KiB. Omit ref for the default branch. Inspect encoding for UTF-8 text or base64 bytes.",
      permission: "read",
      required: ["repository", "path"],
      optional: ["ref"],
    },
    {
      name: "moonhub_list_repository_commits",
      description: "List commits starting from a branch, tag or full commit SHA. Omit ref for the default branch. Use page to continue when has_more is true.",
      permission: "read",
      required: ["repository"],
      optional: ["ref", "page"],
    },
    {
      name: "moonhub_list_branch_protection",
      description: "List branch protection rules and their approval and check requirements.",
      permission: "read",
      required: ["repository"],
      optional: [],
    },
    {
      name: "moonhub_set_branch_protection",
      description: "Create or replace the entire protection rule for an exact branch name. Read the current rule before editing. Requires explicit user intent.",
      permission: "write",
      required: [
        "repository", "branch", "required_approvals", "allow_self_approval", "required_checks",
      ],
      optional: ["merge_queue"],
    },
    {
      name: "moonhub_remove_branch_protection",
      description: "Remove the protection rule for an exact branch name. Requires explicit user intent.",
      permission: "write",
      required: ["repository", "branch"],
      optional: [],
    },
    {
      name: "moonhub_create_repository",
      description: "Queue an empty repository in a personal or organization namespace. Visibility defaults to private. Poll moonhub_get_repository until state is ready before pushing.",
      permission: "write",
      required: ["repository"],
      optional: ["visibility"],
    },
    {
      name: "moonhub_list_merge_queue",
      description: "List a protected branch's active merge queue and candidate workflow runs.",
      permission: "read",
      required: ["repository", "branch"],
      optional: [],
    },
    {
      name: "moonhub_jump_merge_queue",
      description: "Add an eligible merge request to the front of the queue. Requires explicit user intent to merge.",
      permission: "merge",
      required: ["repository", "number", "version"],
      optional: ["edit_version"],
    },
    {
      name: "moonhub_remove_merge_queue_entry",
      description: "Remove a merge request from the queue using its observed entry ID.",
      permission: "write",
      required: ["repository", "number", "queue_entry"],
      optional: [],
    },
    {
      name: "moonhub_list_merge_requests",
      description: "List merge requests; status is open (default), closed or merged.",
      permission: "read",
      required: ["repository"],
      optional: ["status", "page"],
    },
    {
      name: "moonhub_get_merge_request",
      description: "Read a merge request, activity and checks, including current version, edit_version and closing_issue_numbers parsed from its description. Existing open issues in that list close only after successful merge.",
      permission: "read",
      required: ["repository", "number"],
      optional: ["page"],
    },
    {
      name: "moonhub_get_merge_request_diff",
      description: "Read the diff for an immutable MR version (defaults to current).",
      permission: "read",
      required: ["repository", "number"],
      optional: [
        "version", "commit", "format", "file_id", "page", "mode", "ignore_comments",
        "ignore_tests", "context_lines",
      ],
    },
    {
      name: "moonhub_get_merge_request_checks",
      description: "Read checks and merge readiness for the current MR version.",
      permission: "read",
      required: ["repository", "number"],
      optional: [],
    },
    {
      name: "moonhub_wait_merge_request_checks",
      description: "Wait for this MR version to become ready or blocked. Timeout is 1 to 25 seconds (default 25). A timed_out result can be followed by another wait with the same version.",
      permission: "read",
      required: ["repository", "number"],
      optional: ["timeout", "version"],
    },
    {
      name: "moonhub_list_merge_discussions",
      description: "List MR discussions, or read a full discussion by ID; page selects the list page or the 50-reply detail page. filter is all (default), unresolved or resolved.",
      permission: "read",
      required: ["repository", "number"],
      optional: ["page", "filter", "discussion"],
    },
    {
      name: "moonhub_list_issues",
      description: "List issues; status is open (default) or closed; assigned may be me.",
      permission: "read",
      required: ["repository"],
      optional: ["status", "page", "q", "assigned"],
    },
    {
      name: "moonhub_get_issue",
      description: "Read an issue and activity, including its edit_version.",
      permission: "read",
      required: ["repository", "number"],
      optional: ["page"],
    },
    {
      name: "moonhub_list_runs",
      description: "List up to 50 recent CI runs.",
      permission: "read",
      required: ["repository"],
      optional: [],
    },
    {
      name: "moonhub_get_run",
      description: "Read a CI run and its job attempt IDs.",
      permission: "read",
      required: ["repository", "number"],
      optional: [],
    },
    {
      name: "moonhub_watch_run",
      description: "Wait for a CI run to finish or require deployment approval. Returns success, failure, cancellation, deployment block or timeout. Timeout is 1 to 25 seconds (default 25).",
      permission: "read",
      required: ["repository", "number"],
      optional: ["timeout"],
    },
    {
      name: "moonhub_get_run_logs",
      description: "Read a bounded CI log page; after defaults to 0.",
      permission: "read",
      required: ["repository", "number", "attempt"],
      optional: ["after"],
    },
    {
      name: "moonhub_list_inbox",
      description: "Read notifications; filter defaults to unread.",
      permission: "read",
      required: [],
      optional: ["filter", "page"],
    },
    {
      name: "moonhub_mark_notification_read",
      description: "Mark an owned notification read.",
      permission: "write",
      required: ["number"],
      optional: [],
    },
    {
      name: "moonhub_create_issue",
      description: "Create an issue; assignee defaults to 0 (unassigned).",
      permission: "write",
      required: ["repository", "title"],
      optional: ["description", "assignee"],
    },
    {
      name: "moonhub_comment_issue",
      description: "Add an issue comment.",
      permission: "write",
      required: ["repository", "number", "body"],
      optional: [],
    },
    {
      name: "moonhub_edit_issue",
      description: "Edit an issue using the last observed edit_version.",
      permission: "write",
      required: ["repository", "number", "edit_version"],
      optional: ["title", "description", "assignee"],
    },
    {
      name: "moonhub_close_issue",
      description: "Close an issue using the last observed edit_version.",
      permission: "write",
      required: ["repository", "number", "edit_version"],
      optional: [],
    },
    {
      name: "moonhub_reopen_issue",
      description: "Reopen an issue using the last observed edit_version.",
      permission: "write",
      required: ["repository", "number", "edit_version"],
      optional: [],
    },
    {
      name: "moonhub_create_merge_request",
      description: "Create an MR without authorizing CI execution; draft is true or false (default). To close issues on successful merge, put Closes #123, Fixes #123 or Resolves #123 in description. The optional issue argument only links an issue. Returns closing_issue_numbers.",
      permission: "write",
      required: ["repository", "title", "source", "target"],
      optional: ["description", "draft", "issue"],
    },
    {
      name: "moonhub_comment_merge_request",
      description: "Comment on an observed MR version; optional source coordinates and structured document identity start an inline discussion.",
      permission: "write",
      required: ["repository", "number", "version", "body"],
      optional: [
        "commit", "path", "side", "start_line", "end_line", "document_id", "file_id",
        "hunk_id", "diff_page", "mode", "ignore_comments", "ignore_tests", "context_lines",
      ],
    },
    {
      name: "moonhub_edit_merge_request",
      description: "Edit MR title, description or target branch using the last observed edit_version. Add or remove Closes #123 / Fixes #123 / Resolves #123 in description to change which issues close on successful merge. Returns closing_issue_numbers.",
      permission: "write",
      required: ["repository", "number", "edit_version"],
      optional: ["title", "description", "target"],
    },
    {
      name: "moonhub_reply_merge_discussion",
      description: "Reply to an MR discussion.",
      permission: "write",
      required: ["repository", "number", "discussion", "body"],
      optional: [],
    },
    {
      name: "moonhub_resolve_merge_discussion",
      description: "Resolve an MR discussion using its observed state_version.",
      permission: "write",
      required: ["repository", "number", "discussion", "state_version"],
      optional: [],
    },
    {
      name: "moonhub_reopen_merge_discussion",
      description: "Reopen an MR discussion using its observed state_version.",
      permission: "write",
      required: ["repository", "number", "discussion", "state_version"],
      optional: [],
    },
    {
      name: "moonhub_list_variables",
      description: "List readable repository configuration variables and their values. Values are not secrets.",
      permission: "read",
      required: ["repository"],
      optional: [],
    },
    {
      name: "moonhub_set_variable",
      description: "Save a nonsecret repository configuration variable using its observed version (0 creates). Requires repository owner/admin access; use secrets for credentials.",
      permission: "write",
      required: ["repository", "name", "value", "version"],
      optional: [],
    },
    {
      name: "moonhub_delete_variable",
      description: "Delete a repository configuration variable using its observed version. Requires repository owner/admin access.",
      permission: "write",
      required: ["repository", "name", "version"],
      optional: [],
    },
    {
      name: "moonhub_create_run",
      description: "Execute repository workflow code in CI. Requires explicit user intent to execute.",
      permission: "execute",
      required: ["repository", "branch", "workflow"],
      optional: ["inputs", "jobs"],
    },
    {
      name: "moonhub_rerun_run",
      description: "Execute a CI run again. Requires explicit user intent to execute.",
      permission: "execute",
      required: ["repository", "number"],
      optional: [],
    },
    {
      name: "moonhub_cancel_run",
      description: "Cancel a CI run.",
      permission: "execute",
      required: ["repository", "number"],
      optional: [],
    },
    {
      name: "moonhub_approve_merge_checks",
      description: "Authorize workflow code execution for the explicitly observed MR version.",
      permission: "execute",
      required: ["repository", "number", "version"],
      optional: [],
    },
    {
      name: "moonhub_merge_merge_request",
      description: "Submit an MR merge for the explicitly observed version, subject to branch rules and checks. Successful merge closes existing open same-repository issues declared by Closes/Fixes/Resolves #123 in description; inspect closing_issue_numbers and pass the observed edit_version to confirm closures. Requires explicit user intent to merge.",
      permission: "merge",
      required: ["repository", "number", "version"],
      optional: ["edit_version"],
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
fn decimal(value : String, zero~ : Bool = false) -> Int64 raise {
  guard !value.is_empty() &&
    value.length() <= 19 &&
    value.iter().all(ch => ch.is_ascii_digit()) &&
    (value == "0" || !value.has_prefix("0")) else {
    raise @domain.BadRequest(message="Canonical decimal string required")
  }
  let number = @string.parse_int64(value) catch {
    _ => raise @domain.BadRequest(message="Invalid decimal number")
  }
  guard number > 0L || (zero && number == 0L) else {
    raise @domain.BadRequest(message="Positive number required")
  }
  number
}

///|
fn tool_page(args : Map[String, Json]) -> Int64 raise {
  let page = decimal(string_arg(args, "page", fallback="1"))
  guard page <= 100000L else {
    raise @domain.BadRequest(message="Invalid page")
  }
  page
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
async fn markdown_arg(
  pool : @database.Database,
  root : String,
  scope : @repository.RepositoryScope,
  actor : @domain.CurrentUser,
  args : Map[String, Json],
  key : String,
  fallback : String,
) -> String {
  @attachments.prepare_markdown(
    pool,
    root,
    scope,
    actor,
    string_arg(args, key, fallback~),
  )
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
  args : Map[String, Json],
  token~ : String,
) -> Json {
  match name {
    "moonhub_get_user" =>
      return {
        "id": actor.id.to_string(),
        "username": actor.name_key,
        "display_name": actor.display_name,
      }
    "moonhub_list_repositories" => {
      if !args.contains("namespace") && !args.contains("page") {
        let items = @repository.visible_repositories(pool, root, Some(actor))
        return { "items": items.map(repo => repo.path()), "has_more": false }
      }
      let namespace_filter = if args.contains("namespace") {
        Some(string_arg(args, "namespace"))
      } else {
        None
      }
      let (items, has_more) = @repository.list_accessible_repositories(
        pool,
        actor,
        namespace_filter,
        tool_page(args),
      )
      return { "items": items.map(repo => repo.path()), "has_more": has_more }
    }
    "moonhub_list_ssh_keys" =>
      return { "items": @ssh.user_ssh_keys(pool, actor).map(@dto.ssh_key_json) }
    "moonhub_add_ssh_key" => {
      let title = string_arg(args, "title").trim().to_owned()
      let key = @ssh.parse_ssh_public_key(string_arg(args, "public_key"))
      let id = @ssh.add_ssh_key(pool, actor, title, key)
      return {
        "id": id.to_string(),
        "title": title,
        "fingerprint": key.fingerprint,
      }
    }
    "moonhub_revoke_ssh_key" => {
      let id = decimal(string_arg(args, "key_id"))
      @ssh.revoke_own_ssh_key(pool, actor, id)
      return { "id": id.to_string(), "revoked": true }
    }
    "moonhub_get_repository" =>
      return @dto.repository_json(
        @repository.repository_details(
          pool,
          root,
          actor,
          tool_repo(args),
          addresses,
        ),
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
        "moonhub_list_repository_branches" => Branches(tool_page(args))
        "moonhub_get_repository_tree" =>
          Tree(revision, string_arg(args, "path", fallback=""), tool_page(args))
        "moonhub_get_repository_file" =>
          File(revision, string_arg(args, "path"))
        _ => Log(revision, tool_page(args))
      }
      let scope = @repository.repository_scope(pool, actor, repo)
      return @repository.read_repository_content(
        pool, root, actor, scope, request,
      )
    }
    "moonhub_list_branch_protection" => {
      let scope = @repository.repository_scope(pool, actor, tool_repo(args))
      return {
        "items": @collaboration.managed_branch_rules(pool, actor, scope).map(
          @dto.branch_rule_json,
        ),
      }
    }
    "moonhub_set_branch_protection" | "moonhub_remove_branch_protection" => {
      let scope = @repository.repository_scope(pool, actor, tool_repo(args))
      let branch = string_arg(args, "branch")
      let protect = name == "moonhub_set_branch_protection"
      let (approvals, self_approval, checks, merge_queue) = if protect {
        @dto.branch_rule_requirements(args)
      } else {
        (0L, false, [], None)
      }
      @collaboration.change_branch_rule(
        pool,
        root,
        actor,
        scope,
        branch,
        protect,
        approvals,
        allow_self_approval=self_approval,
        checks~,
        merge_queue~,
        preserve_merge_queue=!args.contains("merge_queue"),
        write_token=token,
      )
      return { "branch": branch, "protected": protect }
    }
    "moonhub_create_repository" =>
      return @dto.repository_json(
        @repository.create_empty_repository(
          pool,
          root,
          actor,
          tool_repo(args),
          string_arg(args, "visibility", fallback="private"),
          addresses,
          write_token=token,
        ),
      )
    "moonhub_list_inbox" => {
      let rows = @collaboration.inbox_items(
        pool,
        actor,
        string_arg(args, "filter", fallback="unread"),
        tool_page(args),
      )
      return {
        "unread": @collaboration.unread_notification_count(pool, actor).to_string(),
        "has_more": rows.length() > 50,
        "items": rows
        .iter()
        .take(50)
        .map(item => {
          (
            {
              "id": item.id.to_string(),
              "repository": item.repo.path(),
              "number": item.number.to_string(),
              "title": item.title,
              "kind": item.kind,
              "read": item.read,
              "url": item.url(),
            } : Json)
        })
        .collect(),
      }
    }
    "moonhub_mark_notification_read" =>
      return {
        "url": @collaboration.mark_notification_read(
          pool,
          actor,
          decimal(string_arg(args, "number")),
        ).url(),
      }
    _ => ()
  }
  let repo = tool_repo(args)
  let scope = @repository.repository_scope(pool, actor, repo)
  let id = if args.contains("number") {
    decimal(string_arg(args, "number"))
  } else {
    0L
  }
  match name {
    "moonhub_list_merge_queue" => {
      let branch = string_arg(args, "branch")
      @dto.merge_queue_json(
        branch,
        @collaboration.merge_queue_items(pool, scope, Some(actor), branch),
      )
    }
    "moonhub_list_merge_requests" => {
      let status = string_arg(args, "status", fallback="open")
      guard ["open", "closed", "merged"].contains(status) else {
        raise @domain.BadRequest(message="Invalid MR status")
      }
      let rows = @collaboration.list_merge_requests(
        pool,
        scope,
        status,
        tool_page(args),
      )
      {
        "items": rows.iter().take(50).map(@dto.mr_json).collect(),
        "has_more": rows.length() > 50,
      }
    }
    "moonhub_get_merge_request_checks" => {
      let (version, checks, readiness) = @collaboration.observe_merge_checks(
        pool, actor, scope, id,
      )
      @dto.merge_checks_json(version, checks, readiness)
    }
    "moonhub_wait_merge_request_checks" | "moonhub_watch_run" =>
      wait_for_tool(pool, token, scope, id, name, args)
    "moonhub_get_merge_request"
    | "moonhub_get_merge_request_diff"
    | "moonhub_list_merge_discussions" => {
      let mr = @collaboration.require_merge_request(pool, scope, id)
      match name {
        "moonhub_get_merge_request_diff" => {
          let version = decimal(
            string_arg(args, "version", fallback=mr.version.to_string()),
          )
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
          guard format == "patch" || format == "structured" else {
            raise @domain.BadRequest(message="invalid diff format")
          }
          if format == "structured" {
            let page = tool_page(args)
            let result = diff_executor.structured(
              dir,
              comparison.base_sha,
              comparison.head_sha,
              @gitops.diff_options(
                mode=string_arg(args, "mode", fallback="lexical"),
                ignore_comments=string_arg(
                  args,
                  "ignore_comments",
                  fallback="true",
                ),
                ignore_tests=string_arg(args, "ignore_tests", fallback="true"),
                context_lines=@string.parse_int(
                  string_arg(args, "context_lines", fallback="3"),
                ) catch {
                  _ => raise @domain.BadRequest(message="invalid context lines")
                },
              ),
              page=page.to_int(),
              file_id=string_arg(args, "file_id", fallback=""),
            )
            ignore(@identity.authenticate_access_token(pool, token, "read"))
            @repository.require_repository_read(pool, Some(actor), scope)
            if result is Object(fields) {
              fields.set("version", Json(version.to_string()))
            }
            return result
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
          {
            "version": version.to_string(),
            "target": revision.target_branch,
            "base_sha": comparison.base_sha,
            "head_sha": comparison.head_sha,
            "patch": patch,
          }
        }
        "moonhub_list_merge_discussions" => {
          let page = tool_page(args)
          if args.get("discussion") is Some(_) {
            let discussion = @collaboration.merge_discussion(
              pool,
              scope,
              actor,
              mr,
              decimal(string_arg(args, "discussion")),
              page~,
            )
            {
              "discussion": @dto.discussion_json(discussion),
              "has_more": page * 50L < discussion.reply_count,
            }
          } else {
            let rows = @collaboration.list_merge_discussions(
              pool,
              scope,
              actor,
              mr,
              page,
              filter=string_arg(args, "filter", fallback="all"),
            )
            {
              "items": rows
              .iter()
              .take(50)
              .map(d => @dto.discussion_json(d, preview=true))
              .collect(),
              "has_more": rows.length() > 50,
            }
          }
        }
        _ => {
          let rows = @collaboration.list_merge_activity(
            pool,
            mr,
            tool_page(args),
          )
          {
            "mr": @dto.mr_json(mr),
            "activity": rows
            .iter()
            .take(50)
            .map(a => @dto.activity_json(a))
            .collect(),
            "has_more": rows.length() > 50,
            "checks": @collaboration.merge_checks(pool, mr).map(@dto.check_json),
          }
        }
      }
    }
    "moonhub_list_issues" => {
      let status = string_arg(args, "status", fallback="open")
      guard ["open", "closed"].contains(status) else {
        raise @domain.BadRequest(message="Invalid issue status")
      }
      let assigned = string_arg(args, "assigned", fallback="")
      guard ["", "me"].contains(assigned) else {
        raise @domain.BadRequest(message="assigned must be me")
      }
      let rows = @collaboration.list_issues(
        pool,
        scope,
        status,
        tool_page(args),
        assigned == "me",
        actor.id,
        string_arg(args, "q", fallback=""),
      )
      {
        "items": rows.iter().take(50).map(@dto.issue_json).collect(),
        "has_more": rows.length() > 50,
      }
    }
    "moonhub_get_issue" => {
      let issue = @collaboration.require_issue(pool, scope, id)
      let rows = @collaboration.list_issue_activity(
        pool,
        issue,
        tool_page(args),
      )
      {
        "issue": @dto.issue_json(issue),
        "has_more": rows.length() > 50,
        "activity": rows
        .iter()
        .take(50)
        .map(a => {
          (
            {
              "actor": a.actor,
              "kind": a.kind,
              "body": a.body,
              "created_at": a.created_at,
            } : Json)
        })
        .collect(),
      }
    }
    "moonhub_create_issue" => {
      let created = @collaboration.create_issue(
        pool,
        scope,
        actor,
        string_arg(args, "title"),
        markdown_arg(pool, root, scope, actor, args, "description", ""),
        decimal(string_arg(args, "assignee", fallback="0"), zero=true),
      )
      @dto.issue_json(@collaboration.require_issue(pool, scope, created))
    }
    "moonhub_comment_issue"
    | "moonhub_edit_issue"
    | "moonhub_close_issue"
    | "moonhub_reopen_issue" => {
      let issue = @collaboration.require_issue(pool, scope, id)
      let action = match name {
        "moonhub_comment_issue" => "comment"
        "moonhub_edit_issue" => "edit"
        "moonhub_close_issue" => "close"
        _ => "reopen"
      }
      @collaboration.mutate_issue(
        pool,
        scope,
        actor,
        issue,
        if action == "comment" {
          issue.edit_version
        } else {
          decimal(string_arg(args, "edit_version"))
        },
        action,
        string_arg(args, "title", fallback=issue.title),
        markdown_arg(
          pool,
          root,
          scope,
          actor,
          args,
          "description",
          issue.description,
        ),
        decimal(
          string_arg(args, "assignee", fallback=issue.assignee_id.to_string()),
          zero=true,
        ),
        markdown_arg(pool, root, scope, actor, args, "body", ""),
      )
      @dto.issue_json(@collaboration.require_issue(pool, scope, id))
    }
    "moonhub_create_merge_request" => {
      let draft = string_arg(args, "draft", fallback="false")
      guard ["true", "false"].contains(draft) else {
        raise @domain.BadRequest(message="draft must be true or false")
      }
      let description = markdown_arg(
        pool, root, scope, actor, args, "description", "",
      )
      @repository.with_repository_write(pool, root, actor, scope, (scope, dir) => {
        @dto.mr_json(
          @collaboration.create_merge_request(
            pool,
            scope,
            dir,
            actor,
            string_arg(args, "title"),
            description,
            string_arg(args, "source"),
            string_arg(args, "target"),
            draft == "true",
            issue=decimal(string_arg(args, "issue", fallback="0"), zero=true),
            authorize_checks=false,
          ),
        )
      })
    }
    "moonhub_comment_merge_request"
    | "moonhub_edit_merge_request"
    | "moonhub_reply_merge_discussion"
    | "moonhub_resolve_merge_discussion"
    | "moonhub_reopen_merge_discussion"
    | "moonhub_approve_merge_checks"
    | "moonhub_merge_merge_request"
    | "moonhub_jump_merge_queue"
    | "moonhub_remove_merge_queue_entry" => {
      let prepared = if name == "moonhub_comment_merge_request" &&
        args.contains("path") {
        let mr = @collaboration.require_merge_request(pool, scope, id)
        let fields : Map[String, String] = Map([])
        for
          key in [
            "document_id", "file_id", "hunk_id", "diff_page", "mode", "ignore_comments",
            "ignore_tests", "context_lines",
          ] {
          if args.contains(key) {
            fields.set(key, string_arg(args, key))
          }
        }
        let (reader, dir) = @repository.open_repository_read(
          pool,
          root,
          Some(actor),
          scope,
        )
        defer reader.close()
        Some(
          @collaboration.prepare_anchored_merge_discussion(
            pool,
            scope,
            actor,
            mr,
            dir,
            decimal(string_arg(args, "version")),
            args
            .get("commit")
            .map(_ => string_arg(args, "commit"))
            .filter(s => !s.is_empty()),
            string_arg(args, "path"),
            string_arg(args, "side"),
            decimal(string_arg(args, "start_line")),
            decimal(
              string_arg(
                args,
                "end_line",
                fallback=string_arg(args, "start_line"),
              ),
            ),
            markdown_arg(pool, root, scope, actor, args, "body", ""),
            structured?=@web_context.diff_selection(fields).map(selection => {
              (diff_executor, selection)
            }),
          ),
        )
      } else {
        None
      }
      @repository.with_repository_write(pool, root, actor, scope, (scope, dir) => {
        let mr = @collaboration.require_merge_request(pool, scope, id)
        if [
            "moonhub_approve_merge_checks", "moonhub_merge_merge_request", "moonhub_jump_merge_queue",
          ].contains(name) {
          @collaboration.require_current_merge_comparison(
            pool,
            dir,
            mr,
            decimal(string_arg(args, "version")),
          )
          ignore(
            @identity.authenticate_access_token(
              pool,
              token,
              if name == "moonhub_approve_merge_checks" {
                "execute"
              } else {
                "merge"
              },
            ),
          )
        }
        match name {
          "moonhub_comment_merge_request" =>
            if prepared is Some(prepared) {
              ignore(
                @collaboration.create_prepared_merge_discussion(
                  pool, scope, actor, mr, prepared,
                ),
              )
            } else {
              @collaboration.submit_merge_review(
                pool,
                actor,
                mr,
                decimal(string_arg(args, "version")),
                "comment",
                markdown_arg(pool, root, scope, actor, args, "body", ""),
              )
            }
          "moonhub_edit_merge_request" => {
            guard args.contains("title") ||
              args.contains("description") ||
              args.contains("target") else {
              raise @domain.BadRequest(
                message="MR edit requires title, description or target",
              )
            }
            @collaboration.update_merge_request(
              pool,
              scope,
              dir,
              actor,
              mr,
              string_arg(args, "title", fallback=mr.title),
              markdown_arg(
                pool,
                root,
                scope,
                actor,
                args,
                "description",
                mr.description,
              ),
              string_arg(args, "target", fallback=mr.target),
              decimal(string_arg(args, "edit_version")),
            )
          }
          "moonhub_reply_merge_discussion" =>
            ignore(
              @collaboration.reply_merge_discussion(
                pool,
                scope,
                actor,
                mr,
                decimal(string_arg(args, "discussion")),
                markdown_arg(pool, root, scope, actor, args, "body", ""),
              ),
            )
          "moonhub_resolve_merge_discussion"
          | "moonhub_reopen_merge_discussion" =>
            @collaboration.set_merge_discussion_resolved(
              pool,
              scope,
              actor,
              mr,
              decimal(string_arg(args, "discussion")),
              decimal(string_arg(args, "state_version")),
              name == "moonhub_resolve_merge_discussion",
            )
          "moonhub_approve_merge_checks" =>
            @collaboration.approve_merge_checks(
              pool,
              scope,
              actor,
              mr,
              decimal(string_arg(args, "version")),
            )
          "moonhub_remove_merge_queue_entry" => {
            ignore(@identity.authenticate_access_token(pool, token, "write"))
            @collaboration.dequeue_merge(
              pool,
              scope,
              dir,
              actor,
              id,
              decimal(string_arg(args, "queue_entry")),
            )
          }
          _ =>
            @collaboration.enqueue_merge(
              pool,
              scope,
              actor,
              mr,
              decimal(string_arg(args, "version")),
              jump_queue=name == "moonhub_jump_merge_queue",
              edit_version=if args.contains("edit_version") {
                Some(decimal(string_arg(args, "edit_version")))
              } else {
                None
              },
            )
        }
        @dto.mr_json(@collaboration.require_merge_request(pool, scope, id))
      })
    }
    "moonhub_list_variables" =>
      {
        "items": @runtime.list_variables(pool, actor, repo).map(
          @dto.variable_json,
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
        decimal(string_arg(args, "version"), zero=true),
      )
      let variable = @runtime.list_variables(pool, actor, repo)
        .iter()
        .find_first(variable => variable.name == name)
      guard variable is Some(variable) else {
        raise @domain.NotFound(message="Variable changed. Reload its value.")
      }
      @dto.variable_json(variable)
    }
    "moonhub_delete_variable" => {
      @runtime.delete_variable(
        pool,
        actor,
        repo,
        string_arg(args, "name"),
        decimal(string_arg(args, "version")),
      )
      { "ok": true }
    }
    "moonhub_list_runs" =>
      {
        "items": @runtime.list_runs(pool, actor, repo)
        .iter()
        .take(50)
        .map(@dto.run_json)
        .collect(),
      }
    "moonhub_get_run" =>
      {
        "run": @dto.run_json(@runtime.get_run(pool, actor, repo, id)),
        "jobs": @runtime.list_jobs(pool, actor, repo, id).map(job => {
          (
            {
              "key": job.job_key,
              "status": match job.state {
                Waiting => "waiting"
                Queued => "queued"
                Leased => "leased"
                Running => "running"
                Completed => "completed"
              },
              "conclusion": @dto.conclusion_json(job.conclusion),
              "attempt": job.attempt_id.map(id => id.to_string()).unwrap_or(""),
            } : Json)
        }),
      }
    "moonhub_get_run_logs" => {
      let logs = coordinator.read_log_page(
        actor,
        repo,
        id,
        decimal(string_arg(args, "attempt")),
        after=decimal(string_arg(args, "after", fallback="0"), zero=true),
      )
      {
        "chunks": logs.chunks.map(chunk => {
          (
            {
              "id": chunk.id,
              "step": chunk.step_id,
              "stream": chunk.stream,
              "text": chunk.text,
            } : Json)
        }),
        "next_cursor": logs.next_cursor,
        "has_more": logs.has_more,
        "complete": logs.complete,
      }
    }
    "moonhub_create_run" =>
      @dto.run_json(
        @pipeline.create_run(
          pool,
          root,
          actor,
          repo,
          string_arg(args, "branch"),
          string_arg(args, "workflow"),
          jobs=if args.get("jobs") is Some(value) {
            @json.from_json(value)
          } else {
            []
          },
          inputs=match args.get("inputs") {
            None => Map([])
            Some(Object(values)) => values
            _ =>
              raise @domain.BadRequest(message="inputs must be a JSON object")
          },
        ),
      )
    "moonhub_rerun_run" =>
      @dto.run_json(@pipeline.rerun_run(pool, root, actor, repo, id))
    "moonhub_cancel_run" => {
      coordinator.cancel_run(actor, repo, id)
      @dto.run_json(@runtime.get_run(pool, actor, repo, id))
    }
    _ => raise @domain.BadRequest(message="Unsupported tool")
  }
}
