///|
pub let assignment_version : Int32 = 20

///|
pub fn capabilities(containers~ : Bool) -> Array[String] {
  let supported = [
    "scripts", "actions", "checkout", "moonbit", "oidc", "api", "dependencies", "secrets",
    "reports",
  ]
  if containers {
    supported.push("containers")
  }
  supported
}

///|
pub fn ClaimRequest::valid_capabilities(self : ClaimRequest) -> Bool {
  let known = capabilities(containers=true)
  let seen : Map[String, Bool] = Map([])
  guard self.assignment_version == assignment_version &&
    self.capabilities.length() <= known.length() &&
    self.capabilities.contains("scripts") else {
    return false
  }
  for capability in self.capabilities {
    guard known.contains(capability) && !seen.contains(capability) else {
      return false
    }
    seen[capability] = true
  }
  true
}

///|
pub fn JobPermissions::supported_by(
  self : JobPermissions,
  supported : Array[String],
  actions~ : Bool,
  moonbit~ : Bool,
  secrets~ : Bool,
  dependencies~ : Bool,
  containers~ : Bool,
  reports~ : Bool,
) -> Bool {
  supported.contains("scripts") &&
  (!actions || supported.contains("actions")) &&
  (!moonbit || supported.contains("moonbit")) &&
  (!secrets || supported.contains("secrets")) &&
  (!dependencies || supported.contains("dependencies")) &&
  (!containers || supported.contains("containers")) &&
  (!reports || supported.contains("reports")) &&
  (!self.allows(Source) || supported.contains("checkout")) &&
  (!self.allows(IdTokenWrite) || supported.contains("oidc")) &&
  (self.api_mask() == 0 || supported.contains("api"))
}

///|
pub fn JobPlan::supported_by(self : JobPlan, supported : Array[String]) -> Bool {
  self.permissions.supported_by(
    supported,
    actions=self.actions_runtime,
    moonbit=self.steps.any(step => step.kind is SetupMoonBit(_)),
    secrets=self.steps.any(step => !step.secret_env.is_empty()),
    dependencies=self.dependencies == RepositoryGrants,
    containers=self.context.container_plan is Some(_),
    reports=self.reports,
  )
}
