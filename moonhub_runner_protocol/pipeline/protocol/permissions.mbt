///|
// Implicit source checkout never grants an API credential.
#derive(Eq, Debug, ToJson, FromJson)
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
#derive(Eq, Debug, ToJson, FromJson)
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
pub fn JobPermissions::requires_dependencies(
  self : JobPermissions,
  steps : Array[StepKind],
) -> Bool {
  self.allows(ContentsWrite) ||
  self.allows(PullRequestsWrite) ||
  self.allows(ChecksWrite) ||
  steps.any(step => {
    step is Action({ reference: GitHub(_, _, _) | Local(_), .. })
  })
}

///|
#derive(Eq, Debug, ToJson, FromJson)
pub(all) enum DependencyAccess {
  Denied
  RepositoryGrants
}
