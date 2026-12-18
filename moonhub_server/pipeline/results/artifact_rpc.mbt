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
fn artifact_wire_row(row : @database.DbRow) -> ArtifactRecord raise {
  {
    workflow_run_backend_id: (row.get_name("run_id") : @ids.RunId).to_string(),
    workflow_job_run_backend_id: (row.get_name("attempt_id") : @ids.AttemptId).to_string(),
    database_id: (row.get_name("id") : Int64).to_string(),
    name: row.get_name("name"),
    size: (row.get_name("size") : Int64).to_string(),
    digest: row.get_name("digest"),
    created_at: row.get_name("created_iso"),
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
  self.pool.with_client(client => {
    client.with_transaction(tx => {
      let now = (self.clock)()
      let access = artifact_access(
        tx.reader(),
        @identity.hash_token(token),
        now,
      )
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
              let value : Int64? = tx
                .query_one(
                  (
                    #|SELECT CASE WHEN value ~ '^[0-9]{4}-' AND pg_input_is_valid(value, 'timestamptz')
                    #|  THEN floor(extract(epoch FROM value::timestamptz))::bigint*1000
                    #|END AS expiry FROM (VALUES (?::text)) AS input(value)
                  ),
                  params=[text],
                )
                .get_name("expiry")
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
          ignore(
            tx.execute(
              "UPDATE pipeline_artifact SET state='deleted' WHERE run_id=? AND expires_ms<=?",
              params=[access.run_id, now],
            ),
          )
          guard tx.query_opt(
              "SELECT id FROM pipeline_artifact WHERE kind='artifact' AND run_id=? AND name=? AND state <> 'deleted'",
              params=[access.run_id, name],
            )
            is None else {
            raise @runtime.Conflict(
              "artifact name already exists; use overwrite",
            )
          }
          let count : Int64 = tx
            .query_one(
              "SELECT COUNT(*) AS count FROM pipeline_artifact WHERE kind='artifact' AND run_id=?",
              params=[access.run_id],
            )
            .get_name("count")
          guard count < 500L else {
            raise @domain.BadRequest(message="artifact count quota exceeded")
          }
          let id : Int64 = tx
            .query_one(
              "INSERT INTO pipeline_artifact(repository_id,run_id,attempt_id,name,storage_key,state,created_ms,expires_ms) VALUES(?,?,?,?,?,'pending',?,?) RETURNING id",
              params=[
                access.repository_id,
                access.run_id,
                access.attempt_id,
                name,
                @identity.random_hex(32),
                now,
                expires,
              ],
            )
            .get_name("id")
          self.capture_storage_location(tx, id, false)
          ToJson::to_json(UploadResponse::{
            ok: true,
            signed_upload_url: artifact_capability(tx, access, id, "write", now),
          })
        }
        "ListArtifacts" => {
          let rows = tx.query_all(
            "SELECT *,strftime('%Y-%m-%dT%H:%M:%fZ',created_ms/1000.0,'unixepoch') AS created_iso FROM pipeline_artifact WHERE kind='artifact' AND run_id=? AND state='ready' AND expires_ms>? ORDER BY id",
            params=[access.run_id, now],
          )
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
              (name is None || name == Some((row.get_name("name") : String))) &&
              (
                id is None ||
                id == Some((row.get_name("id") : Int64).to_string())
              )
            })
            .map(row => artifact_wire_row(row)),
          })
        }
        "FinalizeArtifact" => {
          let request : FinalizeArtifact = decode_rpc(payload)
          let name = artifact_name(request.name)
          let size = request.size
          let hash = request.hash
          let row = tx.query_opt(
            "SELECT * FROM pipeline_artifact WHERE kind='artifact' AND run_id=? AND attempt_id=? AND name=? AND state IN ('uploaded','ready') AND expires_ms>?",
            params=[access.run_id, access.attempt_id, name, now],
          )
          guard row is Some(row) &&
            size == (row.get_name("size") : Int64).to_string() &&
            hash == (row.get_name("digest") : String) else {
            raise @domain.BadRequest(
              message="artifact upload is incomplete or digest/size mismatch",
            )
          }
          let id : Int64 = row.get_name("id")
          ignore(
            tx.execute(
              "UPDATE pipeline_artifact SET state='ready' WHERE id=? AND state='uploaded'",
              params=[id],
            ),
          )
          ToJson::to_json(ArtifactResult::{
            ok: true,
            artifact_id: id.to_string(),
          })
        }
        "GetSignedArtifactURL" | "DeleteArtifact" => {
          let request : NamedArtifact = decode_rpc(payload)
          let name = artifact_name(request.name)
          let row = tx.query_opt(
            "SELECT * FROM pipeline_artifact WHERE kind='artifact' AND run_id=? AND name=? AND state='ready' AND expires_ms>?",
            params=[access.run_id, name, now],
          )
          guard row is Some(row) &&
            requested_job ==
            (row.get_name("attempt_id") : @ids.AttemptId).to_string() else {
            raise @domain.NotFound(message="artifact not found")
          }
          let id : Int64 = row.get_name("id")
          if operation == "DeleteArtifact" {
            ignore(
              tx.execute(
                "UPDATE pipeline_artifact SET state='deleted' WHERE id=?",
                params=[id],
              ),
            )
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
  })
}
