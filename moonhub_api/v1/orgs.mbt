///|
#derive(ToJson, FromJson, Eq, Debug)
pub(all) struct OrgSummary {
  id : ResourceId
  name_key : String
  display_name : String
  kind : String
  default_repo_permission : String
  member_count : Count
  repository_count : Count
  role : String?
}

///|
#derive(ToJson, FromJson, Eq, Debug)
pub(all) struct OrgMember {
  user_id : UserId
  name_key : String
  display_name : String
  role : String
}

///|
#derive(ToJson, FromJson, Eq, Debug)
pub(all) struct OrgSecretMetadata {
  name : String
  visibility : String
  repositories : Array[String]
  branch : String
  workflow_path : String
  version : Version
  created_at : String
  updated_at : String
}

///|
#derive(ToJson, FromJson, Eq, Debug)
pub(all) struct SaveOrgSecret {
  value : String?
  version : WriteVersion?
  visibility : String?
  repositories : Array[String]?
  branch : String?
  workflow_path : String?
}

///|
pub impl WriteRequest for SaveOrgSecret with fn fields() {
  ["value", "version", "visibility", "repositories", "branch", "workflow_path"]
}

///|
#derive(ToJson, FromJson, Eq, Debug)
pub(all) struct OrgWebhook {
  id : ResourceId
  url : String
  events : Array[String]
  active : Bool
  version : Version
}

///|
#derive(ToJson, FromJson, Eq, Debug)
pub(all) struct CreateOrgWebhook {
  url : String
  secret : String
  events : Array[String]
  active : Bool?
}

///|
pub impl WriteRequest for CreateOrgWebhook with fn fields() {
  ["url", "secret", "events", "active"]
}

///|
#derive(ToJson, FromJson, Eq, Debug)
pub(all) struct UpdateOrgWebhook {
  version : WriteVersion
  url : String
  secret : String?
  events : Array[String]
  active : Bool?
}

///|
pub impl WriteRequest for UpdateOrgWebhook with fn fields() {
  ["version", "url", "secret", "events", "active"]
}

///|
#derive(ToJson, FromJson, Eq, Debug)
pub(all) struct RepositoryCollaborator {
  username : String
  display_name : String
  role : String
  created_at : String
}

///|
#derive(ToJson, FromJson, Eq, Debug)
pub(all) struct SetCollaborator {
  role : String
}

///|
pub impl WriteRequest for SetCollaborator with fn fields() {
  ["role"]
}

///|
#derive(ToJson, FromJson, Eq, Debug)
pub(all) struct CreateOrg {
  name_key : String
  display_name : String
}

///|
pub impl WriteRequest for CreateOrg with fn fields() {
  ["name_key", "display_name"]
}

///|
#derive(ToJson, FromJson, Eq, Debug)
pub(all) struct UpdateOrg {
  display_name : String?
  default_repo_permission : String?
}

///|
pub impl WriteRequest for UpdateOrg with fn fields() {
  ["display_name", "default_repo_permission"]
}

///|
#derive(ToJson, FromJson, Eq, Debug)
pub(all) struct OrgTeamSummary {
  id : ResourceId
  slug : String
  display_name : String
  description : String
  member_count : Count
  repository_count : Count
  created_at : String
  updated_at : String
}

///|
#derive(ToJson, FromJson, Eq, Debug)
pub(all) struct CreateOrgTeam {
  slug : String
  display_name : String
  description : String?
}

///|
pub impl WriteRequest for CreateOrgTeam with fn fields() {
  ["slug", "display_name", "description"]
}

///|
#derive(ToJson, FromJson, Eq, Debug)
pub(all) struct UpdateOrgTeam {
  slug : String?
  display_name : String?
  description : String?
}

///|
pub impl WriteRequest for UpdateOrgTeam with fn fields() {
  ["slug", "display_name", "description"]
}

///|
#derive(ToJson, FromJson, Eq, Debug)
pub(all) struct OrgTeamMember {
  user_id : UserId
  name_key : String
  display_name : String
  role : String
  created_at : String
}

///|
#derive(ToJson, FromJson, Eq, Debug)
pub(all) struct SetOrgTeamMember {
  role : String?
}

///|
pub impl WriteRequest for SetOrgTeamMember with fn fields() {
  ["role"]
}

///|
#derive(ToJson, FromJson, Eq, Debug)
pub(all) struct OrgTeamRepository {
  repository_id : ResourceId
  name : String
  visibility : String
  role : String
  created_at : String
}

///|
#derive(ToJson, FromJson, Eq, Debug)
pub(all) struct SetOrgTeamRepository {
  role : String
}

///|
pub impl WriteRequest for SetOrgTeamRepository with fn fields() {
  ["role"]
}

///|
#derive(ToJson, FromJson, Eq, Debug)
pub(all) struct UpdateOrgMemberRole {
  role : String
}

///|
pub impl WriteRequest for UpdateOrgMemberRole with fn fields() {
  ["role"]
}

///|
#derive(ToJson, FromJson, Eq, Debug)
pub(all) struct OrgInvitation {
  id : ResourceId
  name_key : String
  display_name : String
  email : String?
  role : String?
  status : String
}

///|
#derive(ToJson, FromJson, Eq, Debug)
pub(all) struct CreateOrgInvitation {
  recipient : String
  role : String?
}

///|
pub impl WriteRequest for CreateOrgInvitation with fn fields() {
  ["recipient", "role"]
}

///|
#derive(ToJson, FromJson, Eq, Debug)
pub(all) struct OrgWebhookDelivery {
  id : ResourceId
  event_id : ResourceId
  kind : String
  status : String
  attempts : Count
  response_code : Count
  error : String
  created_at : String
}
