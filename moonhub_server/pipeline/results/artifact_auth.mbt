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
priv struct ArtifactAccess {
  runtime_hash : String
  attempt_id : @runtime.AttemptId
  run_id : @runtime.RunId
  repository_id : @domain.RepositoryId
  origin : String
}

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
  id : Int64,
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
        @runtime.AttemptId::new(id),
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
      ignore(
        tx.execute(
          "DELETE FROM pipeline_artifact_runtime WHERE attempt_id=? AND expires_ms<=?",
          params=[id, now],
        ),
      )
      guard tx
        .query_all(
          "SELECT token_hash FROM pipeline_artifact_runtime WHERE attempt_id=?",
          params=[id],
        )
        .length() <
        128 else {
        raise @domain.BadRequest(message="too many artifact runtime grants")
      }
      ignore(
        tx.execute(
          "INSERT INTO pipeline_artifact_runtime(token_hash,attempt_id,execution_id,origin,expires_ms) VALUES(?,?,?,?,?)",
          params=[hash, id, request.execution_id, request.origin, expires],
        ),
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
async fn artifact_access(
  tx : @database.DbReadSnapshot,
  hash : String,
  now : Int64,
) -> ArtifactAccess {
  let grant = tx.query_opt(
    (
      $|SELECT runtime.attempt_id, runtime.origin, live.run_id, live.repository_id
      $|FROM pipeline_artifact_runtime runtime JOIN (\{@runtime.running_attempt_sql}) live
      $| ON live.id=runtime.attempt_id AND live.execution_id=runtime.execution_id
      $|WHERE runtime.token_hash=?2 AND runtime.expires_ms>?1 AND live.authorized
    ),
    params=[now, hash],
  )
  guard grant is Some(grant) else {
    raise @domain.Unauthorized(message="invalid artifact runtime")
  }
  {
    runtime_hash: hash,
    attempt_id: grant.get_name("attempt_id"),
    run_id: grant.get_name("run_id"),
    repository_id: grant.get_name("repository_id"),
    origin: grant.get_name("origin"),
  }
}

///|
async fn artifact_capability(
  tx : @database.DbTransaction,
  access : ArtifactAccess,
  artifact_id : Int64,
  operation : String,
  now : Int64,
) -> String {
  ignore(
    tx.execute("DELETE FROM pipeline_artifact_capability WHERE expires_ms<=?", params=[
      now,
    ]),
  )
  let count : Int64 = tx
    .query_one(
      "SELECT COUNT(*) AS count FROM pipeline_artifact_capability c JOIN pipeline_artifact_runtime r ON r.token_hash=c.runtime_hash WHERE r.attempt_id=?",
      params=[access.attempt_id],
    )
    .get_name("count")
  guard count < 4096L else {
    raise @domain.BadRequest(message="too many artifact capabilities")
  }
  let key = @identity.random_hex(32)
  ignore(
    tx.execute(
      "INSERT INTO pipeline_artifact_capability(token_hash,runtime_hash,artifact_id,operation,expires_ms) VALUES(?,?,?,?,?)",
      params=[
        @identity.hash_token(key),
        access.runtime_hash,
        artifact_id,
        operation,
        now + 600000L,
      ],
    ),
  )
  access.origin + "/-/artifact-blobs/" + artifact_id.to_string() + "?sig=" + key
}
