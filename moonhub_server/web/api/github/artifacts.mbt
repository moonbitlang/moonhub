///|
fn artifact_json(artifact : @results.ArtifactSummary, base : String) -> Json {
  let url = base + "/actions/artifacts/" + artifact.id.to_string()
  {
    "id": artifact.id.to_double(),
    "name": artifact.name,
    "size_in_bytes": artifact.size.to_double(),
    "expired": false,
    "digest": artifact.digest,
    "url": url,
    "archive_download_url": url + "/zip",
    "created_at": artifact.created_at,
    "updated_at": artifact.created_at,
    "expires_at": artifact.expires_at,
    "workflow_run": {
      "id": artifact.public_run_id.to_double(),
      "head_sha": artifact.head_sha,
    },
  }
}
