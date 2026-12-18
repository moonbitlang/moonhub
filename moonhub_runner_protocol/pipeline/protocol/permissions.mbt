///|
// Implicit source checkout never grants an API credential.
#derive(Eq, Debug)
pub(all) enum ContentsPermission {
  Denied
  SourceOnly
  Read
  Write
}

///|
#derive(Eq, Debug)
pub(all) enum JobPermission {
  Source
  ContentsRead
  ContentsWrite
  ActionsRead
  PullRequestsWrite
  ChecksWrite
  IdTokenWrite
}

///|
#derive(Eq, Debug)
pub(all) struct JobPermissions {
  contents : ContentsPermission
  actions_read : Bool
  pull_requests_write : Bool
  checks_write : Bool
  id_token_write : Bool
}

///|
pub fn JobPermissions::allows(
  self : JobPermissions,
  permission : JobPermission,
) -> Bool {
  match permission {
    Source => self.contents != Denied
    ContentsRead => self.contents is (Read | Write)
    ContentsWrite => self.contents == Write
    ActionsRead => self.actions_read
    PullRequestsWrite => self.pull_requests_write
    ChecksWrite => self.checks_write
    IdTokenWrite => self.id_token_write
  }
}

///|
pub fn JobPermissions::intersect(
  self : JobPermissions,
  ceiling : JobPermissions,
) -> JobPermissions {
  {
    contents: match (self.contents, ceiling.contents) {
      (Denied, _) | (_, Denied) => Denied
      (SourceOnly, _) | (_, SourceOnly) => SourceOnly
      (Read, _) | (_, Read) => Read
      (Write, Write) => Write
    },
    actions_read: self.actions_read && ceiling.actions_read,
    pull_requests_write: self.pull_requests_write && ceiling.pull_requests_write,
    checks_write: self.checks_write && ceiling.checks_write,
    id_token_write: self.id_token_write && ceiling.id_token_write,
  }
}

///|
pub fn JobPermissions::api_mask(self : JobPermissions) -> Int32 {
  (match self.contents {
    Denied | SourceOnly => 0
    Read => 1
    Write => 3
  }) +
  (if self.actions_read { 4 } else { 0 }) +
  (if self.pull_requests_write { 8 } else { 0 }) +
  (if self.checks_write { 16 } else { 0 })
}

///|
pub fn JobPermissions::decode(
  contents_read~ : Bool,
  id_token_write~ : Bool,
  api_permissions~ : Int32,
) -> JobPermissions? {
  guard api_permissions >= 0 && api_permissions <= 31 else { return None }
  let contents : ContentsPermission = match
    (contents_read, api_permissions.land(3)) {
    (false, 0) => Denied
    (true, 0) => SourceOnly
    (true, 1) => Read
    (true, 3) => Write
    _ => return None
  }
  Some({
    contents,
    actions_read: api_permissions.land(4) != 0,
    pull_requests_write: api_permissions.land(8) != 0,
    checks_write: api_permissions.land(16) != 0,
    id_token_write,
  })
}
