///|
#derive(ToJson(fields(reference(rename="ref"))))
priv struct OidcClaims {
  iss : String
  sub : String
  aud : String
  iat : Double
  nbf : Double
  exp : Double
  jti : String
  repository : String
  repository_id : String
  reference : String
  sha : String
  run_id : String
  run_attempt : String
  job_id : String
  event_name : String
  workflow_ref : String
}

///|
#derive(ToJson)
priv struct OidcToken {
  value : String
}

///|
fn Service::oidc_issuer(self : Service) -> OidcIssuer raise {
  guard self.oidc is Some(issuer) else {
    raise @domain.BadRequest(message="workflow OIDC is not configured")
  }
  issuer
}

///|
async fn oidc_live(
  tx : @database.DbTransaction,
  attempt : @runtime.AttemptId,
  execution : String,
  now : Int64,
) -> @runtime.LiveAttempt {
  let row = @runtime.live_attempt(tx.reader(), attempt, execution, now)
  guard row.job().permissions.allows(IdTokenWrite) else {
    raise @domain.Unauthorized(message="job does not grant id-token: write")
  }
  row
}

///|
pub async fn Service::oidc_runtime(
  self : Service,
  id : @runtime.AttemptId,
  token : String,
  request : @protocol.ExecutionRequest,
) -> @protocol.OidcRuntime {
  guard request.version == @protocol.version else {
    raise @domain.BadRequest(message="unsupported runner protocol version")
  }
  let issuer = self.oidc_issuer()
  @runtime.Coordinator::new(self.pool).authenticate_attempt(id, token)
  self.pool.with_client(client => {
    client.with_transaction(tx => {
      let now = (self.clock)()
      let row = oidc_live(tx, id, request.execution_id, now)
      // Retain expired grants until completion so issuance budgets cannot
      // reset during a long-running attempt.
      let count : Int64 = tx
        .query_one(
          "SELECT COUNT(*) AS count FROM pipeline_oidc_runtime WHERE attempt_id=?",
          params=[id],
        )
        .get_name("count")
      guard count < 128L else {
        raise @domain.BadRequest(message="too many OIDC runtime grants")
      }
      let credential = @identity.random_hex(32)
      let expires = Int64::min(now + 3600000L, row.deadline_ms)
      ignore(
        tx.execute(
          "INSERT INTO pipeline_oidc_runtime(token_hash,attempt_id,execution_id,expires_ms) VALUES(?,?,?,?)",
          params=[
            @identity.hash_token(credential),
            id,
            request.execution_id,
            expires,
          ],
        ),
      )
      ignore(
        tx.execute(
          "INSERT INTO pipeline_secret_delivery(attempt_id,step_id,env_name,value) VALUES(?,?,?,?)",
          params=[id, "@oidc", @identity.hash_token(credential), credential],
        ),
      )
      {
        token: credential,
        request_url: issuer.issuer +
        "/-/oidc/token?attempt_id=" +
        id.to_string(),
      }
    })
  })
}

///|
async fn Service::oidc_claims(
  self : Service,
  id : @runtime.AttemptId,
  token : String,
  audience : String,
  consume : Bool,
) -> OidcClaims {
  guard token.length() == 64 &&
    token.iter().all(ch => ch.is_ascii_digit() || (ch >= 'a' && ch <= 'f')) else {
    raise @domain.Unauthorized(message="invalid runner credentials")
  }
  let issuer = self.oidc_issuer()
  let audience = if audience.is_empty() {
    issuer.audiences[0]
  } else {
    audience
  }
  guard issuer.audiences.contains(audience) else {
    raise @domain.BadRequest(message="OIDC audience is not allowed")
  }
  self.pool.with_client(client => {
    client.with_transaction(tx => {
      let now = (self.clock)()
      let hash = @identity.hash_token(token)
      let grant = tx.query_opt(
        "SELECT * FROM pipeline_oidc_runtime WHERE token_hash=? AND attempt_id=? AND expires_ms>?",
        params=[hash, id, now],
      )
      guard grant is Some(grant) else {
        raise @domain.Unauthorized(message="invalid OIDC request credential")
      }
      let row = oidc_live(tx, id, grant.get_name("execution_id"), now)
      let count : Int64 = tx
        .query_one(
          "SELECT COALESCE(SUM(requests),0) AS count FROM pipeline_oidc_runtime WHERE attempt_id=?",
          params=[id],
        )
        .get_name("count")
      guard !consume || count < 256L else {
        raise @domain.BadRequest(message="OIDC request limit exceeded")
      }
      if consume {
        ignore(
          tx.execute(
            "UPDATE pipeline_oidc_runtime SET requests=requests+1 WHERE token_hash=?",
            params=[hash],
          ),
        )
      }
      let run = tx.query_one(
        "SELECT r.*, m.number AS mr_number FROM pipeline_current_run r LEFT JOIN merge_check c ON c.id=r.merge_check_id LEFT JOIN merge_request m ON m.id=c.merge_request_id WHERE r.id=?",
        params=[row.run_id],
      )
      let context : @workflow.RunContext = @workflow.parse_run_context(
        (run.get_name("context_json") : String?).unwrap_or("{}"),
      )
      let repository_id : @domain.RepositoryId = row.repository_id
      let repo = context.repository
      let mr_number : Int64? = run.get_name("mr_number")
      let event_ref = @runtime.run_event_ref(
        Some(context),
        run.get_name("source_branch"),
        mr_number~,
      )
      let subject = "repo_id:" +
        repository_id.to_string() +
        (if context.event_name == "pull_request" {
          ":pull_request"
        } else {
          ":ref:" +
          event_ref
          .replace_all(old="%", new="%25")
          .replace_all(old=":", new="%3A")
        })
      let expires = Int64::min(now + 300000L, row.deadline_ms) / 1000L
      guard expires > now / 1000L else {
        raise @domain.Unauthorized(message="job is expiring")
      }
      OidcClaims::{
        iss: issuer.issuer,
        sub: subject,
        aud: audience,
        iat: (now / 1000L).to_double(),
        nbf: (now / 1000L).to_double(),
        exp: expires.to_double(),
        jti: @identity.random_hex(16),
        repository: repo,
        repository_id: repository_id.to_string(),
        reference: event_ref,
        sha: row.commit_sha,
        run_id: (run.get_name("public_run_id") : Int64?)
        .unwrap_or(row.run_id.0)
        .to_string(),
        run_attempt: (run.get_name("run_attempt") : Int64).to_string(),
        job_id: row.job_key,
        event_name: context.event_name,
        workflow_ref: repo +
        "/" +
        (run.get_name("workflow_path") : String) +
        "@" +
        row.commit_sha,
      }
    })
  })
}

///|
pub async fn Service::oidc_token(
  self : Service,
  id : @runtime.AttemptId,
  token : String,
  audience : String,
) -> Json {
  let issuer = self.oidc_issuer()
  // Authenticate before using a signing slot, then recheck after queueing and
  // after signing. Cancellation/revocation during either wait cannot issue a token.
  ignore(self.oidc_claims(id, token, audience, false))
  @async.with_timeout(10000, () => issuer.signing.acquire())
  defer issuer.signing.release()
  let claims = self.oidc_claims(id, token, audience, true)
  let jwt = issuer.sign(claims)
  ignore(self.oidc_claims(id, token, audience, false))
  self.pool.with_client(client => {
    ignore(
      client.execute(
        "INSERT INTO pipeline_secret_delivery(attempt_id,step_id,env_name,value) VALUES(?,?,?,?)",
        params=[id, "@oidc", @identity.hash_token(jwt), jwt],
      ),
    )
  })
  ToJson::to_json(OidcToken::{ value: jwt, })
}

///|
pub fn Service::oidc_discovery(self : Service) -> Json raise {
  self.oidc_issuer().discovery()
}

///|
pub fn Service::oidc_jwks(self : Service) -> Json raise {
  self.oidc_issuer().jwks()
}
