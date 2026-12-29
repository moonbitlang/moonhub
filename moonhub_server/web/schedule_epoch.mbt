///|
// The data volume is shared by Web instances on the release host. Preserve
// the start of this continuous period of service until the last instance exits.
// Lock files must keep their inode even across cold starts.
async fn join_schedule_epoch(
  root : String,
  started_minute : Int64,
) -> (Int64, @filelock.FileLock, String) {
  let dir = @domain.trim_trailing_slash(@fs.realpath(root)) +
    "/.moonhub-scheduler"
  @fs.mkdir(dir, permission=0o700) catch {
    err => if !@fs.exists(dir) { raise err }
  }
  guard @fs.kind(dir, follow_symlink=false) is Directory &&
    @fs.realpath(dir) == dir else {
    raise @domain.BadRequest(message="invalid scheduler control directory")
  }
  let startup = @gitops.file_lock(dir + "/startup.lock")
  defer startup.close()
  let live = dir + "/web.lock"
  let epoch = dir + "/minute"
  let since = if @gitops.try_file_lock(live) is Some(first) {
    defer first.close()
    @fs.write_file(epoch, started_minute.to_string())
    started_minute
  } else {
    @string.parse_int64(@fs.read_file(epoch).text())
  }
  let membership = @gitops.file_lock(live, mode=Shared)
  (since, membership, dir + "/scan.lock")
}
