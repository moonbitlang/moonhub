///|
#derive(ToJson(fields(reference(rename="ref"))), FromJson(fields(reference(rename="ref"))))
pub(all) struct SetDependencyGrant {
  kind : String
  target : String
  reference : String
  credential : Nullable[String]?
  version : WriteVersion
  delete : Bool?
}

///|
pub impl WriteRequest for SetDependencyGrant with fn fields() {
  ["kind", "target", "ref", "credential", "version", "delete"]
}

///|
#derive(ToJson)
pub(all) struct SetEnvironment {
  environment_id : ResourceId?
  version : WriteVersion
  reviewers : Array[ResourceId]
}

///|
pub impl @json.FromJson for SetEnvironment with fn from_json(json, path) {
  guard json is Object(fields) &&
    fields.get("version") is Some(version) &&
    fields.get("reviewers") is Some(Array(values)) else {
    raise path.error("expected environment version and reviewers")
  }
  {
    environment_id: fields
    .get("environment_id")
    .map(id => @json.FromJson::from_json(id, path)),
    version: @json.FromJson::from_json(version, path),
    // Only reviewer IDs also accept safe JSON integers.
    reviewers: values.map(value => {
      match value {
        Number(n, ..) if n > 0 && n <= 9007199254740991.0 && n.floor() == n =>
          ResourceId::new(n.to_int64()) catch {
            _ => raise path.error("invalid reviewer ID")
          }
        _ => @json.FromJson::from_json(value, path)
      }
    }),
  }
}

///|
pub impl WriteRequest for SetEnvironment with fn fields() {
  ["environment_id", "version", "reviewers"]
}

///|
pub impl WriteRequest for SetEnvironment with fn validate(self) {
  self.version.0 == 0L || self.environment_id is Some(_)
}

///|
#derive(ToJson, FromJson)
pub(all) struct DeleteEnvironment {
  environment_id : ResourceId
  version : Version
}

///|
pub impl WriteRequest for DeleteEnvironment with fn fields() {
  ["environment_id", "version"]
}

///|
#derive(ToJson, FromJson)
pub(all) struct SetEnvironmentValue {
  environment_id : ResourceId
  version : WriteVersion
  value : Nullable[String]
}

///|
pub impl WriteRequest for SetEnvironmentValue with fn fields() {
  ["environment_id", "version", "value"]
}

///|
pub impl WriteRequest for DeploymentReviewRequest with fn fields() {
  ["environment_id", "policy_version", "decision"]
}

///|
#derive(ToJson, FromJson)
pub(all) struct RepositoryDispatch {
  event_type : String
  client_payload : Map[String, Json]?
  request_id : String?
}

///|
pub impl WriteRequest for RepositoryDispatch with fn fields() {
  ["event_type", "client_payload", "request_id"]
}

///|
#derive(ToJson, FromJson)
pub(all) struct SetSchedule {
  enabled : Bool?
}

///|
pub impl WriteRequest for SetSchedule with fn fields() {
  ["enabled"]
}
