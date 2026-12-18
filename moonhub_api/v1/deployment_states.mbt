///|
#derive(Eq, Debug)
pub(all) enum DeploymentState {
  Pending
  Approved
  Rejected
  Cancelled
}

///|
pub fn DeploymentState::to_string(self : DeploymentState) -> String {
  match self {
    Pending => "pending"
    Approved => "approved"
    Rejected => "rejected"
    Cancelled => "cancelled"
  }
}

///|
pub fn DeploymentState::parse(text : String) -> DeploymentState raise Failure {
  match text {
    "pending" => Pending
    "approved" => Approved
    "rejected" => Rejected
    "cancelled" => Cancelled
    _ => raise Failure::Failure("invalid DeploymentState")
  }
}

///|
pub impl ToJson for DeploymentState with fn to_json(self) {
  Json::string(self.to_string())
}

///|
pub impl @json.FromJson for DeploymentState with fn from_json(json, path) {
  DeploymentState::parse(@json.FromJson::from_json(json, path)) catch {
    _ => raise path.error("invalid DeploymentState")
  }
}

///|
#derive(Eq, Debug)
pub(all) enum ReviewOutcome {
  Approved
  Rejected
  Cancelled
}

///|
pub fn ReviewOutcome::to_string(self : ReviewOutcome) -> String {
  match self {
    Approved => "approved"
    Rejected => "rejected"
    Cancelled => "cancelled"
  }
}

///|
pub fn ReviewOutcome::parse(text : String) -> ReviewOutcome raise Failure {
  match text {
    "approved" => Approved
    "rejected" => Rejected
    "cancelled" => Cancelled
    _ => raise Failure::Failure("invalid ReviewOutcome")
  }
}

///|
pub impl ToJson for ReviewOutcome with fn to_json(self) {
  Json::string(self.to_string())
}

///|
pub impl @json.FromJson for ReviewOutcome with fn from_json(json, path) {
  ReviewOutcome::parse(@json.FromJson::from_json(json, path)) catch {
    _ => raise path.error("invalid ReviewOutcome")
  }
}

///|
#derive(Eq, Debug)
pub(all) enum DeploymentDecision {
  Approved
  Rejected
}

///|
pub fn DeploymentDecision::to_string(self : DeploymentDecision) -> String {
  match self {
    Approved => "approved"
    Rejected => "rejected"
  }
}

///|
pub fn DeploymentDecision::parse(
  text : String,
) -> DeploymentDecision raise Failure {
  match text {
    "approved" => Approved
    "rejected" => Rejected
    _ => raise Failure::Failure("invalid DeploymentDecision")
  }
}

///|
pub impl ToJson for DeploymentDecision with fn to_json(self) {
  Json::string(self.to_string())
}

///|
pub impl @json.FromJson for DeploymentDecision with fn from_json(json, path) {
  DeploymentDecision::parse(@json.FromJson::from_json(json, path)) catch {
    _ => raise path.error("invalid DeploymentDecision")
  }
}
