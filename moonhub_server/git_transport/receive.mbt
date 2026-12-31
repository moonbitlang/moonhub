///|
#derive(ToJson, FromJson)
pub(all) struct GitHttpContext {
  token_hash : String
  repository : String
  push_id : String
}

///|
pub let max_pack_bytes : Int32 = 1073741824

///|
pub fn restricted_git_args() -> Array[String] {
  @gitops.git_command_args([
    "-c",
    "transfer.hideRefs=refs/moonhub/",
    "-c",
    "receive.hideRefs=refs/pull/",
    "-c",
    "receive.fsckObjects=true",
    "-c",
    "receive.maxInputSize=\{max_pack_bytes}",
    // Maintenance inherits push hooks and can pack unrelated refs while the
    // repository write lock is held. Run maintenance separately from pushes.
    "-c",
    "receive.autogc=false",
  ])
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
    @utf8.Malformed::_ =>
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
  guard file.size() <= 4096L else {
    raise @domain.BadRequest(message="invalid Git push context")
  }
  let { token_hash, repository, push_id, } : GitHttpContext = @json.from_json(
    @json.parse(file.read_all().text()),
  ) catch {
    _ => raise @domain.BadRequest(message="invalid Git push context")
  }
  let updates = read_ref_updates()
  let actor = @identity.authenticate_git_token(pool, token_hash, write=true)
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
      pool,
      actor,
      repo,
      push_id,
      phase,
      updates,
      git_dir=".",
    )
  }
}
