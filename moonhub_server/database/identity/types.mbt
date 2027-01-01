///|
pub(all) struct InvitationSession {
  id : Int64
  name_key : String
  display_name : String
  requires_registration_code : Bool
}

///|
pub(all) struct TeamSummary {
  id : Int64
  organization_id : Int64?
  name_key : String
  display_name : String
  kind : String
  default_repo_permission : String
  role : String?
}

///|
pub(all) struct OrgTeamSummary {
  id : Int64
  organization_id : Int64
  slug : String
  display_name : String
  description : String
  member_count : Int64
  repository_count : Int64
  created_at : String
  updated_at : String
}

///|
pub(all) struct OrgTeamMember {
  user_id : @domain.UserId
  name_key : String
  display_name : String
  email : String?
  role : String
  created_at : String
}

///|
pub(all) struct OrgTeamRepository {
  repository_id : @domain.RepositoryId
  name : String
  visibility : String
  role : String
  created_at : String
}

///|
pub(all) struct RepositoryOrgTeamGrant {
  team_id : Int64
  slug : String
  display_name : String
  role : String
  created_at : String
}

///|
pub(all) struct TeamMemberSummary {
  user_id : @domain.UserId
  name_key : String
  display_name : String
  email : String?
  role : String
}

///|
pub(all) struct InvitationSummary {
  id : Int64
  email : String?
  name_key : String
  display_name : String
  role : String?
  status : String
  for_existing_account : Bool
  email_status : String?
  email_sent_at : String?
  email_last_error : String?
}

///|
pub(all) struct PendingTeamInvitation {
  id : Int64
  team_name_key : String
  team_display_name : String
  role : String
}
