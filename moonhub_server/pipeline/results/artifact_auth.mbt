///|
#derive(ToJson)
priv struct ArtifactHeader {
  alg : String
  typ : String
}

///|
#derive(ToJson)
priv struct ArtifactClaims {
  scp : String
  exp : Double
}

///|
type ArtifactAccess = @runtime_db.ArtifactAccess

///|
fn base64url(bytes : Bytes) -> String {
  @base64.encode(bytes)
  .replace_all(old="+", new="-")
  .replace_all(old="/", new="_")
  .trim_end(chars="=")
  .to_owned()
}

///|
pub async fn Service::artifact_runtime(
  self : Service,
  id : @runtime.AttemptId,
  token : String,
  request : @protocol.ArtifactRuntimeRequest,
) -> @protocol.ArtifactRuntime {
  guard request.version == @protocol.version else {
    raise @domain.BadRequest(message="unsupported runner protocol version")
  }
  guard request.origin.length() <= 320 &&
    (
      request.origin.has_prefix("https://") ||
      request.origin.has_prefix("http://")
    ) &&
    request.origin.split("://").count() == 2 &&
    !request.origin.split("://").last().unwrap().is_empty() &&
    !request.origin.split("://").last().unwrap().contains("/") &&
    !request.origin.contains("@") &&
    !request.origin.contains("?") &&
    !request.origin.contains("#") &&
    request.origin.iter().all(ch => ch.to_int() > 32 && ch.to_int() < 127) else {
    raise @domain.BadRequest(message="artifact origin must be a server origin")
  }
  @runtime.Coordinator::new(self.pool).authenticate_attempt(id, token)
  self.pool.with_client(client => {
    client.with_transaction(tx => {
      let now = (self.clock)()
      let row = @runtime.live_attempt(
        tx.reader(),
        id,
        request.execution_id,
        now,
      )
      let expires = Int64::min(now + 3600000L, row.deadline_ms)
      let run = row.run_id
      let payload : Json = ToJson::to_json(ArtifactClaims::{
        scp: "Actions.Results:" + run.to_string() + ":" + id.to_string(),
        exp: (expires / 1000L).to_double(),
      })
      let credential = base64url(
          @utf8.encode(
            ToJson::to_json(ArtifactHeader::{ alg: "HS256", typ: "JWT", }).stringify(),
          ),
        ) +
        "." +
        base64url(@utf8.encode(payload.stringify())) +
        "." +
        @identity.random_hex(32)
      let hash = @identity.hash_token(credential)
      // This opaque JWT-shaped credential is validated by its complete hash, not
      // by trusting caller-supplied claims. Never reuse the runner lease token.
      guard @queries.remaining_grants(tx, id, now) < 128 else {
        raise @domain.BadRequest(message="too many artifact runtime grants")
      }
      @queries.grant_runtime(
        tx,
        hash,
        id,
        request.execution_id,
        request.origin,
        expires,
      )
      {
        token: credential,
        results_url: request.origin,
        expires_ms: expires.to_string(),
      }
    })
  })
}

///|
async fn artifact_capability(
  tx : @database.DbTransaction,
  access : ArtifactAccess,
  artifact_id : Int64,
  operation : String,
  now : Int64,
) -> String {
  let count = @queries.active_capability_count(tx, access.attempt_id, now)
  guard count < 4096L else {
    raise @domain.BadRequest(message="too many artifact capabilities")
  }
  let key = @identity.random_hex(32)
  @queries.grant_capability(
    tx,
    @identity.hash_token(key),
    access.runtime_hash,
    artifact_id,
    operation,
    now,
  )
  access.origin + "/-/artifact-blobs/" + artifact_id.to_string() + "?sig=" + key
}

///|
async fn require_artifact_access(
  reader : @database.DbReadSnapshot,
  token : String,
  now : Int64,
) -> ArtifactAccess {
  guard @runtime_db.artifact_access(reader, @identity.hash_token(token), now)
    is Some(access) else {
    raise @domain.Unauthorized(message="invalid artifact runtime")
  }
  access
}
