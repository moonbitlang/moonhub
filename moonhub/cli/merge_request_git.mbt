///|
async fn local_git(
  args : Array[String],
  failure : String,
  timeout~ : Int32 = 5000,
) -> String {
  let (status, stdout, _) = @async.with_timeout(
    timeout,
    () => {
      @process.collect_output("git", args, extra_env={
        "GIT_TERMINAL_PROMPT": "0",
      })
    },
    error=Invalid(failure),
  ) catch {
    err if @async.is_being_cancelled() => raise err
    _ => raise Invalid(failure)
  }
  guard status == 0 else { raise Invalid(failure) }
  stdout.text().trim_end(chars="\r\n").to_owned()
}

///|
async fn require_matching_git_origin(
  repo : String,
  server : String,
  details : Json,
  push~ : Bool,
) -> Unit {
  let args = if push {
    ["remote", "get-url", "--all", "--push", "origin"]
  } else {
    ["remote", "get-url", "--all", "origin"]
  }
  let message = "Git origin must point to the selected MoonHub repository"
  let remote_url = local_git(args, message)
  guard !remote_url.contains("\n") else { raise Invalid(message) }
  if details is { "clone_url": String(ssh_url), .. } &&
    ssh_url.has_prefix("ssh://git@") &&
    remote_url == ssh_url {
    return
  }
  guard remote_repo(remote_url, server) is Some(remote) && remote.path() == repo else {
    raise Invalid(message)
  }
  if remote_url.has_prefix("http://") || remote_url.has_prefix("https://") {
    guard remote_url.has_prefix(server + "/") else {
      raise Invalid("HTTP Git origin must match the configured MoonHub origin")
    }
  }
}

///|
async fn create_cli_merge_request(
  repo : String,
  base : String,
  matches : @argparse.Matches,
  options : @argparse.Matches,
  server : String,
  token : String,
  allow_http~ : Bool,
) -> Unit {
  let direct = option(options, "body")
  guard !(direct is Some(_) && option(matches, "body-file") is Some(_)) else {
    raise Invalid("choose --body or --body-file")
  }
  let description = match direct {
    Some(text) => text
    None => read_body(matches)
  }
  let source = match option(matches, "source") {
    Some(branch) => branch
    None =>
      local_git(
        ["symbolic-ref", "--quiet", "--short", "HEAD"],
        "--source is required outside a checked-out Git branch",
      )
  }
  let explicit_target = option(matches, "target")
  let push = options.flags.get("push").unwrap_or(false)
  let details = if push || explicit_target is None {
    request(server, token, base, None, allow_http~)
  } else {
    Json::null()
  }
  let target = match explicit_target {
    Some(branch) => branch
    None => {
      guard details is { "default_branch": String(branch), .. } else {
        raise Invalid("repository has no default branch; pass --target")
      }
      branch
    }
  }
  guard source != target else {
    raise Invalid("source and target branches must differ")
  }
  if push {
    require_matching_git_origin(repo, server, details, push=true)
    let current = local_git(
      ["symbolic-ref", "--quiet", "--short", "HEAD"],
      "--push requires a checked-out source branch",
    )
    guard current == source else {
      raise Invalid("--push requires the source branch to be checked out")
    }
    let reference = "refs/heads/" + source
    ignore(
      local_git(
        [
          "push",
          "--no-follow-tags",
          "--recurse-submodules=no",
          "origin",
          reference + ":" + reference,
        ],
        "Git push failed; check Git credentials and the remote branch",
        timeout=60000,
      ),
    )
  }
  let result = request(
    server,
    token,
    base + "/mrs",
    Some({
      "title": required(matches, "title"),
      "description": description,
      "source": source,
      "target": target,
      "draft": matches.flags.get("draft").unwrap_or(false).to_string(),
    }),
    allow_http~,
  )
  guard result is Object(fields) && fields.get("number") is Some(String(number)) else {
    raise InvalidResponse
  }
  let id = decimal(number) catch { _ => raise InvalidResponse }
  let url = server + "/" + repo + "/merge-requests/" + id
  fields["url"] = Json(url)
  if matches.flags.get("json").unwrap_or(false) {
    println(result.stringify())
  } else {
    render(result)
    println(url)
  }
}

///|
async fn checkout_merge_request(
  repo : String,
  base : String,
  matches : @argparse.Matches,
  options : @argparse.Matches,
  server : String,
  token : String,
  allow_http~ : Bool,
) -> Unit {
  let number = decimal(required(options, "number"))
  let branch = option(matches, "branch").unwrap_or("mr-" + number)
  guard !branch.has_prefix("-") else { raise Invalid("invalid local branch") }
  ignore(
    local_git(
      ["check-ref-format", "refs/heads/" + branch],
      "invalid local branch",
    ),
  )
  let changes = local_git(
    ["status", "--porcelain", "--ignore-submodules=none"],
    "could not inspect the working tree",
  )
  guard changes.is_empty() else {
    raise Invalid("commit or stash local changes before checking out an MR")
  }
  let result = request(
    server,
    token,
    base + "/mrs/" + number,
    None,
    allow_http~,
  )
  if result is { "source_sha": Null, .. } {
    raise Invalid("this MR has no recorded comparison to check out")
  }
  guard result
    is { "mr": { "source": String(source), .. }, "source_sha": String(sha), .. } &&
    (sha.length() == 40 || sha.length() == 64) &&
    sha.iter().all(ch => ch.is_ascii_digit() || (ch >= 'a' && ch <= 'f')) else {
    raise InvalidResponse
  }
  let reference = "refs/heads/" + source
  ignore(local_git(["check-ref-format", reference], "invalid MR source branch"))
  let details = request(server, token, base, None, allow_http~)
  require_matching_git_origin(repo, server, details, push=false)
  ignore(
    local_git(
      [
        "fetch", "--no-tags", "--no-recurse-submodules", "--refmap=", "origin", reference,
      ],
      "could not fetch the MR source branch from origin",
      timeout=60000,
    ),
  )
  let fetched = local_git(
    ["rev-parse", "--verify", "FETCH_HEAD^{commit}"],
    "could not read the fetched MR source commit",
  )
  guard fetched == sha else {
    raise Invalid(
      "the source branch differs from the recorded MR revision; check the MR again",
    )
  }
  ignore(
    local_git(
      [
        "switch", "--no-overwrite-ignore", "--no-recurse-submodules", "--create",
        branch, sha,
      ],
      "could not create the checkout branch; check for an existing branch or conflicting files",
    ),
  )
  if matches.flags.get("json").unwrap_or(false) {
    println(
      ({ "number": number, "branch": branch, "sha": sha } : Json).stringify(),
    )
  } else {
    println("Checked out MR #\{number} on \{terminal_text(branch)}.")
  }
}
