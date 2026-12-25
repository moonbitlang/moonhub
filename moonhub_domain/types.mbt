///|
pub(all) struct RepoId {
  owner : String
  name : String
}

///|
pub fn RepoId::path(self : RepoId) -> String {
  "\{self.owner}/\{self.name}"
}

///|
pub fn RepoId::git_dir(self : RepoId, root : String) -> String {
  "\{trim_trailing_slash(root)}/\{self.owner}/\{self.name}.git"
}

///|
pub(all) struct UserSummary {
  id : UserId
  name_key : String
  display_name : String
}

///|
pub(all) struct CurrentUser {
  id : UserId
  name_key : String
  display_name : String
  is_site_admin : Bool
  time_zone : String?
}

///|
pub type UserId = @ids.UserId

///|
pub type RepositoryId = @ids.RepositoryId
