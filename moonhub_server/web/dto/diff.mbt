///|
pub fn diff_metadata(
  version : Int64,
  source_sha~ : String,
  target_sha~ : String,
  target~ : String,
  base_sha~ : String,
  head_sha~ : String,
  commit~ : String?,
  parent_count~ : Int32,
) -> @v1.DiffMetadata raise {
  {
    version: @v1.Version::new(version),
    source_sha: @v1.CommitId::parse(source_sha),
    target_sha: @v1.CommitId::parse(target_sha),
    target,
    comparison: if commit is Some(_) {
      Commit
    } else {
      All
    },
    base_sha: @v1.CommitId::parse(base_sha),
    head_sha: @v1.CommitId::parse(head_sha),
    commit_sha: Nullable(commit.map(@v1.CommitId::parse)),
    parent_count,
  }
}
