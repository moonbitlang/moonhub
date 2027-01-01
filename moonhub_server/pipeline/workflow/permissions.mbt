///|
fn read_permissions(
  value : @yaml.Yaml?,
  inherited : @protocol.JobPermissions,
  ctx : String,
) -> @protocol.JobPermissions raise InvalidWorkflow {
  guard value is Some(value) else { return inherited }
  let fields = yaml_as_obj(value, ctx)
  check_fields(
    fields,
    [
      "contents", "id-token", "actions", "pull-requests", "checks", "artifact-metadata",
      "attestations", "code-quality", "copilot-requests", "deployments", "discussions",
      "drives", "issues", "models", "packages", "pages", "repository-projects", "security-events",
      "statuses", "vulnerability-alerts",
    ],
    ctx,
  )
  for
    scope in [
      "artifact-metadata", "attestations", "code-quality", "copilot-requests", "deployments",
      "discussions", "drives", "issues", "models", "pages", "repository-projects",
      "security-events", "statuses", "vulnerability-alerts",
    ] {
    match fields.get(scope) {
      None | Some(String("none")) => ()
      Some(_) =>
        raise InvalidWorkflow("\{ctx}.\{scope} supports only none in MoonHub")
    }
  }
  let contents : @protocol.ContentsPermission = match fields.get("contents") {
    None | Some(String("none")) => Denied
    Some(String("read")) => Read
    Some(String("write")) => Write
    _ => raise InvalidWorkflow("\{ctx}.contents supports read, write or none")
  }
  let id_token = match fields.get("id-token") {
    None | Some(String("none")) => false
    Some(String("write")) => true
    _ => raise InvalidWorkflow("\{ctx}.id-token supports only write or none")
  }
  {
    contents,
    id_token_write: id_token,
    actions_read: match fields.get("actions") {
      None | Some(String("none")) => false
      Some(String("read")) => true
      _ => raise InvalidWorkflow("\{ctx}.actions supports only read or none")
    },
    pull_requests_write: match fields.get("pull-requests") {
      None | Some(String("none")) => false
      Some(String("write")) => true
      _ =>
        raise InvalidWorkflow(
          "\{ctx}.pull-requests supports only write or none",
        )
    },
    checks_write: match fields.get("checks") {
      None | Some(String("none")) => false
      Some(String("write")) => true
      _ => raise InvalidWorkflow("\{ctx}.checks supports only write or none")
    },
    packages_write: match fields.get("packages") {
      None | Some(String("none")) => false
      Some(String("write")) => true
      _ => raise InvalidWorkflow("\{ctx}.packages supports only write or none")
    },
  }
}

///|
pub fn Job::dependency_access(self : Job) -> @protocol.DependencyAccess {
  if self.permissions.requires_dependencies(self.steps.map(step => step.kind)) {
    RepositoryGrants
  } else {
    Denied
  }
}

///|
fn Job::limit_permissions(self : Job, parent : Job) -> Job {
  { ..self, permissions: self.permissions.intersect(parent.permissions), }
}

///|
fn runner_labels(
  value : @yaml.Yaml?,
  ctx : String,
) -> Array[String] raise InvalidWorkflow {
  let labels = yaml_as_string_list(value, ctx).map(label => label.to_lower())
  validate_runner_selectors(labels, ctx)
  if !labels.contains("self-hosted") && labels.length() == 1 {
    // Resolve hosted aliases once while creating the immutable job definition.
    // Existing snapshots and reruns retain the concrete environment label.
    let label = if labels[0] == "windows-latest" {
      "windows-2025"
    } else {
      labels[0]
    }
    if ["macos-latest", "macos-14", "macos-15"].contains(label) {
      return ["self-hosted", "macos", "arm64", label]
    }
    let os = match label {
      "ubuntu-latest" => "linux"
      "windows-2025" => "windows"
      other if @environment.selectors.contains(other) => "linux"
      _ => raise InvalidWorkflow("\{ctx}: unsupported runner environment")
    }
    // The exact environment remains a required provider capability; it is not
    // an alias for every Linux/Windows image or the controller's host OS.
    return ["self-hosted", os, "x64", label]
  }
  labels
}

///|
fn validate_runner_selectors(
  labels : Array[String],
  ctx : String,
) -> Unit raise InvalidWorkflow {
  if labels.any(label => label.has_suffix("-slim")) {
    raise InvalidWorkflow(
      "\{ctx}: -slim runner selectors were removed; use the matching regular Ubuntu or Debian VM label",
    )
  }
  if labels.any(label => ["ubuntu-22.04", "ubuntu-22.04-arm"].contains(label)) {
    raise InvalidWorkflow(
      "\{ctx}: Ubuntu 22.04 runner selectors were retired; use ubuntu-24.04",
    )
  }
  if labels.contains("windows-2022") {
    raise InvalidWorkflow(
      "\{ctx}: Windows Server 2022 runner selectors were retired; use windows-2025",
    )
  }
}
