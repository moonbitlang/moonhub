///|
pub let max_page : Int64 = @shared.MAX_PAGE

///|
pub let max_per_page : Int64 = @shared.MAX_PER_PAGE

///|
pub let default_per_page : Int64 = @shared.DEFAULT_PER_PAGE

///|
pub let fixed_page_size : Int64 = @shared.FIXED_PAGE_SIZE

///|
pub fn valid_workflow_filename(name : StringView) -> Bool {
  @shared.valid_workflow_filename(name)
}

///|
pub fn valid_workflow_path(path : String) -> Bool {
  @shared.valid_workflow_path(path)
}

///|
pub fn trim_trailing_slash(path : String) -> String {
  let mut out = path
  while out.length() > 1 && out.has_suffix("/") {
    out = out[:out.length() - 1].to_owned()
  }
  out
}

///|
pub fn strip_git_suffix(name : String) -> String? {
  name.strip_suffix(".git").map(v => v.to_owned())
}

///|
pub fn valid_segment(s : String) -> Bool {
  !s.is_empty() && !s.contains("/") && s != "." && s != ".."
}

///|
pub const PUBLIC_ASSETS_OWNER : String = "assets"

///|
/// Path segment that separates framework routes from namespaces and
/// repositories: global pages live under `/-/`, namespace pages under
/// `/<namespace>/-/`. It is never a namespace or repository name.
const RESERVED_PATH_SEGMENT : String = "-"

///|
/// Root system mounts that cannot identify accounts or repository namespaces.
/// All other platform routes must use the /-/ separator.
pub fn reserved_namespace(s : String) -> Bool {
  s == RESERVED_PATH_SEGMENT ||
  s == PUBLIC_ASSETS_OWNER ||
  s == "api" ||
  s == "twirp"
}

///|
pub fn valid_repo_owner(s : String) -> Bool {
  valid_segment(s) && !reserved_namespace(s)
}

///|
pub fn valid_repo_name(s : String) -> Bool {
  valid_segment(s) && s != RESERVED_PATH_SEGMENT
}

///|
pub fn valid_name_key(s : String) -> Bool {
  guard !s.is_empty() && s.length() <= 63 else { return false }
  for i, ch in s {
    if i == 0 {
      guard ch.is_ascii_lowercase() || ch.is_ascii_digit() else { return false }
    } else {
      guard ch.is_ascii_lowercase() ||
        ch.is_ascii_digit() ||
        ch == '-' ||
        ch == '_' else {
        return false
      }
    }
  }
  !reserved_namespace(s)
}

///|
pub fn valid_email(s : String) -> Bool {
  s.length() <= 254 &&
  s == s.to_lower() &&
  s.iter().all(ch => ch.to_int() > 32 && ch.to_int() != 127) &&
  @core.Mailbox::address_only(s) is Ok(_)
}

///|
pub fn normalize_email(s : String) -> String {
  s.trim().to_owned().to_lower()
}

///|
pub fn valid_team_invite_role(role : String) -> Bool {
  role == "admin" || role == "member"
}

///|
pub fn split_lines(s : String) -> Array[String] {
  let lines : Array[String] = []
  for line in s.split("\n") {
    let line = line.strip_suffix("\r").unwrap_or(line).to_owned()
    if !line.is_empty() {
      lines.push(line)
    }
  }
  lines
}
