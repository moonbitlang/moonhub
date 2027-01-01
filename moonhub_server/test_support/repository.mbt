///|
pub async fn with_repository_test_data(
  f : async (@database.Database, String) -> Unit,
) -> Unit {
  @db_test.with_ssh_test_db(pool => {
    with_git_test_repo((root, _) => f(pool, root))
  })
}

///|
pub async fn move_demo_to_workshop(
  pool : @database.Database,
  root : String,
) -> @domain.RepoId {
  @db_test.move_repository_to_workshop(pool)
  let target_dir = root + "/workshop"
  if !@fs.exists(target_dir) {
    @fs.mkdir(target_dir)
  }
  let src = root + "/alice/demo.git"
  if @fs.exists(src) {
    @fs.rename(src, target_dir + "/demo.git")
  }
  { owner: "workshop", name: "demo", }
}
