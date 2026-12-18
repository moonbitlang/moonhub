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
    ["contents", "id-token", "actions", "pull-requests", "checks"],
    ctx,
  )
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
  }
}

///|
pub fn Job::permissions(self : Job) -> @protocol.JobPermissions {
  @protocol.JobPermissions::decode(
    contents_read=self.contents_read,
    id_token_write=self.id_token_write,
    api_permissions=self.api_permissions,
  ).unwrap()
}

///|
fn Job::limit_permissions(self : Job, parent : Job) -> Job {
  let permissions = self.permissions().intersect(parent.permissions())
  {
    ..self,
    contents_read: permissions.allows(Source),
    id_token_write: permissions.allows(IdTokenWrite),
    api_permissions: permissions.api_mask(),
  }
}

///|
fn runner_labels(
  value : @yaml.Yaml?,
  ctx : String,
) -> Array[String] raise InvalidWorkflow {
  let labels = yaml_as_string_list(value, ctx).map(label => label.to_lower())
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
    if label == "ubuntu-22.04-arm" {
      return ["self-hosted", "linux", "arm64", "ubuntu-22.04"]
    }
    let os = match label {
      "ubuntu-latest" => "linux"
      "windows-2022" | "windows-2025" => "windows"
      other if @environment.selectors.contains(other) ||
        @environment.slim_selectors.contains(other) => "linux"
      _ => raise InvalidWorkflow("\{ctx}: unsupported runner environment")
    }
    // The exact environment remains a required provider capability; it is not
    // an alias for every Linux/Windows image or the controller's host OS.
    return ["self-hosted", os, "x64", label]
  }
  labels
}
