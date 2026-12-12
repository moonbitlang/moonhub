///|
fn read_permissions(
  value : @yaml.Yaml?,
  inherited : (Bool, Bool, Int32),
  ctx : String,
) -> (Bool, Bool, Int32) raise InvalidWorkflow {
  guard value is Some(value) else { return inherited }
  let fields = yaml_as_obj(value, ctx)
  check_fields(
    fields,
    ["contents", "id-token", "actions", "pull-requests", "checks"],
    ctx,
  )
  let contents = match fields.get("contents") {
    None | Some(String("none")) => false
    Some(String("read")) | Some(String("write")) => true
    _ => raise InvalidWorkflow("\{ctx}.contents supports read, write or none")
  }
  let id_token = match fields.get("id-token") {
    None | Some(String("none")) => false
    Some(String("write")) => true
    _ => raise InvalidWorkflow("\{ctx}.id-token supports only write or none")
  }
  let api = (match fields.get("contents") {
      Some(String("write")) => 3
      Some(String("read")) => 1
      _ => 0
    }) +
    (match fields.get("actions") {
      None | Some(String("none")) => 0
      Some(String("read")) => 4
      _ => raise InvalidWorkflow("\{ctx}.actions supports only read or none")
    })
  let api = api +
    (match fields.get("pull-requests") {
      None | Some(String("none")) => 0
      Some(String("write")) => 8
      _ =>
        raise InvalidWorkflow(
          "\{ctx}.pull-requests supports only write or none",
        )
    }) +
    (match fields.get("checks") {
      None | Some(String("none")) => 0
      Some(String("write")) => 16
      _ => raise InvalidWorkflow("\{ctx}.checks supports only write or none")
    })
  (contents, id_token, api)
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
