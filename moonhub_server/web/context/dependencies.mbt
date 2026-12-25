///|
pub(all) struct CommitPullRequest {
  number : Int64
  merged_by : @domain.UserSummary?
}

///|
pub(all) struct BrowserAccess {
  repositories : async (@moonback.Request) -> Array[@domain.RepoId]
  personal_owner : async (@moonback.Request) -> String?
  clone_url : async (@domain.RepoId) -> String?
  manager : async (@moonback.Request, @domain.RepoId) -> Bool
  commit_pull_requests : async (@repository.RepositoryScope, Array[String]) -> Map[
    String,
    Array[CommitPullRequest],
  ]
  repository_open_counts : async (@moonback.Request, @domain.RepoId) -> (
    Int64,
    Int64,
  )
}

///|
extenum @moonback.TypedBox += {
  AssetPaths(Map[String, String])
  BrowserAccessDependency(BrowserAccess)
  TreeHistoryDependency(@gitops.TreeHistory)
}

///|
pub let asset_paths_key : @moonback.TypedKey[Map[String, String]] = TypedKey(
  name="moonhub.asset_paths",
  box=value => AssetPaths(value),
  unbox=value => {
    match value {
      AssetPaths(paths) => Some(paths)
      _ => None
    }
  },
)

///|
pub let browser_access_key : @moonback.TypedKey[BrowserAccess] = TypedKey(
  name="moonhub.browser_access",
  box=value => BrowserAccessDependency(value),
  unbox=value => {
    match value {
      BrowserAccessDependency(access) => Some(access)
      _ => None
    }
  },
)

///|
pub let tree_history_key : @moonback.TypedKey[@gitops.TreeHistory] = TypedKey(
  name="moonhub.tree_history",
  box=value => TreeHistoryDependency(value),
  unbox=value => {
    match value {
      TreeHistoryDependency(history) => Some(history)
      _ => None
    }
  },
)

///|
extenum @moonback.TypedBox += {
  ReleaseService(@releases.Service)
  ReleaseOrigin(String)
}

///|
pub let release_service_key : @moonback.TypedKey[@releases.Service] = TypedKey(
  name="moonhub.releases",
  box=x => ReleaseService(x),
  unbox=x => {
    match x {
      ReleaseService(s) => Some(s)
      _ => None
    }
  },
)

///|
pub let release_origin_key : @moonback.TypedKey[String] = TypedKey(
  name="moonhub.release_origin",
  box=x => ReleaseOrigin(x),
  unbox=x => {
    match x {
      ReleaseOrigin(s) => Some(s)
      _ => None
    }
  },
)
