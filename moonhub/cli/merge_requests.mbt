///|
fn mr_command() -> @argparse.Command {
  let number = @argparse.PositionArg(
    "number",
    num_args=@argparse.ValueRange::single(),
    about="Merge request number.",
  )
  let match_head = @argparse.OptionArg(
    "match-head-commit",
    required=true,
    about="Observed full head SHA.",
  )
  let base_sha = @argparse.OptionArg(
    "base-sha",
    about="Start of the observed comparison.",
  )
  let head_sha = @argparse.OptionArg(
    "head-sha",
    about="End of the observed comparison.",
  )
  let target_sha = @argparse.OptionArg(
    "target-sha",
    about="Original target tip for a saved comparison.",
  )
  let expected_target = @argparse.OptionArg(
    "target",
    about="Observed target branch.",
  )
  let reviewed_target = @argparse.OptionArg(
    "target",
    required=true,
    about="Observed target branch.",
  )
  let merge_base = @argparse.OptionArg(
    "merge-base-sha",
    required=true,
    about="Merge base you reviewed.",
  )
  let generation = @argparse.OptionArg(
    "check-generation",
    required=true,
    about="Observed check_generation from mr view --json.",
  )
  let confirmation = @argparse.OptionArg(
    "edit-version",
    required=true,
    about="Observed edit_version confirming metadata and issue closures.",
  )
  let target = @argparse.OptionArg(
    "target",
    about="Target branch. Creation defaults to the repository default branch.",
  )
  let comment = @argparse.OptionArg(
    "comment",
    required=true,
    about="Comment activity ID from mr view --json.",
  )
  let comment_version = @argparse.OptionArg(
    "version",
    required=true,
    about="The comment activity’s own version from mr view --json.",
  )
  let discussion = @argparse.OptionArg(
    "discussion",
    required=true,
    about="Discussion ID from mr discussions --json.",
  )
  let state_version = @argparse.OptionArg(
    "state-version",
    required=true,
    about="Observed state_version from mr discussions --json.",
  )
  let diff_options = [
    @argparse.OptionArg(
      "commit",
      about="Full lowercase commit SHA within the MR comparison.",
    ),
    @argparse.OptionArg(
      "file-id",
      about="Opaque file ID from mr diff --format structured --json.",
    ),
    @argparse.OptionArg(
      "mode",
      about="Structured diff mode (lexical, ast or line).",
    ),
    @argparse.OptionArg(
      "ignore-comments",
      about="Filter comments (true or false).",
    ),
    @argparse.OptionArg("ignore-tests", about="Filter tests (true or false)."),
    @argparse.OptionArg(
      "context-lines",
      about="Structured diff context lines (0–\{@diff_protocol.line_limit}, default \{@diff_protocol.context_lines}).",
    ),
  ]
  @argparse.Command(
    "mr",
    about="Manage merge requests and reviews. Closes #123 closes an issue after merge.",
    arg_required_else_help=true,
    subcommand_required=true,
    subcommands=[
      @argparse.Command(
        "list",
        about=(
          #|List merge requests.
          #|Example: moonhub mr list --status open
        ),
        options=[
          repo_option(),
          page_option(),
          @argparse.OptionArg(
            "status",
            default_values=["open"],
            about="Select open, closed or merged.",
          ),
          @argparse.OptionArg(
            "assignee",
            about="Filter by assignee account ID.",
          ),
        ],
      ),
      @argparse.Command(
        "create",
        about=(
          #|Create a merge request. Use Closes #123 in the description to close an issue after merge.
          #|Example: moonhub mr create --title "Fix bug" --push
        ),
        options=[
          repo_option(),
          @argparse.OptionArg(
            "title",
            required=true,
            about="Merge request title.",
          ),
          @argparse.OptionArg(
            "source",
            about="Source branch. Defaults to the checked-out branch.",
          ),
          target,
          @argparse.OptionArg(
            "body",
            conflicts_with=["body-file"],
            about="Merge request description text.",
          ),
          body_file_option(),
          @argparse.OptionArg(
            "assignee",
            about="Account ID. Use 0 to leave unassigned.",
          ),
          @argparse.OptionArg(
            "protocol",
            about="Git protocol for --push (https or ssh).",
          ),
        ],
        flags=[
          @argparse.FlagArg(
            "push",
            about="Push the current branch to the matching origin first.",
          ),
          @argparse.FlagArg(
            "draft",
            about="Create a draft. Use mr ready to request review.",
          ),
        ],
      ),
      @argparse.Command(
        "view",
        about=(
          #|Show head, base, edit_version, activity and closing_issue_numbers.
          #|Example: moonhub mr view 12 --page 2 --json
        ),
        positionals=[number],
        options=[repo_option(), page_option()],
      ),
      @argparse.Command(
        "commits",
        about=(
          #|List the commits in the current or saved comparison.
          #|Example: moonhub mr commits 12 --json
        ),
        positionals=[number],
        options=[
          repo_option(),
          base_sha,
          head_sha,
          expected_target,
          target_sha,
          page_option(),
          @argparse.OptionArg("commit", about="Only show this commit."),
        ],
      ),
      @argparse.Command(
        "diff",
        about=(
          #|Show changes in the full comparison or a single commit.
          #|Example: moonhub mr diff 12
        ),
        positionals=[number],
        options=[
          repo_option(),
          base_sha,
          head_sha,
          expected_target,
          target_sha,
          page_option(),
          @argparse.OptionArg(
            "format",
            about="Use patch (default) or structured.",
          ),
          ..diff_options,
        ],
      ),
      @argparse.Command(
        "checks",
        about=(
          #|Show required CI checks and merge readiness.
          #|Example: moonhub mr checks 12 --wait --timeout 120
        ),
        positionals=[number],
        options=[
          repo_option(),
          @argparse.OptionArg(
            "timeout",
            requires=["wait"],
            about="Maximum wait in seconds (1–86400, default 300).",
          ),
        ],
        flags=[
          @argparse.FlagArg(
            "wait",
            about="Wait for the current head to become ready or blocked.",
          ),
        ],
      ),
      @argparse.Command(
        "comment",
        about=(
          #|Post a general comment on the merge request.
          #|Example: moonhub mr comment 12 --body-file comment.md
        ),
        positionals=[number],
        options=[repo_option(), body_file_option(required=true)],
      ),
      @argparse.Command(
        "review",
        about=(
          #|Review the observed head with a write token.
          #|Example: moonhub mr review 12 --commit "$HEAD_SHA" --target "$TARGET" --merge-base-sha "$BASE_SHA" --check-generation "$GENERATION" --decision approved
        ),
        positionals=[number],
        options=[
          repo_option(),
          @argparse.OptionArg(
            "commit",
            required=true,
            about="Full SHA you reviewed.",
          ),
          merge_base,
          reviewed_target,
          generation,
          @argparse.OptionArg(
            "decision",
            required=true,
            about="Choose approved, changes_requested, withdrawn or comment.",
          ),
          body_file_option(),
        ],
      ),
      @argparse.Command(
        "request-review",
        about=(
          #|Request a review from an eligible account or an organization team.
          #|Example: moonhub mr request-review 12 --reviewer 7
        ),
        positionals=[number],
        options=[
          repo_option(),
          @argparse.OptionArg(
            "reviewer",
            about="Account ID from eligible_reviewers in mr view --json.",
          ),
          @argparse.OptionArg(
            "team",
            about="Organization team slug (or @org/team) with access to this repository.",
          ),
        ],
      ),
      @argparse.Command(
        "remove-reviewer",
        about=(
          #|Remove a requested reviewer from an open merge request without deleting submitted reviews.
          #|Example: moonhub mr remove-reviewer 12 --reviewer 7
        ),
        positionals=[number],
        options=[
          repo_option(),
          @argparse.OptionArg(
            "reviewer",
            required=true,
            about="Account ID of the reviewer to remove.",
          ),
        ],
      ),
      @argparse.Command(
        "merge",
        about=(
          #|Queue a merge request for merging. Check closing_issue_numbers for Closes directives first.
          #|Example: moonhub mr merge 12 --match-head-commit "$HEAD_SHA" --target "$TARGET" --merge-base-sha "$BASE_SHA" --check-generation "$GENERATION" --edit-version "$EDIT_VERSION"
        ),
        positionals=[number],
        options=[
          repo_option(),
          match_head,
          reviewed_target,
          merge_base,
          generation,
          confirmation,
        ],
      ),
      @argparse.Command(
        "queue",
        about=(
          #|List queue entries and candidate workflow runs for a protected branch.
          #|Example: moonhub mr queue --branch main
        ),
        options=[
          repo_option(),
          @argparse.OptionArg(
            "branch",
            required=true,
            about="Exact target branch.",
          ),
        ],
      ),
      @argparse.Command(
        "jump-queue",
        about=(
          #|Move an eligible merge request to the front of its queue.
          #|Example: moonhub mr jump-queue 12 --match-head-commit "$HEAD_SHA" --target "$TARGET" --merge-base-sha "$BASE_SHA" --check-generation "$GENERATION" --edit-version "$EDIT_VERSION"
        ),
        positionals=[number],
        options=[
          repo_option(),
          match_head,
          reviewed_target,
          merge_base,
          generation,
          confirmation,
        ],
      ),
      @argparse.Command(
        "dequeue",
        about=(
          #|Remove a merge request from the queue.
          #|Example: moonhub mr dequeue 12 --queue-entry 42
        ),
        positionals=[number],
        options=[
          repo_option(),
          @argparse.OptionArg(
            "queue-entry",
            required=true,
            about="Active entry ID from mr queue.",
          ),
        ],
      ),
      @argparse.Command(
        "approve-checks",
        about=(
          #|Authorize checks with an execute token and manager access.
          #|Example: moonhub mr approve-checks 12 --match-head-commit "$HEAD_SHA" --target main --check-generation 1
        ),
        positionals=[number],
        options=[repo_option(), match_head, reviewed_target, generation],
      ),
      @argparse.Command(
        "close",
        about=(
          #|Close a merge request.
          #|Example: moonhub mr close 12 --edit-version 2
        ),
        positionals=[number],
        options=[repo_option(), edit_version_option()],
      ),
      @argparse.Command(
        "reopen",
        about=(
          #|Reopen a merge request.
          #|Example: moonhub mr reopen 12 --edit-version 2
        ),
        positionals=[number],
        options=[repo_option(), edit_version_option()],
      ),
      @argparse.Command(
        "draft",
        about=(
          #|Mark a merge request as a draft.
          #|Example: moonhub mr draft 12 --edit-version 2
        ),
        positionals=[number],
        options=[repo_option(), edit_version_option()],
      ),
      @argparse.Command(
        "ready",
        about=(
          #|Mark a draft ready for review.
          #|Example: moonhub mr ready 12 --edit-version 2
        ),
        positionals=[number],
        options=[repo_option(), edit_version_option()],
      ),
      @argparse.Command(
        "edit",
        about=(
          #|Edit the merge request and update any Closes directives.
          #|Example: moonhub mr edit 12 --edit-version 2 --title "Updated title"
        ),
        positionals=[number],
        options=[
          repo_option(),
          edit_version_option(),
          @argparse.OptionArg("title", about="New title."),
          body_file_option(),
          target,
          @argparse.OptionArg(
            "assignee",
            about="Account ID. Use 0 to remove the assignee.",
          ),
        ],
        groups=[
          @argparse.ArgGroup("changes", required=true, args=[
            "title", "body-file", "target", "assignee",
          ]),
        ],
      ),
      @argparse.Command(
        "checkout",
        about=(
          #|Fetch and check out the recorded commit in a new local branch.
          #|Example: moonhub mr checkout 12 --branch review-12
        ),
        positionals=[number],
        options=[
          repo_option(),
          @argparse.OptionArg(
            "branch",
            about="Local branch name. Defaults to mr-NUMBER.",
          ),
        ],
      ),
      @argparse.Command(
        "delete-comment",
        about=(
          #|Hide a plain comment.
          #|Example: moonhub mr delete-comment 12 --comment 42 --version 1
        ),
        positionals=[number],
        options=[repo_option(), comment, comment_version],
      ),
      @argparse.Command(
        "restore-comment",
        about=(
          #|Restore a hidden comment.
          #|Example: moonhub mr restore-comment 12 --comment 42 --version 1
        ),
        positionals=[number],
        options=[repo_option(), comment, comment_version],
      ),
      @argparse.Command(
        "discussions",
        about=(
          #|List discussions or read one with its replies and state_version.
          #|Example: moonhub mr discussions 12 --filter unresolved
        ),
        positionals=[number],
        options=[
          repo_option(),
          page_option(),
          @argparse.OptionArg("discussion", about="Discussion ID."),
          @argparse.OptionArg(
            "filter",
            default_values=["all"],
            about="Select all, unresolved or resolved.",
          ),
        ],
      ),
      @argparse.Command(
        "inline-comment",
        about=(
          #|Comment on lines in the observed diff.
          #|Example: moonhub mr inline-comment 12 --base-sha "$BASE_SHA" --head-sha "$HEAD_SHA" --target main --path main.mbt --side new --start-line 10 --body-file comment.md
        ),
        positionals=[number],
        options=[
          repo_option(),
          base_sha,
          head_sha,
          expected_target,
          target_sha,
          body_file_option(required=true),
          @argparse.OptionArg(
            "path",
            required=true,
            about="Repository-relative path on the selected side.",
          ),
          @argparse.OptionArg("side", required=true, about="Choose old or new."),
          @argparse.OptionArg(
            "start-line",
            required=true,
            about="First original line, starting at 1.",
          ),
          @argparse.OptionArg(
            "end-line",
            about="Last line inclusive. Defaults to --start-line (at most \{@diff_protocol.MAX_INLINE_LINES} lines).",
          ),
          @argparse.OptionArg(
            "document-id",
            about="Document ID from the structured file diff.",
          ),
          @argparse.OptionArg(
            "hunk-id",
            about="Hunk ID from the structured file diff.",
          ),
          @argparse.OptionArg(
            "diff-page",
            about="Manifest page of the structured file diff.",
          ),
          ..diff_options,
        ],
      ),
      @argparse.Command(
        "reply",
        about=(
          #|Reply to a discussion.
          #|Example: moonhub mr reply 12 --discussion 42 --body-file reply.md
        ),
        positionals=[number],
        options=[repo_option(), discussion, body_file_option(required=true)],
      ),
      @argparse.Command(
        "resolve-discussion",
        about=(
          #|Resolve a discussion.
          #|Example: moonhub mr resolve-discussion 12 --discussion 42 --state-version 2
        ),
        positionals=[number],
        options=[repo_option(), discussion, state_version],
      ),
      @argparse.Command(
        "reopen-discussion",
        about=(
          #|Reopen a discussion.
          #|Example: moonhub mr reopen-discussion 12 --discussion 42 --state-version 2
        ),
        positionals=[number],
        options=[repo_option(), discussion, state_version],
      ),
    ],
  )
}

///|
async fn run_mr(
  action : String,
  repo : String,
  options : @argparse.Matches,
  server : String,
  token : String,
  allow_http~ : Bool,
) -> Int32 {
  let base = "/repos/" + repo
  if action == "create" {
    create_cli_merge_request(repo, base, options, server, token, allow_http~)
    return 0
  }
  if action == "checkout" {
    checkout_merge_request(repo, base, options, server, token, allow_http~)
    return 0
  }
  let id = option(options, "number").map(decimal).unwrap_or("")
  if action == "checks" && options.flags.get("wait").unwrap_or(false) {
    return run_watch(
      "\{base}/mrs/\{id}/checks",
      options,
      server,
      token,
      allow_http~,
      merge_request=true,
    )
  }
  let (path, body) : (String, Json?) = match action {
    "list" => {
      let assignee_param = match option(options, "assignee") {
        Some(value) => "&assignee=\{escape(decimal(value))}"
        None => ""
      }
      (
        "\{base}/mrs?status=\{escape(required(options, "status"))}&page=\{page_number(options)}\{assignee_param}",
        None,
      )
    }
    "view" => ("\{base}/mrs/\{id}?page=\{page_number(options)}", None)
    "diff" | "commits" =>
      (
        "\{base}/mrs/\{id}/\{action}?page=" +
        page_number(options) +
        option(options, "commit")
        .map(commit => "&commit=" + escape(commit))
        .unwrap_or("") +
        [
          "base-sha", "head-sha", "target", "target-sha", "format", "file-id", "mode",
          "ignore-comments", "ignore-tests", "context-lines",
        ]
        .iter()
        .filter_map(name => {
          option(options, name).map(value => {
            "&" + name.replace(old="-", new="_") + "=" + escape(value)
          })
        })
        .collect()
        .join(""),
        None,
      )
    "checks" => ("\{base}/mrs/\{id}/checks", None)
    "discussions" => {
      let selection = if option(options, "discussion") is Some(id) {
        "discussion=" + decimal(id)
      } else {
        "filter=" + escape(required(options, "filter"))
      }
      (
        "\{base}/mrs/\{id}/discussions?\{selection}&page=\{page_number(options)}",
        None,
      )
    }
    "inline-comment" => {
      let flag = fn(key) raise {
        option(options, key).map(value => {
          match value {
            "true" => true
            "false" => false
            _ => raise Invalid("invalid diff boolean")
          }
        })
      }
      let input : @v1.InlineComment = {
        base_sha: contract_option(options, "base-sha"),
        target_sha: option(options, "target-sha").map(_ => {
          contract_option(options, "target-sha")
        }),
        head_sha: contract_option(options, "head-sha"),
        target: required(options, "target"),
        commit: option(options, "commit"),
        path: required(options, "path"),
        side: required(options, "side"),
        body: read_body(options),
        start_line: contract_option(options, "start-line"),
        end_line: option(options, "end-line").map(_ => {
          contract_option(options, "end-line")
        }),
        document_id: option(options, "document-id"),
        file_id: option(options, "file-id"),
        hunk_id: option(options, "hunk-id"),
        diff_page: option(options, "diff-page").map(_ => {
          contract_option(options, "diff-page")
        }),
        mode: option(options, "mode"),
        ignore_comments: flag("ignore-comments"),
        ignore_tests: flag("ignore-tests"),
        context_lines: option(options, "context-lines").map(_ => {
          contract_option(options, "context-lines")
        }),
      }
      ("\{base}/mrs/\{id}/inline-comment", Some(ToJson::to_json(input)))
    }
    "reply" =>
      (
        "\{base}/mrs/\{id}/reply",
        Some(
          ToJson::to_json(@v1.DiscussionReply::{
            discussion: contract_option(options, "discussion"),
            body: read_body(options),
          }),
        ),
      )
    "resolve-discussion" | "reopen-discussion" =>
      (
        "\{base}/mrs/\{id}/\{action}",
        Some(
          ToJson::to_json(@v1.ChangeDiscussionState::{
            discussion: contract_option(options, "discussion"),
            state_version: contract_option(options, "state-version"),
          }),
        ),
      )
    "edit" => {
      let assignment : @v1.Nullable[@v1.UserId]? = option(options, "assignee").map(id => {
          if id == "0" {
            Nullable(None)
          } else {
            Nullable(Some(contract_option(options, "assignee")))
          }
        },
      )
      let input : @v1.MergeRequestEdit = {
        edit_version: contract_option(options, "edit-version"),
        title: option(options, "title"),
        target: option(options, "target"),
        description: if option(options, "body-file") is Some(_) {
          Some(read_body(options))
        } else {
          None
        },
        assignee: assignment,
      }
      ("\{base}/mrs/\{id}/edit", Some(ToJson::to_json(input)))
    }
    "delete-comment" | "restore-comment" =>
      (
        "\{base}/mrs/\{id}/\{action}",
        Some(
          ToJson::to_json(@v1.ChangeComment::{
            comment: contract_option(options, "comment"),
            version: contract_option(options, "version"),
          }),
        ),
      )
    "comment" =>
      (
        "\{base}/mrs/\{id}/comment",
        Some(ToJson::to_json(@v1.MergeComment::{ body: read_body(options), })),
      )
    "review" => {
      let input : @v1.ReviewRequest = {
        commit_id: contract_option(options, "commit"),
        merge_base_sha: contract_option(options, "merge-base-sha"),
        target: required(options, "target"),
        check_generation: contract_option(options, "check-generation"),
        decision: contract_option(options, "decision"),
        body: Some(read_body(options)),
      }
      ("\{base}/mrs/\{id}/review", Some(ToJson::to_json(input)))
    }
    "request-review" => {
      let reviewer : @v1.UserId? = match option(options, "reviewer") {
        Some(_) => Some(contract_option(options, "reviewer"))
        None => None
      }
      let team_slug = option(options, "team")
      guard (reviewer is Some(_)) != (team_slug is Some(_)) else {
        raise Invalid("specify exactly one of --reviewer or --team")
      }
      (
        "\{base}/mrs/\{id}/request-review",
        Some(ToJson::to_json(@v1.RequestReviewInput::{ reviewer, team_slug, })),
      )
    }
    "remove-reviewer" =>
      (
        "\{base}/mrs/\{id}/remove-reviewer",
        Some(
          ToJson::to_json(@v1.RequestReviewer::{
            reviewer: contract_option(options, "reviewer"),
          }),
        ),
      )
    "queue" =>
      (
        base + "/merge-queue?branch=" + escape(required(options, "branch")),
        None,
      )
    "dequeue" =>
      (
        "\{base}/mrs/\{id}/dequeue",
        Some(
          ToJson::to_json(@v1.DequeueMerge::{
            queue_entry: contract_option(options, "queue-entry"),
          }),
        ),
      )
    "merge" | "jump-queue" => {
      let input : @v1.MergeRequestAction = {
        sha: contract_option(options, "match-head-commit"),
        target: required(options, "target"),
        merge_base_sha: contract_option(options, "merge-base-sha"),
        check_generation: contract_option(options, "check-generation"),
        edit_version: contract_option(options, "edit-version"),
      }
      ("\{base}/mrs/\{id}/\{action}", Some(ToJson::to_json(input)))
    }
    "approve-checks" =>
      (
        "\{base}/mrs/\{id}/\{action}",
        Some(
          ToJson::to_json(@v1.ApproveChecks::{
            sha: contract_option(options, "match-head-commit"),
            target: required(options, "target"),
            check_generation: contract_option(options, "check-generation"),
          }),
        ),
      )
    "close" | "reopen" | "draft" | "ready" =>
      (
        "\{base}/mrs/\{id}/\{action}",
        Some(
          ToJson::to_json(@v1.ChangeStatus::{
            edit_version: contract_option(options, "edit-version"),
          }),
        ),
      )
    _ => raise Invalid("unsupported command")
  }
  let result = request(server, token, path, body, allow_http~)
  let json = options.flags.get("json").unwrap_or(false)
  match action {
    "checks" => ignore((decode_response(result) : @v1.MergeChecksResponse))
    "inline-comment" =>
      ignore((decode_response(result) : @v1.DiscussionCreated))
    "reply" | "resolve-discussion" | "reopen-discussion" =>
      ignore((decode_response(result) : @v1.DiscussionChanged))
    "discussions" =>
      if option(options, "discussion") is Some(_) {
        ignore((decode_response(result) : @v1.DiscussionPage))
      } else {
        ignore((decode_response(result) : @v1.DiscussionList))
        print_json_items(result, json)
        return 0
      }
    "queue" => {
      let queue : @v1.MergeQueue = decode_response(result)
      if !json {
        for item in queue.items {
          println(
            "\{item.id.0}\t!\{item.number.0}\t\{item.state.to_string()}\t\{terminal_text(item.title)}\t\{terminal_text(item.candidate_sha)}",
          )
        }
        return 0
      }
    }
    "commits" => {
      let page : @v1.DiffResponse[@v1.PageResponse[@v1.CommitSummary]] = decode_response(
        result,
      )
      if !json {
        for item in page.content.items {
          println("\{item.sha.0.0}\t\{terminal_text(item.subject)}")
        }
        return 0
      }
    }
    "diff" => {
      if option(options, "format") != Some("structured") {
        let diff : @v1.DiffResponse[@v1.PatchContent] = decode_response(result)
        if !json {
          println(terminal_text(diff.content.patch, multiline=true))
        }
      } else if option(options, "file-id") is Some(_) {
        let diff : @v1.DiffResponse[@diff_protocol.FileDiff] = decode_response(
          result,
        )
        guard diff.content.error is Some(_) || diff.content.document is Some(_) else {
          raise InvalidResponse
        }
        if !json {
          render_file_diff(diff.content)
        }
      } else {
        let diff : @v1.DiffResponse[@diff_protocol.DiffManifest] = decode_response(
          result,
        )
        if !json {
          render_manifest(diff.content)
        }
      }
      if !json {
        return 0
      }
    }
    "view" => {
      let detail : @v1.MergeRequestDetail = decode_response(result)
      if !json {
        println(mr_line(detail.mr))
      }
    }
    "list" => {
      let page : @v1.PageResponse[@v1.MergeRequestResponse] = decode_response(
        result,
      )
      if !json {
        for mr in page.items {
          println(mr_line(mr))
        }
        return 0
      }
    }
    _ => {
      let mr : @v1.MergeRequestResponse = decode_response(result)
      if !json {
        println(mr_line(mr))
        return 0
      }
    }
  }
  println(result.stringify())
  0
}

///|
fn mr_line(mr : @v1.MergeRequestResponse) -> String {
  let status = match mr.status {
    Open => "open"
    Closed => "closed"
    Merged => "merged"
  }
  let summary = "\{mr.number.0}\t\{status}\t\{terminal_text(mr.title)}"
  match mr.merged_by {
    Some(Nullable(Some(actor))) if mr.status is Merged =>
      "\{summary}\tMerged by \{terminal_text(actor.display_name)} (ID \{actor.id.0})"
    _ => summary
  }
}
