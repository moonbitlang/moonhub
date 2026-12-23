///|
#derive(FromJson)
priv struct ArtifactScope {
  workflow_run_backend_id : String
  workflow_job_run_backend_id : String
}

///|
#derive(FromJson)
priv struct CreateArtifact {
  name : String
  version : Double
  expires_at : String?
}

///|
#derive(FromJson)
priv struct FinalizeArtifact {
  name : String
  size : String
  hash : String
}

///|
#derive(FromJson)
priv struct NamedArtifact {
  name : String
}

///|
#derive(FromJson)
priv struct ListArtifacts {
  name_filter : String?
  id_filter : String?
}

///|
#derive(ToJson)
priv struct ArtifactRecord {
  workflow_run_backend_id : String
  workflow_job_run_backend_id : String
  database_id : String
  name : String
  size : String
  digest : String
  created_at : String
}

///|
#derive(ToJson)
priv struct ArtifactList {
  artifacts : Array[ArtifactRecord]
}

///|
#derive(ToJson)
priv struct ArtifactResult {
  ok : Bool
  artifact_id : String
}

///|
#derive(ToJson)
priv struct ArtifactDownload {
  signed_url : String
}

///|
pub let maximum_artifact_bytes : Int64 = 2147483648L

///|
pub let maximum_artifact_blocks : Int32 = 256

///|
pub let maximum_artifact_block_bytes : Int32 = 8388608

///|
fn[T : @json.FromJson] decode_rpc(payload : Json) -> T raise {
  @json.from_json(payload) catch {
    _ => raise @domain.BadRequest(message="invalid RPC fields")
  }
}

///|
fn artifact_name(name : String) -> String raise {
  guard !name.trim().is_empty() &&
    @utf8.encode(name).length() <= 256 &&
    name
    .iter()
    .all(ch => {
      ch.to_int() >= 32 &&
      ch.to_int() != 127 &&
      !['/', '\\', ':', '*', '?', '"', '<', '>', '|'].contains(ch)
    }) else {
    raise @domain.BadRequest(message="invalid artifact name")
  }
  name
}

///|
fn artifact_wire_row(
  row : @queries.ArtifactRecord,
  run_id : @ids.RunId,
) -> ArtifactRecord {
  {
    // The upstream client sends this ID back using the current run's grant.
    workflow_run_backend_id: run_id.to_string(),
    workflow_job_run_backend_id: row.attempt_id.to_string(),
    database_id: row.id.to_string(),
    name: row.name,
    size: row.size.to_string(),
    digest: row.digest,
    created_at: row.created_iso,
  }
}

///|
pub async fn Service::artifact_rpc(
  self : Service,
  token : String,
  operation : String,
  payload : Json,
) -> Json {
  guard token.length() <= 4096 && payload is Object(fields) else {
    raise @domain.BadRequest(message="invalid artifact RPC")
  }
  self.pool.with_transaction(tx => {
    let prior = require_artifact_access(tx.reader(), token, (self.clock)())
    @runtime_db.lock_attempt(tx, prior.attempt_id)
    tx.lock(ArtifactQuota(prior.run_id.0))
    let now = (self.clock)()
    let access = require_artifact_access(tx.reader(), token, now)
    guard access.attempt_id == prior.attempt_id &&
      access.run_id == prior.run_id &&
      access.repository_id == prior.repository_id else {
      raise @domain.Unauthorized(message="artifact runtime changed")
    }
    let scope : ArtifactScope = decode_rpc(payload)
    guard scope.workflow_run_backend_id == access.run_id.to_string() else {
      raise @domain.Forbidden(message="artifact run scope mismatch")
    }
    let requested_job = scope.workflow_job_run_backend_id
    // Read/delete requests made after listing refer to the artifact's producer.
    // Scope remains the current runtime's run; producer IDs do not grant access.
    if ["CreateArtifact", "FinalizeArtifact", "ListArtifacts"].contains(
        operation,
      ) {
      guard requested_job == access.attempt_id.to_string() else {
        raise @domain.Forbidden(message="artifact job scope mismatch")
      }
    }
    match operation {
      "CreateArtifact" => {
        let request : CreateArtifact = decode_rpc(payload)
        let name = artifact_name(request.name)
        guard request.version == 4 else {
          raise @domain.BadRequest(
            message="only artifact protocol version 4 is supported",
          )
        }
        guard fields.get("expires_at") != Some(Json::null()) else {
          raise @domain.BadRequest(message="invalid artifact expiry")
        }
        let expires = match request.expires_at {
          None => now + 604800000L
          Some(text) => {
            guard text.length() <= 40 else {
              raise @domain.BadRequest(message="invalid artifact expiry")
            }
            let value : Int64? = @queries.parse_expiry(tx, text)
            guard value is Some(value) &&
              value > now &&
              value <= now + 7776000000L else {
              raise @domain.BadRequest(
                message="retention must be within 90 days",
              )
            }
            value
          }
        }
        @queries.expire_run_artifacts(tx, access.run_id, now)
        guard !@queries.artifact_exists(tx, access.run_id, name) else {
          raise @runtime.Conflict("artifact name already exists; use overwrite")
        }
        let count : Int64 = @queries.artifact_count(tx, access.run_id)
        guard count < 500L else {
          raise @domain.BadRequest(message="artifact count quota exceeded")
        }
        let id : Int64 = @queries.insert_artifact(
          tx,
          access.repository_id,
          access.run_id,
          access.attempt_id,
          name,
          @identity.random_hex(32),
          now,
          expires,
        )
        self.capture_storage_location(tx, id, false)
        ToJson::to_json(UploadResponse::{
          ok: true,
          signed_upload_url: artifact_capability(tx, access, id, "write", now),
        })
      }
      "ListArtifacts" => {
        let rows = @queries.list_ready(tx, access.run_id, now)
        guard fields.get("name_filter") != Some(Json::null()) &&
          fields.get("id_filter") != Some(Json::null()) else {
          raise @domain.BadRequest(message="invalid artifact filter")
        }
        let filters : ListArtifacts = decode_rpc(payload)
        let name = filters.name_filter
        let id = filters.id_filter
        ToJson::to_json(ArtifactList::{
          artifacts: rows
          .filter(row => {
            (name is None || name == Some(row.name)) &&
            (id is None || id == Some(row.id.to_string()))
          })
          .map(row => artifact_wire_row(row, access.run_id)),
        })
      }
      "FinalizeArtifact" => {
        let request : FinalizeArtifact = decode_rpc(payload)
        let name = artifact_name(request.name)
        let size = request.size
        let hash = request.hash
        let row = @queries.find_upload(
          tx,
          access.run_id,
          access.attempt_id,
          name,
          now,
        )
        guard row is Some(row) &&
          size == row.size.to_string() &&
          hash == row.digest else {
          raise @domain.BadRequest(
            message="artifact upload is incomplete or digest/size mismatch",
          )
        }
        let id : Int64 = row.id
        @queries.finalize_upload(tx, id)
        ToJson::to_json(ArtifactResult::{
          ok: true,
          artifact_id: id.to_string(),
        })
      }
      "GetSignedArtifactURL" | "DeleteArtifact" => {
        let request : NamedArtifact = decode_rpc(payload)
        let name = artifact_name(request.name)
        let attempt = @ids.AttemptId::parse(requested_job) catch {
          _ => raise @domain.NotFound(message="artifact not found")
        }
        guard @queries.find_producer(tx, access.run_id, attempt, name, now)
          is Some(row) else {
          raise @domain.NotFound(message="artifact not found")
        }
        let id : Int64 = row.id
        if operation == "DeleteArtifact" {
          guard row.run_id == access.run_id else {
            raise @domain.Forbidden(
              message="cannot delete an artifact from a reused job",
            )
          }
          @queries.delete_artifact(tx, id)
          ToJson::to_json(ArtifactResult::{
            ok: true,
            artifact_id: id.to_string(),
          })
        } else {
          ToJson::to_json(ArtifactDownload::{
            signed_url: artifact_capability(tx, access, id, "read", now),
          })
        }
      }
      _ => raise @domain.NotFound(message="unknown artifact operation")
    }
  })
}
