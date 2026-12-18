///|
#derive(Eq)
pub(all) enum Permission {
  Read
  Write
  Execute
  Merge
  Ssh
  GitWrite
}

///|
pub fn Permission::key(self : Permission) -> String {
  match self {
    Read => "read"
    Write => "write"
    Execute => "execute"
    Merge => "merge"
    Ssh => "ssh"
    GitWrite => "git:write"
  }
}

///|
pub fn Permission::ordered() -> Array[Permission] {
  [Read, Write, Execute, Merge, Ssh, GitWrite]
}

///|
pub struct TokenPermissions {
  priv values : Array[Permission]
}

///|
pub fn TokenPermissions::parse(text : String) -> TokenPermissions? {
  let keys = text.split(",").map(x => x.to_owned()).collect()
  let values = Permission::ordered().filter(value => keys.contains(value.key()))
  let result : TokenPermissions = { values, }
  if values.is_empty() || result.encode() != text {
    None
  } else {
    Some(result)
  }
}

///|
pub fn TokenPermissions::primary(self : TokenPermissions) -> String {
  self.values[0].key()
}

///|
pub fn TokenPermissions::encode(self : TokenPermissions) -> String {
  self.values.map(value => value.key()).join(",")
}

///|
pub fn TokenPermissions::can_delegate(self : TokenPermissions) -> Bool {
  self.values.any(value => value is (Read | Write | Execute | Merge))
}

///|
pub fn TokenPermissions::allows(
  self : TokenPermissions,
  required : String,
) -> Bool {
  match required {
    "read" => self.can_delegate() || self.values.contains(Ssh)
    "write" => self.values.any(value => value is (Write | Execute | Merge))
    _ => self.values.any(value => value.key() == required)
  }
}

///|
/// Explicit choices in canonical order, excluding implied permissions.
pub fn TokenPermissions::selected(self : TokenPermissions) -> Iter[Permission] {
  self.values.iter()
}
