///|
#derive(ToJson)
priv struct ArtifactRun {
  id : Double
  head_sha : String
}

///|
#derive(ToJson)
priv struct ArtifactResponse {
  id : Double
  name : String
  size_in_bytes : Double
  expired : Bool
  digest : String
  url : String
  archive_download_url : String
  created_at : String
  updated_at : String
  expires_at : String
  workflow_run : ArtifactRun
}

///|
fn artifact_json(
  artifact : @results.ArtifactSummary,
  base : String,
) -> ArtifactResponse {
  let url = base + "/actions/artifacts/" + artifact.id.to_string()
  ArtifactResponse::{
    id: artifact.id.to_double(),
    name: artifact.name,
    size_in_bytes: artifact.size.to_double(),
    expired: false,
    digest: artifact.digest,
    url,
    archive_download_url: url + "/zip",
    created_at: artifact.created_at,
    updated_at: artifact.created_at,
    expires_at: artifact.expires_at,
    workflow_run: ArtifactRun::{
      id: artifact.public_run_id.0.to_double(),
      head_sha: artifact.head_sha,
    },
  }
}
