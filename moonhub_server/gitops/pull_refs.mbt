///|
pub type PullRefs = @model.PullRefs

///|
fn pull_ref_names(number : Int64) -> Array[String] {
  [
    "refs/pull/\{number}/head",
    "refs/pull/\{number}/merge",
    "refs/moonhub/current/\{number}/target",
    "refs/moonhub/current/\{number}/tree",
  ]
}

///|
fn pull_values(refs : PullRefs) -> Array[String] {
  [refs.head, refs.merge, refs.target, refs.tree]
}

///|
async fn read_publication_refs(
  dir : String,
  names : Array[String],
) -> Map[String, String] {
  let output = merge_git(
    dir,
    [
      "for-each-ref", "--format=%(refname) %(objectname) %(symref)", "--", ..names,
    ],
  )
  let refs = Map([])
  for line in split_lines(output) {
    let fields = line.trim_end().split(" ").map(s => s.to_owned()).collect()
    guard fields.length() == 2 &&
      names.contains(fields[0]) &&
      valid_commit_sha(fields[1]) else {
      raise Failure(message="unexpected pull request ref: \{line}")
    }
    refs[fields[0]] = fields[1]
  }
  refs
}

///|
pub async fn read_pull_refs(dir : String, number : Int64) -> PullRefs {
  let names = pull_ref_names(number)
  let refs = read_publication_refs(dir, names)
  {
    head: refs.get(names[0]).unwrap_or(""),
    merge: refs.get(names[1]).unwrap_or(""),
    target: refs.get(names[2]).unwrap_or(""),
    tree: refs.get(names[3]).unwrap_or(""),
  }
}

///|
// An empty value represents an absent ref, including in the CAS precondition.
fn change_pull_ref(
  commands : StringBuilder,
  name : String,
  old : String,
  next : String,
) -> Unit raise {
  guard (old.is_empty() || valid_commit_sha(old)) &&
    (next.is_empty() || valid_commit_sha(next)) else {
    raise Failure(message="invalid pull request object")
  }
  if old == next {
    commands.write_string(
      if old.is_empty() {
        "verify \{name}\n"
      } else {
        "verify \{name} \{old}\n"
      },
    )
  } else if old.is_empty() {
    commands.write_string("create \{name} \{next}\n")
  } else if next.is_empty() {
    commands.write_string("delete \{name} \{old}\n")
  } else {
    commands.write_string("update \{name} \{next} \{old}\n")
  }
}

///|
pub async fn fetch_fork_branch(
  target_git_dir : String,
  fork_git_dir : String,
  source_branch : String,
) -> String {
  let expected_sha = branch_sha(fork_git_dir, source_branch)
  ignore(
    merge_git(target_git_dir, [
      "fetch",
      "--no-tags",
      fork_git_dir,
      "refs/heads/\{source_branch}",
    ]),
  )
  let fetched = merge_git(target_git_dir, [
    "rev-parse", "--verify", "FETCH_HEAD^{commit}",
  ])
  let sha = fetched.trim().to_owned()
  guard sha == expected_sha && valid_commit_sha(sha) else {
    raise Failure(message="fetched fork commit did not match fork branch head")
  }
  sha
}

///|
// Publish the four movable refs and protect the previous objects in one Git
// transaction. Archive pins are shared and only the archive audit removes them.
pub async fn publish_pull_comparison(
  git_dir : String,
  number : Int64,
  source : String,
  revision : Revision?,
  operation : Int64,
  before : PullRefs,
  after : PullRefs,
  retain_range~ : Bool,
  verify_source_head~ : Bool = true,
) -> Unit {
  let commands = StringBuilder()
  commands.write_string("start\n")
  if revision is Some(r) {
    guard valid_commit_sha(r.source_sha) &&
      valid_commit_sha(r.target_sha) &&
      valid_commit_sha(r.base_sha) &&
      after.head == r.source_sha &&
      after.target == r.target_sha &&
      after.tree == r.merge_tree else {
      raise Failure(message="invalid comparison object")
    }
    if verify_source_head {
      commands.write_string(
        "verify refs/heads/\{source} \{r.source_sha}\nverify refs/heads/\{r.target_branch} \{r.target_sha}\n",
      )
    } else {
      commands.write_string(
        "verify refs/heads/\{r.target_branch} \{r.target_sha}\n",
      )
    }
    if retain_range {
      append_archive_pins(git_dir, commands, [
        r.source_sha,
        r.target_sha,
        r.base_sha,
        r.merge_tree,
      ])
    }
  }
  let old = pull_values(before)
  let next = pull_values(after)
  for i, name in pull_ref_names(number) {
    change_pull_ref(commands, name, old[i], next[i])
    if !old[i].is_empty() && old[i] != next[i] {
      commands.write_string(
        "create refs/moonhub/recovery/\{operation}/\{i} \{old[i]}\n",
      )
    }
  }
  commands.write_string("prepare\ncommit\n")
  ignore(
    merge_git(
      git_dir,
      ["update-ref", "--no-deref", "--stdin"],
      input=commands.to_string(),
    ),
  )
}

///|
// A retry may observe either side of the Git transaction or an already
// completed cleanup. Refuse to replace any unrelated value, including pins.
pub async fn recover_pull_comparison(
  dir : String,
  number : Int64,
  operation : Int64,
  before : PullRefs,
  after : PullRefs,
  committed : Bool,
) -> Unit {
  let names = pull_ref_names(number)
  let pins = names.mapi((i, _) => "refs/moonhub/recovery/\{operation}/\{i}")
  let refs = read_publication_refs(dir, [..names, ..pins])
  let old = pull_values(before)
  let next = pull_values(after)
  let commands = StringBuilder()
  commands.write_string("start\n")
  for i, name in names {
    let actual = refs.get(name).unwrap_or("")
    guard actual == old[i] || actual == next[i] else {
      raise Failure(
        message="pull request recovery stopped at changed ref \{name}",
      )
    }
    change_pull_ref(
      commands,
      name,
      actual,
      if committed {
        next[i]
      } else {
        old[i]
      },
    )
    if refs.get(pins[i]) is Some(sha) {
      guard sha == old[i] && old[i] != next[i] else {
        raise Failure(message="unexpected pull request recovery pin")
      }
      change_pull_ref(commands, pins[i], sha, "")
    }
  }
  commands.write_string("prepare\ncommit\n")
  ignore(
    merge_git(
      dir,
      ["update-ref", "--no-deref", "--stdin"],
      input=commands.to_string(),
    ),
  )
}

///|
// The caller holds the write lock. Validate every consumer before the first
// mutation. Only canonical, self-named archive refs may be removed.
pub async fn reconcile_pull_archive(
  git_dir : String,
  objects : Map[String, String],
  apply~ : Bool,
) -> (Int32, Int32) {
  let names = objects.keys().collect()
  for sha in names {
    guard valid_commit_sha(sha) else {
      raise Failure(message="invalid PR archive SHA: \{sha}")
    }
  }
  if !names.is_empty() {
    let (code, output) = merge_git_command(
      git_dir,
      ["cat-file", "--batch-check=%(objectname) %(objecttype)"],
      input=names.join("\n") + "\n",
      limit=67108864,
    )
    let lines = split_lines(output)
    guard code == 0 && lines.length() == names.length() else {
      raise Failure(message="cannot verify PR archive objects")
    }
    for i, sha in names {
      guard lines[i] == sha + " " + objects[sha] else {
        raise Failure(message="missing or mistyped PR archive object: \{sha}")
      }
    }
  }
  let prefix = "refs/moonhub/archive/"
  let (code, output) = merge_git_command(
    git_dir,
    ["for-each-ref", "--format=%(refname) %(objectname) %(symref)", prefix],
    limit=67108864,
  )
  guard code == 0 else { raise Failure(message="cannot list PR archive refs") }
  let commands = StringBuilder()
  commands.write_string("start\n")
  let found : Map[String, Bool] = Map([])
  let mut removed = 0
  let mut added = 0
  for line in split_lines(output) {
    let fields = line.split(" ").map(s => s.to_owned()).collect()
    guard fields.length() == 3 &&
      fields[2].is_empty() &&
      valid_commit_sha(fields[1]) &&
      fields[0] == prefix + fields[1] else {
      raise Failure(message="unexpected PR archive ref: \{line}")
    }
    let sha = fields[1]
    found[sha] = true
    if objects.contains(sha) {
      commands.write_string("verify \{prefix}\{sha} \{sha}\n")
    } else {
      commands.write_string("delete \{prefix}\{sha} \{sha}\n")
      removed += 1
    }
  }
  for sha in names {
    if !found.contains(sha) {
      commands.write_string("create \{prefix}\{sha} \{sha}\n")
      added += 1
    }
  }
  if apply && (added > 0 || removed > 0) {
    commands.write_string("prepare\ncommit\n")
    ignore(
      merge_git(
        git_dir,
        ["update-ref", "--no-deref", "--stdin"],
        input=commands.to_string(),
      ),
    )
  }
  (added, removed)
}

///|
async fn append_archive_pins(
  git_dir : String,
  commands : StringBuilder,
  shas : Array[String],
) -> Unit {
  let objects : Map[String, String] = Map([])
  for sha in shas {
    if sha.is_empty() {
      continue
    }
    guard valid_commit_sha(sha) else {
      raise Failure(message="invalid comparison object")
    }
    objects["refs/moonhub/archive/\{sha}"] = sha
  }
  let pins = if objects.is_empty() {
    ""
  } else {
    merge_git(
      git_dir,
      [
        "for-each-ref",
        "--format=%(refname) %(objectname) %(symref)",
        "--",
        ..objects.keys().collect(),
      ],
    )
  }
  for line in split_lines(pins) {
    let fields = line.trim_end().split(" ").map(s => s.to_owned()).collect()
    guard fields.length() == 2 && objects.get(fields[0]) == Some(fields[1]) else {
      raise Failure(message="unexpected pull request archive ref")
    }
    objects.remove(fields[0])
    commands.write_string("verify \{fields[0]} \{fields[1]}\n")
  }
  for name, sha in objects {
    commands.write_string("create \{name} \{sha}\n")
  }
}

///|
// A check remains a historical consumer even if the workflow never starts.
// A target-only advance can leave the live target as its only pin. Verify
// the comparison when retaining inputs, then the candidate at binding time.
pub async fn archive_check(
  git_dir : String,
  number : Int64,
  revision : Revision,
  candidate? : String,
) -> Unit {
  let commands = StringBuilder()
  commands.write_string(
    "start\nverify refs/pull/\{number}/head \{revision.source_sha}\nverify refs/moonhub/current/\{number}/target \{revision.target_sha}\n",
  )
  if candidate is Some(sha) {
    guard valid_commit_sha(sha) else {
      raise Failure(message="invalid test merge")
    }
    commands.write_string("verify refs/pull/\{number}/merge \{sha}\n")
    append_archive_pins(git_dir, commands, [sha])
  } else {
    append_archive_pins(git_dir, commands, [
      revision.source_sha,
      revision.target_sha,
      revision.base_sha,
    ])
  }
  commands.write_string("prepare\ncommit\n")
  ignore(
    merge_git(
      git_dir,
      ["update-ref", "--no-deref", "--stdin"],
      input=commands.to_string(),
    ),
  )
}

///|
// This label is best effort. Only a definitive non-ancestor result can
// establish a force push. A slow or incomplete graph must not lose a receipt.
pub async fn confirm_force_push(
  git_dir : String,
  before : String,
  after : String,
) -> Bool {
  guard valid_commit_sha(before) && valid_commit_sha(after) else {
    return false
  }
  let result = @async.with_timeout_opt(250, () => {
    let (code, _) = merge_git_command(git_dir, [
      "merge-base", "--is-ancestor", before, after,
    ])
    code == 1
  }) catch {
    err if @async.is_being_cancelled() => raise err
    _ => None
  }
  result == Some(true)
}
