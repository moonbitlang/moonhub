///|
pub fn branch_rule_json(rule : @collaboration.BranchRule) -> Json {
  {
    "branch": rule.branch,
    "required_approvals": rule.required_approvals.to_string(),
    "allow_self_approval": rule.allow_self_approval,
    "required_checks": rule.checks,
  }
}

///|
pub fn branch_rule_requirements(
  fields : Map[String, Json],
) -> (Int64, Bool, Array[String]) raise {
  let approvals = match fields.get("required_approvals") {
    Some(String("0")) => 0L
    Some(String("1")) => 1L
    _ =>
      raise @domain.BadRequest(
        message="required_approvals must be the string 0 or 1",
      )
  }
  guard fields.get("allow_self_approval") is Some(True | False as self_approval) else {
    raise @domain.BadRequest(message="allow_self_approval must be a boolean")
  }
  guard fields.get("required_checks") is Some(Array(values)) else {
    raise @domain.BadRequest(
      message="required_checks must be an array of strings",
    )
  }
  let checks = values.map(value => {
    guard value is String(selector) else {
      raise @domain.BadRequest(
        message="required_checks must be an array of strings",
      )
    }
    selector
  })
  (approvals, self_approval is True, checks)
}
