///|
// for-each-ref silently skips dangling symbolic refs. Account for every
// loose file as well, including when an import resumes after publication.
async fn check_loose_import_refs(
  dir : String,
  known : Map[String, String],
) -> Unit {
  let pending = @fs.readdir(dir + "/refs")
    .filter(s => s == "pull" || s == "moonhub")
    .map(s => "refs/" + s)
  while pending.pop() is Some(name) {
    let path = "\{dir}/\{name}"
    match @fs.kind(path, follow_symlink=false) {
      Directory =>
        for child in @fs.readdir(path) {
          pending.push("\{name}/\{child}")
        }
      Regular if known.contains(name) => ()
      _ => raise Failure(message="invalid or symbolic imported ref: \{name}")
    }
  }
}

///|
// The caller owns private staging or holds the repository write lock.
// Already archived names are terminal, even on retry after a DB failure.
pub async fn prepare_import_refs(dir : String, archive~ : Bool) -> Unit {
  let (code, output) = merge_git_command(
    dir,
    [
      "--no-replace-objects", "for-each-ref", "--format=%(refname) %(objectname) %(objecttype) %(symref)",
      "refs/pull", "refs/moonhub",
    ],
    strict_utf8=true,
    limit=67108864,
  )
  guard code == 0 else {
    raise Failure(message="cannot validate imported refs: \{output}")
  }
  let refs : Map[String, String] = Map([])
  for line in split_lines(output) {
    let fields = line.split(" ").map(s => s.to_owned()).collect()
    guard fields.length() == 4 &&
      fields[3].is_empty() &&
      valid_commit_sha(fields[1]) &&
      ["commit", "tree", "blob", "tag"].contains(fields[2]) &&
      (
        fields[0].has_prefix("refs/pull/") ||
        fields[0].has_prefix("refs/moonhub/")
      ) else {
      raise Failure(message="invalid or symbolic imported ref: \{line}")
    }
    refs[fields[0]] = fields[1]
  }
  check_loose_import_refs(dir, refs)
  let commands = StringBuilder()
  commands.write_string("start\n")
  let mut changed = false
  for name, sha in refs {
    if name.has_prefix("refs/moonhub/imported/pull/") ||
      name.has_prefix("refs/moonhub/imported/moonhub/") {
      commands.write_string("verify \{name} \{sha}\n")
      continue
    }
    guard archive else {
      raise Failure(
        message="reserved ref \{name}; retry with --import --archive-imported-refs",
      )
    }
    let target = "refs/moonhub/imported/" + name[5:].to_owned()
    guard !refs.contains(target) &&
      name != "refs/moonhub/imported" &&
      !name.has_prefix("refs/moonhub/imported/") else {
      raise Failure(message="import archive conflict: \{name}")
    }
    commands.write_string("delete \{name} \{sha}\ncreate \{target} \{sha}\n")
    changed = true
  }
  if changed {
    commands.write_string("prepare\ncommit\n")
    ignore(
      merge_git(
        dir,
        ["update-ref", "--no-deref", "--stdin"],
        input=commands.to_string(),
      ),
    )
  }
}
