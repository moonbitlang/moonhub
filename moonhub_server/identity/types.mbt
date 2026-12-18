///|
pub(all) struct RootUserConfig {
  name_key : String
  initial_password : String
}

///|
pub struct LoginResult {
  token : String
  invitation : InvitationLogin?
}

///|
pub struct InvitationLogin {
  id : Int64
}

///|
pub using @queries {type InvitationSession}

///|
pub using @queries {type TeamSummary}

///|
pub using @queries {type TeamMemberSummary}

///|
pub using @queries {type InvitationSummary}

///|
pub using @queries {type PendingTeamInvitation}
