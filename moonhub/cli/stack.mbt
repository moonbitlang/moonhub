///|
fn stack_command() -> @argparse.Command {
  let branch_name = @argparse.PositionArg(
    "branch",
    num_args=@argparse.ValueRange::single(),
    about="New local branch name stacked on the current branch.",
  )
  @argparse.Command(
    "stack",
    about="Manage stacked pull requests and local branch stacks.",
    arg_required_else_help=true,
    subcommand_required=true,
    subcommands=[
      @argparse.Command(
        "list",
        about=(
          #|Show the stacked pull request chain for a merge request or current branch.
          #|Example: moonhub stack list --mr 12
        ),
        options=[
          repo_option(),
          @argparse.OptionArg(
            "mr",
            about="Merge request number. Defaults to the open MR for the checked-out Git branch.",
          ),
        ],
      ),
      @argparse.Command(
        "create",
        about=(
          #|Create and switch to a new local branch stacked on the current branch.
          #|Example: moonhub stack create feat-part-2
        ),
        positionals=[branch_name],
        options=[
          @argparse.OptionArg(
            "from",
            about="Parent branch name. Defaults to the currently checked-out branch.",
          ),
        ],
      ),
      @argparse.Command(
        "restack",
        about=(
          #|Rebase local stacked branches onto their updated base using git rebase --update-refs.
          #|Example: moonhub stack restack --base main
        ),
        options=[
          repo_option(),
          @argparse.OptionArg(
            "base",
            about="Base branch to rebase the stack onto. Defaults to the bottom parent recorded in git config or main.",
          ),
        ],
        flags=[
          @argparse.FlagArg(
            "push",
            about="Push rebased stack branches to origin using --force-with-lease.",
          ),
        ],
      ),
      @argparse.Command(
        "submit",
        about=(
          #|Push local stack branches and create or retarget stacked pull requests bottom-to-top.
          #|Example: moonhub stack submit --draft
        ),
        options=[
          repo_option(),
          @argparse.OptionArg(
            "base",
            about="Base target branch for the bottom of the stack. Defaults to repository default branch.",
          ),
        ],
        flags=[
          @argparse.FlagArg(
            "draft",
            about="Create newly opened stack pull requests as drafts.",
          ),
        ],
      ),
      @argparse.Command(
        "sync",
        about=(
          #|Fetch origin, fast-forward the base branch, prune merged stack branches, and restack open layers.
          #|Example: moonhub stack sync --base main
        ),
        options=[
          repo_option(),
          @argparse.OptionArg(
            "base",
            about="Base branch to sync. Defaults to repository default branch.",
          ),
        ],
        flags=[
          @argparse.FlagArg(
            "push",
            about="Push restacked branches to origin using --force-with-lease after syncing.",
          ),
        ],
      ),
    ],
  )
}

///|
async fn git_try(args : Array[String], timeout~ : Int32 = 5000) -> String? {
  let (status, stdout, _) = @async.with_timeout(
    timeout,
    () => {
      @process.collect_output("git", args, extra_env={
        "GIT_TERMINAL_PROMPT": "0",
      })
    },
    error=Invalid("Git command timed out"),
  ) catch {
    err if @async.is_being_cancelled() => raise err
    _ => return None
  }
  if status == 0 {
    Some(stdout.text().trim_end(chars="\r\n").to_owned())
  } else {
    None
  }
}

///|
async fn local_stack_parent(branch : String) -> String? {
  match git_try(["config", "--get", "branch.\{branch}.moonhub-parent"]) {
    Some(parent) if !parent.trim().is_empty() => Some(parent.trim().to_owned())
    _ => None
  }
}

///|
async fn collect_local_stack(
  tip : String,
  explicit_base : String?,
) -> (String, Array[(String, String)]) {
  let reversed : Array[(String, String)] = []
  let seen : Set[String] = Set([tip])
  let mut cur = tip
  for _ in 0..<16 {
    if explicit_base == Some(cur) {
      break
    }
    match local_stack_parent(cur) {
      Some(parent) => {
        guard !seen.contains(parent) else {
          raise Invalid("circular local stack dependency detected at \{parent}")
        }
        reversed.push((cur, parent))
        seen.insert(parent)
        cur = parent
        if explicit_base == Some(parent) {
          break
        }
      }
      None => break
    }
  }
  reversed.rev_in_place()
  let base = match explicit_base {
    Some(b) => b
    None => if reversed.is_empty() { "main" } else { reversed[0].1 }
  }
  if reversed.is_empty() && tip != base {
    return (base, [(tip, base)])
  }
  (base, reversed)
}

///|
async fn run_stack_local(action : String, options : @argparse.Matches) -> Int32 {
  let json = options.flags.get("json").unwrap_or(false)
  match action {
    "create" => {
      let branch = required(options, "branch")
      guard !branch.is_empty() &&
        !branch.contains("..") &&
        !branch.has_prefix("-") else {
        raise Invalid("invalid branch name")
      }
      let parent = match option(options, "from") {
        Some(b) => b
        None =>
          local_git(
            ["symbolic-ref", "--quiet", "--short", "HEAD"],
            "must be on a checked-out Git branch or pass --from",
          )
      }
      guard branch != parent else {
        raise Invalid("new branch name must differ from parent branch")
      }
      ignore(
        local_git(
          ["checkout", "-b", branch, parent],
          "could not create stacked branch \{branch} from \{parent}",
        ),
      )
      ignore(
        local_git(
          ["config", "branch.\{branch}.moonhub-parent", parent],
          "could not save stack parent metadata in git config",
        ),
      )
      if json {
        let payload : Json = { "branch": branch, "parent": parent }
        println(payload.stringify())
      } else {
        println("Created stacked branch \{branch} on \{parent}.")
      }
      0
    }
    "restack" => {
      let tip = local_git(
        ["symbolic-ref", "--quiet", "--short", "HEAD"],
        "stack restack requires a checked-out Git branch",
      )
      let (base, chain) = collect_local_stack(tip, option(options, "base"))
      guard !chain.is_empty() else {
        raise Invalid(
          "current branch \{tip} matches base \{base}; nothing to restack",
        )
      }
      ignore(
        local_git(
          ["rebase", "--update-refs", base],
          "git rebase --update-refs \{base} failed; resolve conflicts and run git rebase --continue",
          timeout=60000,
        ),
      )
      if json {
        let payload : Json = {
          "base": base,
          "branches": chain.map(pair => Json::string(pair.0)),
        }
        println(payload.stringify())
      } else {
        println(
          "Restacked \{chain.length()} branch(es) onto \{base}: " +
          chain.map(pair => pair.0).join(" -> "),
        )
      }
      0
    }
    _ => raise Invalid("unsupported local stack action")
  }
}

///|
async fn push_stack_branches(
  repo : String,
  base_api : String,
  branches : Array[String],
  server : String,
  token : String,
  allow_http~ : Bool,
) -> Unit {
  let details : @v1.RepositoryResponse = decode_response(
    request(server, token, base_api, None, allow_http~),
  )
  require_matching_git_origin(repo, server, details, push=true)
  for branch in branches {
    let reference = "refs/heads/" + branch
    ignore(
      local_git(
        [
          "push",
          "--force-with-lease",
          "--no-follow-tags",
          "--recurse-submodules=no",
          "origin",
          reference + ":" + reference,
        ],
        "git push --force-with-lease failed for \{branch}",
        timeout=60000,
      ),
    )
  }
}

///|
async fn run_stack(
  action : String,
  repo : String,
  options : @argparse.Matches,
  server : String,
  token : String,
  allow_http~ : Bool,
) -> Int32 {
  let base_api = "/repos/" + repo
  let json = options.flags.get("json").unwrap_or(false)
  match action {
    "list" => {
      let number = match option(options, "mr") {
        Some(n) => {
          guard !n.is_empty() &&
            !n.has_prefix("0") &&
            n.iter().all(c => c.is_ascii_digit()) else {
            raise Invalid("--mr must be a positive integer")
          }
          n
        }
        None => {
          let branch = local_git(
            ["symbolic-ref", "--quiet", "--short", "HEAD"],
            "pass --mr NUMBER or run inside a checked-out Git branch",
          )
          let page : @v1.PageResponse[@v1.MergeRequestResponse] = decode_response(
            request(
              server,
              token,
              base_api + "/mrs?status=open",
              None,
              allow_http~,
            ),
          )
          match
            page.items.iter().find_first(mr => mr.head.reference == branch) {
            Some(mr) => mr.number.0.to_string()
            None =>
              raise Invalid(
                "no open merge request found for branch \{branch}; pass --mr NUMBER",
              )
          }
        }
      }
      let result = request(
        server,
        token,
        base_api + "/mrs/" + number + "/stack",
        None,
        allow_http~,
      )
      if json {
        println(result.stringify())
        return 0
      }
      let stack : @v1.MergeStackResponse = decode_response(result)
      println(
        "Stack onto \{terminal_text(stack.base_branch)} (\{stack.items.length()} PRs):",
      )
      if stack.has_cycle {
        println("  warning: circular branch dependency detected")
      }
      if stack.has_fork {
        println("  warning: branch fork detected")
      }
      if stack.truncated {
        println("  warning: stack truncated at maximum depth")
      }
      for i, item in stack.items {
        let marker = if item.current { "*" } else { " " }
        let draft = if item.draft { " [draft]" } else { "" }
        let queue = if item.in_queue { " [queued]" } else { "" }
        let checks = if item.checks.is_empty() {
          ""
        } else {
          " ci:\{item.checks}"
        }
        println(
          "\{marker} \{i + 1}/\{stack.items.length()} !\{item.number.0} \{terminal_text(item.title)} (\{terminal_text(item.source_branch)} -> \{terminal_text(item.target_branch)}) approvals:\{item.approvals.0}\{checks}\{draft}\{queue}",
        )
      }
      0
    }
    "restack" => {
      let tip = local_git(
        ["symbolic-ref", "--quiet", "--short", "HEAD"],
        "stack restack requires a checked-out Git branch",
      )
      let (base, chain) = collect_local_stack(tip, option(options, "base"))
      guard !chain.is_empty() else {
        raise Invalid(
          "current branch \{tip} matches base \{base}; nothing to restack",
        )
      }
      ignore(
        local_git(
          ["rebase", "--update-refs", base],
          "git rebase --update-refs \{base} failed; resolve conflicts and run git rebase --continue",
          timeout=60000,
        ),
      )
      let branches = chain.map(pair => pair.0)
      if options.flags.get("push").unwrap_or(false) {
        push_stack_branches(
          repo,
          base_api,
          branches,
          server,
          token,
          allow_http~,
        )
      }
      if json {
        let payload : Json = {
          "base": base,
          "branches": branches.map(Json::string),
          "pushed": options.flags.get("push").unwrap_or(false),
        }
        println(payload.stringify())
      } else {
        println(
          "Restacked \{branches.length()} branch(es) onto \{base}: " +
          branches.join(" -> "),
        )
      }
      0
    }
    "submit" => {
      let tip = local_git(
        ["symbolic-ref", "--quiet", "--short", "HEAD"],
        "stack submit requires a checked-out Git branch",
      )
      let details : @v1.RepositoryResponse = decode_response(
        request(server, token, base_api, None, allow_http~),
      )
      let default_base = match option(options, "base") {
        Some(b) => b
        None =>
          match details.default_branch.0 {
            Some(b) => b
            None =>
              raise Invalid("repository has no default branch; pass --base")
          }
      }
      let (_, chain) = collect_local_stack(tip, Some(default_base))
      guard !chain.is_empty() else {
        raise Invalid(
          "current branch \{tip} matches base \{default_base}; nothing to submit",
        )
      }
      push_stack_branches(
        repo,
        base_api,
        chain.map(pair => pair.0),
        server,
        token,
        allow_http~,
      )
      let open_page : @v1.PageResponse[@v1.MergeRequestResponse] = decode_response(
        request(server, token, base_api + "/mrs?status=open", None, allow_http~),
      )
      let existing : Map[String, @v1.MergeRequestResponse] = Map([])
      for mr in open_page.items {
        existing[mr.head.reference] = mr
      }
      let draft = options.flags.get("draft").unwrap_or(false)
      let submitted : Array[@v1.MergeRequestResponse] = []
      for pair in chain {
        let (branch, target) = pair
        match existing.get(branch) {
          Some(mr) =>
            if mr.base.reference != target {
              let updated : @v1.MergeRequestResponse = decode_response(
                request(
                  server,
                  token,
                  base_api + "/mrs/" + mr.number.0.to_string() + "/edit",
                  Some(
                    ToJson::to_json(@v1.MergeRequestEdit::{
                      edit_version: mr.edit_version,
                      title: None,
                      description: None,
                      target: Some(target),
                      assignee: None,
                    }),
                  ),
                  allow_http~,
                ),
              )
              submitted.push(updated)
            } else {
              submitted.push(mr)
            }
          None => {
            let subject = git_try(["log", "-1", "--pretty=%s", branch]).unwrap_or(
              branch,
            )
            let title = if subject.trim().is_empty() {
              branch
            } else {
              subject.trim().to_owned()
            }
            let created : @v1.MergeRequestResponse = decode_response(
              request(
                server,
                token,
                base_api + "/mrs",
                Some(
                  ToJson::to_json(@v1.CreateMergeRequest::{
                    title,
                    description: Some(""),
                    source: branch,
                    target,
                    draft: Some(draft),
                    issue: None,
                    assignee: None,
                  }),
                ),
                allow_http~,
              ),
            )
            submitted.push(created)
          }
        }
      }
      if json {
        let payload : Json = { "items": submitted.map(ToJson::to_json) }
        println(payload.stringify())
      } else {
        for mr in submitted {
          println(
            "!\{mr.number.0} \{terminal_text(mr.title)} (\{terminal_text(mr.head.reference)} -> \{terminal_text(mr.base.reference)})",
          )
        }
      }
      0
    }
    "sync" => {
      let tip = local_git(
        ["symbolic-ref", "--quiet", "--short", "HEAD"],
        "stack sync requires a checked-out Git branch",
      )
      let details : @v1.RepositoryResponse = decode_response(
        request(server, token, base_api, None, allow_http~),
      )
      require_matching_git_origin(repo, server, details, push=false)
      let base = match option(options, "base") {
        Some(b) => b
        None =>
          match details.default_branch.0 {
            Some(b) => b
            None =>
              raise Invalid("repository has no default branch; pass --base")
          }
      }
      ignore(
        local_git(
          ["fetch", "origin", base],
          "git fetch origin \{base} failed",
          timeout=60000,
        ),
      )
      if tip != base {
        ignore(
          local_git(
            ["fetch", "origin", "\{base}:\{base}"],
            "could not fast-forward local \{base} from origin/\{base}",
            timeout=60000,
          ),
        )
      } else {
        ignore(
          local_git(
            ["merge", "--ff-only", "origin/\{base}"],
            "could not fast-forward \{base} to origin/\{base}",
            timeout=30000,
          ),
        )
      }
      let (_, chain) = collect_local_stack(tip, Some(base))
      let merged_page : @v1.PageResponse[@v1.MergeRequestResponse] = decode_response(
        request(
          server,
          token,
          base_api + "/mrs?status=merged",
          None,
          allow_http~,
        ),
      )
      let merged_branches : Set[String] = Set([])
      for mr in merged_page.items {
        merged_branches.insert(mr.head.reference)
      }
      let pruned : Array[String] = []
      let remaining : Array[String] = []
      for pair in chain {
        let (branch, _) = pair
        if merged_branches.contains(branch) {
          if branch != tip {
            ignore(git_try(["branch", "-d", branch]))
            pruned.push(branch)
          }
        } else {
          remaining.push(branch)
        }
      }
      // Re-parent the bottom remaining branch to base if its parent was merged.
      if !remaining.is_empty() {
        let bottom = remaining[0]
        if local_stack_parent(bottom) is Some(parent) &&
          merged_branches.contains(parent) {
          ignore(
            local_git(
              ["config", "branch.\{bottom}.moonhub-parent", base],
              "could not update parent config for \{bottom}",
            ),
          )
        }
        ignore(
          local_git(
            ["rebase", "--update-refs", base],
            "git rebase --update-refs \{base} failed; resolve conflicts manually",
            timeout=60000,
          ),
        )
        if options.flags.get("push").unwrap_or(false) {
          push_stack_branches(
            repo,
            base_api,
            remaining,
            server,
            token,
            allow_http~,
          )
        }
      }
      if json {
        let payload : Json = {
          "base": base,
          "pruned": pruned.map(Json::string),
          "restacked": remaining.map(Json::string),
        }
        println(payload.stringify())
      } else {
        println(
          "Synced \{base}; pruned \{pruned.length()} merged branch(es); restacked \{remaining.length()} branch(es).",
        )
      }
      0
    }
    _ => raise Invalid("unsupported stack action")
  }
}
