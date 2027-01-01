///|
priv struct CreatedMergeRequest {
  mr : @v1.MergeRequestResponse
  url : String
}

///|
impl ToJson for CreatedMergeRequest with fn to_json(self) {
  guard ToJson::to_json(self.mr) is Object(fields) else {
    abort("expected merge request object")
  }
  fields["url"] = Json(self.url)
  Json::object(fields)
}

///|
#derive(ToJson)
priv struct CheckoutResult {
  number : String
  branch : String
  sha : String
}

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
  details : @v1.RepositoryResponse,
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
  if details.clone_url.0 is Some(ssh_url) &&
    ssh_url.has_prefix("ssh://git@") &&
    remote_url == ssh_url {
    return
  }
  if details.https_clone_url is Some(https_url) &&
    (remote_url == https_url || remote_url + ".git" == https_url) {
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
fn parse_push_protocol(value : String?) -> String? raise CliError {
  match value {
    None => None
    Some("https") => Some("https")
    Some("ssh") => Some("ssh")
    Some(other) =>
      raise Invalid("--protocol must be https or ssh, got '\{other}'")
  }
}

///|
async fn create_cli_merge_request(
  repo : String,
  base : String,
  options : @argparse.Matches,
  server : String,
  token : String,
  allow_http~ : Bool,
) -> Unit {
  let description = match option(options, "body") {
    Some(text) => text
    None => read_body(options)
  }
  let source = match option(options, "source") {
    Some(branch) => branch
    None =>
      local_git(
        ["symbolic-ref", "--quiet", "--short", "HEAD"],
        "--source is required outside a checked-out Git branch",
      )
  }
  let explicit_target = option(options, "target")
  let push = options.flags.get("push").unwrap_or(false)
  let protocol = parse_push_protocol(option(options, "protocol"))
  if protocol is Some(_) && !push {
    raise Invalid("--protocol can only be used with --push")
  }
  let details = if push || explicit_target is None {
    Some(
      (
        decode_response(request(server, token, base, None, allow_http~)) :
        @v1.RepositoryResponse),
    )
  } else {
    None
  }
  let target = match explicit_target {
    Some(branch) => branch
    None => {
      guard details is Some(info) && info.default_branch.0 is Some(branch) else {
        raise Invalid("repository has no default branch; pass --target")
      }
      branch
    }
  }
  guard source != target else {
    raise Invalid("source and target branches must differ")
  }
  if push && details is Some(details) {
    let current = local_git(
      ["symbolic-ref", "--quiet", "--short", "HEAD"],
      "--push requires a checked-out source branch",
    )
    guard current == source else {
      raise Invalid("--push requires the source branch to be checked out")
    }
    let remote_target = match protocol {
      Some("https") =>
        match details.https_clone_url {
          Some(url) => url
          None => "\{server}/\{repo}.git"
        }
      Some("ssh") =>
        match details.clone_url.0 {
          Some(url) => url
          None =>
            raise Invalid(
              "SSH clone URL is unavailable on this server; pass --protocol https or configure SSH",
            )
        }
      _ => {
        require_matching_git_origin(repo, server, details, push=true)
        "origin"
      }
    }
    let reference = "refs/heads/" + source
    ignore(
      local_git(
        [
          "push",
          "--no-follow-tags",
          "--recurse-submodules=no",
          remote_target,
          reference + ":" + reference,
        ],
        "Git push failed; check Git credentials (run `moonhub auth setup-git` for HTTPS) and the remote branch",
        timeout=60000,
      ),
    )
  }
  let assignment : @v1.Nullable[@v1.UserId]? = option(options, "assignee").map(id => {
    if id == "0" {
      Nullable(None)
    } else {
      Nullable(Some(contract_option(options, "assignee")))
    }
  })
  let result = request(
    server,
    token,
    base + "/mrs",
    Some(
      ToJson::to_json(@v1.CreateMergeRequest::{
        title: required(options, "title"),
        description: Some(description),
        source,
        target,
        draft: options.flags.get("draft"),
        issue: None,
        assignee: assignment,
      }),
    ),
    allow_http~,
  )
  let mr : @v1.MergeRequestResponse = decode_response(result)
  let id = mr.number.0.to_string()
  let url = server + "/" + repo + "/merge-requests/" + id
  if options.flags.get("json").unwrap_or(false) {
    println(ToJson::to_json(CreatedMergeRequest::{ mr, url, }).stringify())
  } else {
    println(mr_line(mr))
    println(url)
  }
}

///|
async fn checkout_merge_request(
  repo : String,
  base : String,
  options : @argparse.Matches,
  server : String,
  token : String,
  allow_http~ : Bool,
) -> Unit {
  let number = decimal(required(options, "number"))
  let branch = option(options, "branch").unwrap_or("mr-" + number)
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
  let detail : @v1.MergeRequestDetail = decode_response(result)
  guard detail.mr.head.sha.0 is Some(commit) else {
    raise Invalid("this MR has no recorded comparison to check out")
  }
  let sha = commit.0.0
  guard (sha.length() == 40 || sha.length() == 64) &&
    sha.iter().all(ch => ch.is_ascii_digit() || (ch >= 'a' && ch <= 'f')) else {
    raise InvalidResponse
  }
  let reference = "refs/pull/" + number + "/head"
  ignore(local_git(["check-ref-format", reference], "invalid MR source branch"))
  let details = decode_response(request(server, token, base, None, allow_http~))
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
  if options.flags.get("json").unwrap_or(false) {
    println(
      ToJson::to_json(CheckoutResult::{ number, branch, sha, }).stringify(),
    )
  } else {
    println("Checked out MR #\{number} on \{terminal_text(branch)}.")
  }
}
