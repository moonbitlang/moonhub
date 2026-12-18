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
#derive(Eq, Debug)
pub(all) enum ScriptBackend {
  Native
  Node
}

///|
/// A script-only worker can run plain scripts and built-ins. Expressions,
/// action state, reports and runtime credentials require the Node adapter.
pub fn JobPermissions::script_backend(
  self : JobPermissions,
  steps : Array[StepPlan],
  dependencies : DependencyAccess,
  containers~ : @actions.ContainerPlan?,
  reports~ : Bool,
  outputs~ : Map[String, String],
) -> ScriptBackend {
  if reports ||
    !outputs.is_empty() ||
    containers is Some(_) ||
    dependencies == RepositoryGrants ||
    self.allows(IdTokenWrite) ||
    self.api_mask() != 0 ||
    steps.any(step => {
      step.settings.condition is Some(_) ||
      step.settings.continue_on_error is Some(_) ||
      step.settings.bindings
      .values()
      .any(binding => binding.value() is Template(_)) ||
      (match step.kind {
        Action(_) => true
        Run(script) => script.run.contains("${{")
        Checkout | SetupMoonBit(_) => false
      })
    }) {
    Node
  } else {
    Native
  }
}

///|
pub fn JobPlan::script_backend(self : JobPlan) -> ScriptBackend {
  self.permissions.script_backend(
    self.steps,
    self.dependencies,
    containers=self.context.container_plan,
    reports=self.reports,
    outputs=self.outputs,
  )
}

///|
pub fn JobPermissions::supported_by(
  self : JobPermissions,
  supported : Array[String],
  steps : Array[StepPlan],
  dependencies : DependencyAccess,
  containers~ : @actions.ContainerPlan?,
  reports~ : Bool,
  outputs~ : Map[String, String],
) -> Bool {
  supported.contains("scripts") &&
  (
    self.script_backend(steps, dependencies, containers~, reports~, outputs~) ==
    Native ||
    supported.contains("actions")
  ) &&
  (
    !steps.any(step => step.kind is SetupMoonBit(_)) ||
    supported.contains("moonbit")
  ) &&
  (
    !steps.any(step => !step.kind.secret_bindings(step.settings).is_empty()) ||
    supported.contains("secrets")
  ) &&
  (dependencies == Denied || supported.contains("dependencies")) &&
  (containers is None || supported.contains("containers")) &&
  (!reports || supported.contains("reports")) &&
  (
    !(self.allows(Source) || steps.any(step => step.kind is Checkout)) ||
    supported.contains("checkout")
  ) &&
  (!self.allows(IdTokenWrite) || supported.contains("oidc")) &&
  (self.api_mask() == 0 || supported.contains("api"))
}

///|
pub fn JobPlan::supported_by(self : JobPlan, supported : Array[String]) -> Bool {
  self.permissions.supported_by(
    supported,
    self.steps,
    self.dependencies,
    containers=self.context.container_plan,
    reports=self.reports,
    outputs=self.outputs,
  )
}
