///|
pub let max_pack_bytes : Int32 = 1073741824

///|
pub fn restricted_git_args() -> Array[String] {
  [
    "-c",
    "transfer.hideRefs=refs/moonhub/",
    "-c",
    "receive.fsckObjects=true",
    "-c",
    "receive.maxInputSize=\{max_pack_bytes}",
  ]
}

///|
pub async fn read_ref_updates() -> String {
  let bytes = FixedArray::make(1048577, b'\x00')
  let mut length = 0
  while length < bytes.length() {
    let count = @stdio.stdin.read(
      bytes,
      offset=length,
      max_len=bytes.length() - length,
    )
    if count == 0 {
      break
    }
    length += count
  }
  guard length <= 1048576 else {
    raise @domain.BadRequest(message="too many ref updates")
  }
  @utf8.decode(Bytes::from_array(bytes)[:length]) catch {
    @utf8.Malformed(_) =>
      raise @domain.BadRequest(message="invalid ref update encoding")
  }
}

///|
// The HTTP parent owns the repository write lock and passes a private context
// file to its hooks. Git and its hooks never receive the client's raw token.
pub async fn http_receive_hook(
  pool : @database.Database,
  context_path : String,
  phase : String,
) -> Unit {
  let file = @fs.open(context_path, mode=ReadOnly)
  defer file.close()
  guard file.size() <= 4096L &&
    @json.parse(file.read_all().text())
    is {
      "token_hash": String(token_hash),
      "repository": String(repository),
      "push_id": String(push_id),
      ..
    } else {
    raise @domain.BadRequest(message="invalid Git push context")
  }
  let updates = read_ref_updates()
  let actor = @identity.authenticate_git_token(
    pool,
    token_hash,
    write=true,
    touch=false,
  )
  let repo = @domain.parse_repo_name(repository)
  @repository.authorize_repository(pool, actor, repo, @repository.Write)
  if ["check", "preparing", "prepared"].contains(phase) {
    @collaboration.check_received_ref_rules(
      pool,
      @repository.repository_scope(pool, actor, repo),
      updates,
      ref_transaction=phase != "check",
    )
  }
  if phase != "check" {
    @repository.record_received_transaction(
      pool, actor, repo, push_id, phase, updates,
    )
  }
}
