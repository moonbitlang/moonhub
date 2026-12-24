///|
/// Preserve only a Git contribution claim. Even a well-formed local address
/// from an external repository is never resolved to an account.
fn squash_address(email : String) -> Bool {
  guard email.strip_suffix("@users.noreply.moonhub.invalid") is Some(mailbox) &&
    mailbox.length() <= 64 &&
    mailbox.split_once("+") is Some((id, key)) &&
    !id.is_empty() &&
    !id.has_prefix("0") &&
    id.iter().all(ch => ch.is_ascii_digit()) &&
    !key.is_empty() &&
    key.length() <= 63 else {
    return false
  }
  for i, ch in key {
    guard ch.is_ascii_lowercase() ||
      ch.is_ascii_digit() ||
      (i > 0 && (ch == '_' || ch == '-')) else {
      return false
    }
  }
  true
}

///|
priv struct SquashAuthors {
  seen : Set[String]
  lines : Array[String]
  mut bytes : Int32
}

///|
fn SquashAuthors::add(
  self : SquashAuthors,
  name : String,
  email : String,
) -> Unit {
  let email = email.to_lower()
  guard !self.seen.contains(email) &&
    squash_address(email) &&
    !name.is_empty() &&
    name.length() <= 128 &&
    !name
    .iter()
    .any(c => {
      c.to_int() < 32 || c.to_int() == 127 || c == '@' || c == '<' || c == '>'
    }) else {
    return
  }
  let line = "Co-authored-by: \{name} <\{email}>\n"
  let size = @utf8.encode(line).length()
  if self.lines.length() >= 32 || self.bytes + size > 4096 {
    return
  }
  self.seen.insert(email)
  self.lines.push(line)
  self.bytes += size
}

///|
/// Git parses the trailing paragraph. Discard claims in unfinished Markdown
/// fences as well, which Git itself treats like any other paragraph.
fn squash_trailers_in_code(message : StringView) -> Bool {
  let mut fence = ""
  for line in message.split("\n") {
    let text = line.trim()
    if fence.is_empty() {
      if text.has_prefix("```") || text.has_prefix("~~~") {
        let marker = text[0]
        let mut n = 3
        while n < text.length() && text[n] == marker {
          n += 1
        }
        fence = text[:n].to_owned()
      }
    } else if text.has_prefix(fence) &&
      text.iter().all(c => c.to_int() == fence[0].to_int()) {
      fence = ""
    }
  }
  !fence.is_empty()
}

///|
async fn squash_authors(
  dir : String,
  primary : String,
  source : String,
  parent : String,
  excluded : Array[String],
) -> Array[String]? {
  guard excluded.length() <= 100 &&
    excluded.iter().all(@gitops.valid_commit_sha) else {
    return None
  }
  let (status, output) = @gitops.merge_git_command(
    dir,
    [
      "log", "-z", "--no-notes", "--no-show-signature", "--encoding=UTF-8", "--reverse",
      "--topo-order", "--max-count=101", "--format=%an%x00%ae%x00%B%x00%(trailers:key=Co-authored-by,valueonly,unfold)",
      source, "--not", parent, ..excluded, "--",
    ],
    stdout_only=true,
    strict_utf8=true,
    limit=524288,
  ) catch {
    @gitops.Failure(..) => return None
    err => raise err
  }
  guard status == 0 else { return None }
  let fields = output.split("\u0000").collect()
  guard fields.length() <= 401 &&
    fields.length() % 4 == 1 &&
    fields[fields.length() - 1].is_empty() else {
    return None
  }
  let authors : SquashAuthors = { seen: Set([primary]), lines: [], bytes: 0, }
  for i = 0; i < fields.length() - 1; i = i + 4 {
    authors.add(fields[i].trim().to_owned(), fields[i + 1].to_owned())
    if fields[i + 3].is_empty() || squash_trailers_in_code(fields[i + 2]) {
      continue
    }
    for line in fields[i + 3].split("\n") {
      if line.trim().strip_suffix(">") is Some(value) &&
        value.split_once(" <") is Some((name, email)) {
        authors.add(name.trim().to_owned(), email.to_owned())
      }
    }
  }
  Some(authors.lines)
}

///|
async fn squash_message(
  dir : String,
  subject : String,
  description : String,
  primary : String,
  source : String,
  parent : String,
  excluded : Array[String]?,
) -> String {
  let trailers = match excluded {
    Some(sources) => squash_authors(dir, primary, source, parent, sources)
    None => None
  }
  if trailers is None {
    println(
      "Skipped squash attribution for \{source}: incomplete or oversized source range",
    )
  }
  let lines = trailers.unwrap_or([])
  let message = StringBuilder()
  message.write_string(subject + "\n\n")
  for line in description.split("\n") {
    // Protect the generated trailer block from description claims and
    // Git's patch divider without mutating the stored MR.
    if line.trim_start().to_lower().has_prefix("co-authored-by") ||
      (!lines.is_empty() && line.has_prefix("---")) {
      message.write_string("> ")
    }
    message.write_string(line.to_owned() + "\n")
  }
  if !lines.is_empty() {
    message.write_string("\n" + lines.join(""))
  }
  let result = message.to_string()
  let (status, parsed) = @gitops.merge_git_command(
    dir,
    ["interpret-trailers", "--parse"],
    input=result,
    stdout_only=true,
    strict_utf8=true,
  )
  let claims = parsed
    .split("\n")
    .filter(line => line.to_lower().has_prefix("co-authored-by:"))
    .map(line => line.to_owned() + "\n")
    .collect()
  guard status == 0 && claims == lines else {
    raise @domain.BadRequest(
      message="Could not verify squash contribution trailers.",
    )
  }
  result
}
