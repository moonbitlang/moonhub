///|
#derive(ToJson, FromJson)
pub(all) struct EnvironmentVariable {
  name : String
  value : String
  version : Version
}

///|
#derive(ToJson, FromJson)
pub(all) struct DeploymentEnvironment {
  id : ResourceId
  name : String
  version : Version
  reviewers : Array[UserSummary]
  variables : Array[EnvironmentVariable]
  secrets : Map[String, Version]
}

///|
#derive(ToJson, FromJson)
pub(all) struct DeploymentReviewRequest {
  environment_id : ResourceId
  policy_version : Version
  decision : String
}
