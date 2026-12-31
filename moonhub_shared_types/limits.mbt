///|
pub const MAX_PAGE : Int64 = 100000L

///|
pub const MAX_PER_PAGE : Int64 = 100L

///|
pub const DEFAULT_PER_PAGE : Int64 = 30L

///|
pub const FIXED_PAGE_SIZE : Int64 = 50L

///|
pub fn valid_workflow_filename(name : StringView) -> Bool {
  name.length() > 4 &&
  (name.has_suffix(".yml") || name.has_suffix(".yaml")) &&
  name.get_char(0) is Some(first) &&
  (first.is_ascii_alphabetic() || first.is_ascii_digit() || first == '_') &&
  name
  .iter()
  .all(ch => {
    ch.is_ascii_alphabetic() ||
    ch.is_ascii_digit() ||
    ch == '_' ||
    ch == '-' ||
    ch == '.'
  })
}

///|
pub fn valid_workflow_path(path : String) -> Bool {
  let parts = path.split("/").collect()
  parts.length() == 3 &&
  parts[0] == ".github" &&
  parts[1] == "workflows" &&
  path.length() <= 240 &&
  valid_workflow_filename(parts[2])
}
