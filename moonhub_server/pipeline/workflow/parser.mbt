// Adapted from mizchi/actrun src/parser.mbt and src/lowering.mbt, Apache-2.0.
// Modified to use the independent YAML parser and reject unsupported semantics.

///|
fn yaml_as_obj(
  value : @yaml.Yaml,
  ctx : String,
) -> Map[String, @yaml.Yaml] raise InvalidWorkflow {
  match value {
    Map(fields) => fields
    _ => raise InvalidWorkflow("\{ctx} must be a mapping")
  }
}

///|
fn check_fields(
  fields : Map[String, @yaml.Yaml],
  allowed : Array[String],
  ctx : String,
) -> Unit raise InvalidWorkflow {
  for key, _ in fields {
    guard allowed.contains(key) else {
      raise InvalidWorkflow("\{ctx}.\{key} is not supported")
    }
  }
}

///|
fn yaml_as_optional_string(
  value : @yaml.Yaml?,
  ctx : String,
) -> String? raise InvalidWorkflow {
  match value {
    None => None
    Some(String(text)) => {
      guard !text.contains("${{") else {
        raise InvalidWorkflow("\{ctx}: expressions are not supported")
      }
      Some(text)
    }
    _ => raise InvalidWorkflow("\{ctx} must be a string")
  }
}

///|
fn schema_string(
  value : @yaml.Yaml?,
  ctx : String,
) -> String? raise InvalidWorkflow {
  match value {
    None => None
    Some(Null) => Some("")
    Some(Boolean(value)) => Some(value.to_string())
    Some(Integer(value)) => Some(value.to_string())
    Some(Real(_, repr~)) => Some(repr)
    Some(String(text)) => Some(text)
    _ => raise InvalidWorkflow("\{ctx} must be a scalar string value")
  }
}

///|
fn required_string(
  value : @yaml.Yaml?,
  ctx : String,
) -> String raise InvalidWorkflow {
  let text = yaml_as_optional_string(value, ctx).unwrap_or("")
  guard !text.trim().is_empty() else {
    raise InvalidWorkflow("\{ctx} must be a nonempty string")
  }
  text
}

///|
fn yaml_as_string_list(
  value : @yaml.Yaml?,
  ctx : String,
) -> Array[String] raise InvalidWorkflow {
  match value {
    None => []
    Some(String(_)) => [required_string(value, ctx)]
    Some(Array(items)) => {
      let result : Array[String] = []
      for item in items {
        let text = required_string(Some(item), ctx)
        guard !result.contains(text) else {
          raise InvalidWorkflow("\{ctx} contains a duplicate value")
        }
        result.push(text)
      }
      result
    }
    _ => raise InvalidWorkflow("\{ctx} must be a string or list of strings")
  }
}

///|
fn valid_identifier(value : String) -> Bool {
  !value.is_empty() &&
  value.length() <= 100 &&
  value
  .iter()
  .all(ch => {
    ch.is_ascii_alphabetic() || ch.is_ascii_digit() || ch == '_' || ch == '-'
  }) &&
  value.get_char(0) is Some(ch) &&
  (ch.is_ascii_alphabetic() || ch == '_')
}

///|
fn yaml_to_string_map(
  value : @yaml.Yaml?,
  ctx : String,
) -> Map[String, String] raise InvalidWorkflow {
  let result : Map[String, String] = Map([])
  guard value is Some(value) else { return result }
  let fields = yaml_as_obj(value, ctx)
  guard fields.length() <= 100 else {
    raise InvalidWorkflow("\{ctx} exceeds 100 variables")
  }
  for key, value in fields {
    guard valid_identifier(key) &&
      !key.contains("-") &&
      !key.to_upper().has_prefix("MOONHUB_") &&
      !key.to_upper().has_prefix("GITHUB_") &&
      !key.to_upper().has_prefix("RUNNER_") &&
      !key.to_upper().has_prefix("LD_") &&
      !key.to_upper().has_prefix("DYLD_") &&
      ![
        "BASH_ENV", "ENV", "SHELLOPTS", "BASHOPTS", "NODE_OPTIONS", "ACTIONS_RUNTIME_TOKEN",
        "ACTIONS_RESULTS_URL", "ACTIONS_RUNTIME_URL", "ACTIONS_CACHE_URL", "ACTIONS_CACHE_SERVICE_V2",
        "ACTIONS_CACHE_MODE", "ACTIONS_ID_TOKEN_REQUEST_URL", "ACTIONS_ID_TOKEN_REQUEST_TOKEN",
      ].contains(key.to_upper()) else {
      raise InvalidWorkflow("\{ctx}.\{key}: invalid or reserved variable name")
    }
    result[key] = match value {
      String(text) => {
        if secret_reference(text) is None {
          validate_template(text, "\{ctx}.\{key}")
        }
        text
      }
      Integer(n) => n.to_string()
      Boolean(b) => if b { "true" } else { "false" }
      Real(_, repr~) => repr
      _ => raise InvalidWorkflow("\{ctx}.\{key} must be a scalar value")
    }
  }
  result
}

///|
fn merge_env(
  base : Map[String, String],
  overlay : Map[String, String],
  windows~ : Bool = false,
) -> Map[String, String] raise InvalidWorkflow {
  let result : Map[String, String] = Map([])
  for layer in [base, overlay] {
    let seen : Map[String, Bool] = Map([])
    for key, value in layer {
      let key = if windows { key.to_upper() } else { key }
      guard !seen.contains(key) else {
        raise InvalidWorkflow(
          "Windows environment names must be unique ignoring case",
        )
      }
      seen[key] = true
      result[key] = value
    }
  }
  result
}

///|
fn inherit_defaults(base : RunDefaults, overlay : RunDefaults) -> RunDefaults {
  {
    shell: if overlay.shell is Some(_) {
      overlay.shell
    } else {
      base.shell
    },
    working_directory: if overlay.working_directory is Some(_) {
      overlay.working_directory
    } else if overlay.working_directory_template is Some(_) {
      None
    } else {
      base.working_directory
    },
    working_directory_template: if overlay.working_directory is Some(_) {
      None
    } else if overlay.working_directory_template is Some(_) {
      overlay.working_directory_template
    } else {
      base.working_directory_template
    },
  }
}

///|
fn parse_shell(
  value : @yaml.Yaml?,
  ctx : String,
) -> String? raise InvalidWorkflow {
  let shell = yaml_as_optional_string(value, ctx)
  guard shell is None ||
    shell == Some("bash") ||
    shell == Some("sh") ||
    shell == Some("pwsh") ||
    shell == Some("cmd") else {
    raise InvalidWorkflow("\{ctx} supports only bash, sh, pwsh and cmd")
  }
  shell
}

///|
fn parse_directory(
  value : @yaml.Yaml?,
  ctx : String,
) -> String? raise InvalidWorkflow {
  let directory = yaml_as_optional_string(value, ctx)
  if directory is Some(path) {
    validate_directory(path, ctx)
  }
  directory
}

///|
fn validate_directory(
  path : String,
  ctx : String,
) -> Unit raise InvalidWorkflow {
  guard !path.is_empty() &&
    path.length() <= 512 &&
    !path.has_prefix("/") &&
    !path.contains("\\") &&
    !path.contains(":") &&
    path.iter().all(ch => ch.to_int() >= 32 && ch.to_int() != 127) &&
    path.split("/").all(part => !part.is_empty() && part != "..") else {
    raise InvalidWorkflow(
      "\{ctx} must be a relative workspace path without '..'",
    )
  }
}

///|
fn parse_run_defaults(
  value : @yaml.Yaml?,
  ctx : String,
  allow_expressions~ : Bool = false,
) -> RunDefaults raise InvalidWorkflow {
  guard value is Some(value) else {
    return {
      shell: None,
      working_directory: None,
      working_directory_template: None,
    }
  }
  let defaults = yaml_as_obj(value, ctx)
  check_fields(defaults, ["run"], ctx)
  guard defaults.get("run") is Some(value) else {
    return {
      shell: None,
      working_directory: None,
      working_directory_template: None,
    }
  }
  let fields = yaml_as_obj(value, "\{ctx}.run")
  check_fields(fields, ["shell", "working-directory"], "\{ctx}.run")
  let directory = fields.get("working-directory")
  match directory {
    Some(String(text)) if text.contains("${{") => {
      guard allow_expressions else {
        raise InvalidWorkflow(
          "\{ctx}.run.working-directory does not support expressions",
        )
      }
      ignore(
        schedule_template(
          text,
          validation_context(JobPolicy),
          validate_output=true,
        ),
      )
      {
        shell: parse_shell(fields.get("shell"), "\{ctx}.run.shell"),
        working_directory: None,
        working_directory_template: Some(text),
      }
    }
    _ =>
      {
        shell: parse_shell(fields.get("shell"), "\{ctx}.run.shell"),
        working_directory: parse_directory(
          directory,
          "\{ctx}.run.working-directory",
        ),
        working_directory_template: None,
      }
  }
}

///|
fn parse_job(
  id : String,
  value : @yaml.Yaml,
  workflow_env : Map[String, String],
  defaults : RunDefaults,
  permissions : @protocol.JobPermissions,
  available~ : Map[String, Json] = Map([]),
) -> Job raise InvalidWorkflow {
  guard valid_identifier(id) else {
    raise InvalidWorkflow("invalid job id: \{id}")
  }
  let ctx = "jobs.\{id}"
  let fields = yaml_as_obj(value, ctx)
  check_fields(
    fields,
    [
      "name", "runs-on", "needs", "env", "defaults", "timeout-minutes", "steps",
      "permissions", "if", "outputs", "continue-on-error", "concurrency", "environment",
      "container", "services", "strategy", "fail-fast", "max-parallel",
    ],
    ctx,
  )
  let containers = parse_containers(fields)
  let needs = yaml_as_string_list(fields.get("needs"), "\{ctx}.needs")
  if fields.get("strategy") is None {
    for key in ["fail-fast", "max-parallel"] {
      guard fields.get(key) is None else {
        raise InvalidWorkflow("\{ctx}.\{key} requires a static matrix")
      }
    }
  }
  let scheduled : Array[ScheduledField] = []
  fn display_name(
    value : @yaml.Yaml?,
    fallback : String,
    ctx : String,
    step : Int32?,
  ) -> String raise InvalidWorkflow {
    let name = schema_string(value, ctx).unwrap_or(fallback)
    guard name.contains("${{") else { return name }
    if template_ready(name, needs, available) {
      return scheduling_template(name, available, extended=true)
    }
    scheduled.push(
      if step is Some(i) {
        StepName(i, name)
      } else {
        JobName(name)
      },
    )
    fallback
  }
  fn timeout(
    value : @yaml.Yaml?,
    ctx : String,
    step : Int32?,
  ) -> Int32? raise InvalidWorkflow {
    match value {
      None => None
      Some(Integer(_) | Real(_, ..) as number) =>
        Some(timeout_value(yaml_snapshot(number), ctx))
      Some(String(text)) if whole_scheduling_expression(text) => {
        if template_ready(text, needs, available) {
          return Some(scheduled_timeout(text, available, ctx))
        }
        scheduled.push(
          if step is Some(i) {
            StepTimeout(i, text)
          } else {
            JobTimeout(text)
          },
        )
        None
      }
      _ => raise InvalidWorkflow("\{ctx} must be an integer between 1 and 360")
    }
  }
  let name = display_name(fields.get("name"), id, "\{ctx}.name", None)
  let timeout_minutes = timeout(
    fields.get("timeout-minutes"),
    "\{ctx}.timeout-minutes",
    None,
  ).unwrap_or(360)
  let (deployment_environment, deployment_url) = parse_deployment_environment(
    fields.get("environment"),
  )
  let (runner_group, selector) = match fields.get("runs-on") {
    Some(Map(selector)) => {
      check_fields(selector, ["group", "labels"], "\{ctx}.runs-on")
      let group = required_string(selector.get("group"), "\{ctx}.runs-on.group").to_lower()
      guard valid_identifier(group) && group.length() <= 64 else {
        raise InvalidWorkflow("invalid runner group name")
      }
      (group, selector.get("labels").unwrap_or(@yaml.String("self-hosted")))
    }
    Some(value) => ("", value)
    None => ("", @yaml.Array([]))
  }
  let runs_on = if runner_group.is_empty() {
    runner_labels(Some(selector), "\{ctx}.runs-on")
  } else {
    let labels = yaml_as_string_list(Some(selector), "\{ctx}.runs-on.labels").map(label => {
        label.to_lower()
      },
    )
    if !labels.contains("self-hosted") {
      labels.push("self-hosted")
    }
    labels
  }
  guard runs_on.contains("self-hosted") &&
    runs_on.length() <= 8 &&
    runs_on.all(label => {
      !label.is_empty() &&
      label.length() <= 64 &&
      label
      .iter()
      .all(ch => {
        ch.is_ascii_alphabetic() ||
        ch.is_ascii_digit() ||
        ch == '-' ||
        ch == '_' ||
        ch == '.'
      })
    }) &&
    ["linux", "windows", "macos"].filter(os => runs_on.contains(os)).length() <=
    1 else {
    raise InvalidWorkflow(
      "\{ctx}.runs-on requires self-hosted Linux, Windows or macOS runner labels",
    )
  }
  let unique_labels : Map[String, Bool] = Map([])
  for label in runs_on {
    guard !unique_labels.contains(label) else {
      raise InvalidWorkflow("\{ctx}.runs-on contains a duplicate label")
    }
    unique_labels[label] = true
  }
  let env = merge_env(
    workflow_env,
    yaml_to_string_map(fields.get("env"), "\{ctx}.env"),
    windows=runs_on.contains("windows"),
  )
  let job_defaults = inherit_defaults(
    defaults,
    parse_run_defaults(
      fields.get("defaults"),
      "\{ctx}.defaults",
      allow_expressions=true,
    ),
  )
  guard fields.get("steps") is Some(Array(items)) &&
    !items.is_empty() &&
    items.length() <= 64 else {
    raise InvalidWorkflow("\{ctx}.steps requires between 1 and 64 steps")
  }
  let steps : Array[Step] = []
  let step_ids : Map[String, Bool] = Map([])
  for index, value in items {
    let ctx = "\{ctx}.steps[\{index}]"
    let fields = yaml_as_obj(value, ctx)
    check_fields(
      fields,
      [
        "id", "name", "run", "uses", "with", "env", "shell", "working-directory",
        "timeout-minutes", "if", "continue-on-error",
      ],
      ctx,
    )
    let step_id = yaml_as_optional_string(fields.get("id"), "\{ctx}.id").unwrap_or(
      "step_\{index + 1}",
    )
    guard valid_identifier(step_id) && !step_ids.contains(step_id) else {
      raise InvalidWorkflow("\{ctx}: invalid or duplicate step id")
    }
    step_ids[step_id] = true
    let run = template_string(fields.get("run"), "\{ctx}.run")
    let uses = yaml_as_optional_string(fields.get("uses"), "\{ctx}.uses")
    guard (run is Some(_) && uses is None) || (run is None && uses is Some(_)) else {
      raise InvalidWorkflow("\{ctx} requires exactly one of run or uses")
    }
    let remote = uses is Some(action) && !action.has_prefix("moonhub/")
    if remote &&
      uses.unwrap().has_prefix("actions/checkout@") &&
      steps.any(step => step.kind is Checkout) {
      raise InvalidWorkflow(
        "each job supports only one checkout step when using built-in checkout",
      )
    }
    let inputs : Map[String, @protocol.StepValue] = Map([])
    let kind : @protocol.StepKind = if remote {
      let action = uses.unwrap()
      let reference = @actions.parse_reference(action) catch {
        @actions.InvalidAction(message) =>
          raise InvalidWorkflow("\{ctx}.uses: \{message}")
      }
      check_fields(
        fields,
        [
          "id", "name", "uses", "with", "env", "timeout-minutes", "if", "continue-on-error",
        ],
        ctx,
      )
      let values = if fields.get("with") is Some(value) {
        yaml_as_obj(value, "\{ctx}.with")
      } else {
        Map([])
      }
      guard values.length() <= 100 else {
        raise InvalidWorkflow("too many action inputs")
      }
      let seen : Map[String, Bool] = Map([])
      for key, value in values {
        guard @actions.valid_input_name(key) && !seen.contains(key.to_upper()) else {
          raise InvalidWorkflow("\{ctx}.with: invalid or duplicate input name")
        }
        seen[key.to_upper()] = true
        let value = match value {
          String(text) => text
          Integer(n) => n.to_string()
          Boolean(b) => if b { "true" } else { "false" }
          Real(_, repr~) => repr
          _ => raise InvalidWorkflow("\{ctx}.with.\{key} must be a scalar")
        }
        if secret_reference(value) is Some(secret) {
          inputs[key] = Secret(secret)
        } else {
          validate_template(value, "\{ctx}.with.\{key}")
          inputs[key] = if runtime_template(value) {
            Template(value)
          } else {
            Literal(value)
          }
        }
      }
      Action({ reference, inputs, })
    } else if uses == Some("moonhub/setup-moonbit@v1") {
      check_fields(
        fields,
        ["id", "name", "uses", "with", "timeout-minutes"],
        ctx,
      )
      let inputs = if fields.get("with") is Some(value) {
        yaml_as_obj(value, "\{ctx}.with")
      } else {
        Map([])
      }
      check_fields(inputs, ["version"], "\{ctx}.with")
      let requested = yaml_as_optional_string(
        inputs.get("version"),
        "\{ctx}.with.version",
      ).unwrap_or("latest")
      let version = match requested {
        "stable" => "latest"
        "bleeding" => "nightly"
        value => value
      }
      guard @protocol.MoonBitVersion::parse(version) is Some(parsed) else {
        raise InvalidWorkflow(
          "\{ctx}.with.version must be latest, stable, nightly, bleeding, pre-release or a literal MoonBit version",
        )
      }
      SetupMoonBit(parsed)
    } else if uses is Some(_) {
      guard uses == Some("moonhub/checkout@v1") else {
        raise InvalidWorkflow("unsupported built-in MoonHub action")
      }
      guard !steps.any(step => step.kind.is_checkout()) else {
        raise InvalidWorkflow("each job supports only one checkout step")
      }
      check_fields(fields, ["id", "name", "uses", "timeout-minutes"], ctx)
      Checkout
    } else {
      check_fields(
        fields,
        [
          "id", "name", "run", "env", "shell", "working-directory", "timeout-minutes",
          "if", "continue-on-error",
        ],
        ctx,
      )
      guard !run.unwrap_or("").trim().is_empty() else {
        raise InvalidWorkflow("\{ctx}.run requires a nonempty string")
      }
      let directory = match fields.get("working-directory") {
        Some(String(text)) if text.contains("${{") =>
          if template_ready(text, needs, available) {
            let path = scheduling_template(text, available, extended=true)
            validate_directory(path, "\{ctx}.working-directory")
            Some(path)
          } else {
            scheduled.push(Directory(index, text))
            None
          }
        None =>
          match job_defaults.working_directory_template {
            Some(text) if template_ready(text, needs, available) => {
              let path = scheduling_template(text, available, extended=true)
              validate_directory(path, "\{ctx}.working-directory")
              Some(path)
            }
            Some(text) => {
              scheduled.push(Directory(index, text))
              None
            }
            None => parse_directory(None, "\{ctx}.working-directory")
          }
        value => parse_directory(value, "\{ctx}.working-directory")
      }
      let step_defaults = inherit_defaults(job_defaults, {
        shell: parse_shell(fields.get("shell"), "\{ctx}.shell"),
        working_directory: directory,
        working_directory_template: None,
      })
      Run({
        run: run.unwrap(),
        shell: step_defaults.shell.unwrap_or(""),
        working_directory: step_defaults.working_directory.unwrap_or("."),
      })
    }
    let explicit_env = if uses is Some(_) && !remote {
      Map([])
    } else {
      merge_env(
        Map([]),
        yaml_to_string_map(fields.get("env"), "\{ctx}.env"),
        windows=runs_on.contains("windows"),
      )
    }
    let step_env = if uses is Some(_) && !remote {
      Map([])
    } else {
      merge_env(env, explicit_env, windows=runs_on.contains("windows"))
    }
    let bindings : Map[String, @protocol.EnvBinding] = Map([])
    for name, value in step_env {
      let entry : @protocol.StepValue = if secret_reference(value)
        is Some(secret) {
        Secret(secret)
      } else if runtime_template(value) {
        Template(value)
      } else {
        Literal(value)
      }
      bindings[name] = if explicit_env.contains(name) {
        Override(entry)
      } else {
        Inherited(entry)
      }
    }
    fn expression(field : String) -> String? raise InvalidWorkflow {
      if fields.get(field) is Some(value) {
        let text = match value {
          String(text) => text
          Boolean(value) => value.to_string()
          _ =>
            raise InvalidWorkflow(
              "\{ctx}.\{field} requires a boolean or expression",
            )
        }
        validate_template(
          if text.contains("${{") {
            text
          } else {
            "${{" + text + "}}"
          },
          "\{ctx}.\{field}",
        )
        Some(text)
      } else {
        None
      }
    }
    if kind is Action(action) {
      for name, _ in action.inputs {
        guard !step_env.contains(@actions.input_env(name)) else {
          raise InvalidWorkflow(
            "action input conflicts with an environment variable",
          )
        }
      }
    }
    steps.push({
      id: step_id,
      name: display_name(
        fields.get("name"),
        step_id,
        "\{ctx}.name",
        Some(index),
      ),
      kind,
      settings: {
        bindings,
        condition: expression("if"),
        continue_on_error: expression("continue-on-error"),
      },
      timeout_minutes: timeout(
        fields.get("timeout-minutes"),
        "\{ctx}.timeout-minutes",
        Some(index),
      ),
    })
  }
  let permissions = read_permissions(
    fields.get("permissions"),
    permissions,
    "\{ctx}.permissions",
  )
  let outputs = parse_job_outputs(fields.get("outputs"))
  {
    scheduled_fields: if scheduled.is_empty() {
      None
    } else {
      Some(scheduled)
    },
    continue_on_error: parse_job_policy(fields.get("continue-on-error"), needs),
    concurrency: parse_concurrency(fields.get("concurrency"), job=true),
    dynamic_matrix: None,
    reusable_call: None,
    call_inputs: None,
    context_prefix: "",
    deployment_environment,
    deployment_url,
    reports: true,
    containers: if containers is None &&
      (
        runs_on.contains("linux-ci") ||
        steps.any(step => step.kind is Action({ reference: Docker(_), .. }))
      ) {
      Some({ job: None, services: Map([]), })
    } else {
      containers
    },
    id,
    name,
    needs,
    condition: parse_job_condition(fields.get("if"), needs),
    outputs,
    runs_on,
    runner_group,
    matrix: Map([]),
    strategy: Default::default(),
    matrix_group: "",
    fail_fast: false,
    max_parallel: 256,
    permissions,
    timeout_minutes,
    steps,
  }
}

///|
pub fn parse(
  source : String,
  jobs~ : Array[String] = [],
  reusable~ : Map[String, String] = Map([]),
) -> Workflow raise InvalidWorkflow {
  parse_definition(source, jobs, reusable, [], [0, 0])
}

///|
fn parse_definition(
  source : String,
  jobs : Array[String],
  reusable : Map[String, String],
  stack : Array[String],
  budget : Array[Int32],
) -> Workflow raise InvalidWorkflow {
  let fields = yaml_as_obj(read_yaml(source), "workflow")
  check_fields(
    fields,
    [
      "name", "description", "run-name", "on", "env", "defaults", "jobs", "permissions",
      "concurrency",
    ],
    "workflow",
  )
  if schema_string(fields.get("description"), "description") is Some(text) {
    guard !text.contains("${{") else {
      raise InvalidWorkflow("description: expressions are not supported")
    }
  }
  ignore(parse_trigger(fields.get("on")))
  let env = yaml_to_string_map(fields.get("env"), "env")
  let defaults = parse_run_defaults(
    fields.get("defaults"),
    "defaults",
    allow_expressions=true,
  )
  let permissions = read_permissions(
    fields.get("permissions"),
    {
      contents: SourceOnly,
      actions_read: false,
      pull_requests_write: false,
      checks_write: false,
      id_token_write: false,
    },
    "permissions",
  )
  guard fields.get("jobs") is Some(value) else {
    raise InvalidWorkflow("jobs is required")
  }
  let fields_jobs = yaml_as_obj(value, "jobs")
  let selected = selected_job_closure(fields_jobs, jobs)
  let jobs : Array[Job] = []
  let mut step_count = 0
  let mut plan_bytes = 0
  for id, value in fields_jobs {
    if !selected.is_empty() && !selected.contains(id) {
      continue
    }
    let expanded = if yaml_as_obj(value, "job").contains("uses") {
      [parse_reusable_job(id, value, permissions, reusable, stack, budget)]
    } else {
      expand_job(
        id,
        value,
        env,
        defaults,
        permissions,
        remaining_jobs=256 - jobs.length(),
        remaining_steps=4096 - step_count,
        remaining_bytes=1048576 - plan_bytes,
      )
    }
    let expanded = match selected.get(id) {
      Some({ all, exact, }) if !exact.is_empty() => {
        for key in exact {
          guard expanded.any(job => job.id == key) else {
            raise InvalidWorkflow("unknown or non-static matrix job: " + key)
          }
        }
        if all {
          expanded
        } else {
          expanded.filter(job => exact.contains(job.id))
        }
      }
      _ => expanded
    }
    for job in expanded {
      if job.reusable_call is None && job.dynamic_matrix is None {
        budget[0] += 1
        budget[1] += job.steps.length()
        guard budget[0] <= 256 && budget[1] <= 4096 else {
          raise InvalidWorkflow(
            "reusable workflow closure exceeds 256 jobs or 4096 steps",
          )
        }
      }
      plan_bytes += @utf8.encode(ToJson::to_json(job).stringify()).length()
      guard plan_bytes <= 1048576 else {
        raise InvalidWorkflow("normalized workflow exceeds 1 MiB")
      }
      step_count += job.steps.length()
      jobs.push(job)
    }
  }
  guard step_count <= 4096 && jobs.length() <= 256 else {
    raise InvalidWorkflow("expanded workflow exceeds 256 jobs or 4096 steps")
  }
  let expanded = jobs.map(job => {
    let needs : Array[String] = []
    let logical_id = if job.matrix_group.is_empty() {
      job.id
    } else {
      job.matrix_group
    }
    for need in job.needs {
      guard need != logical_id && fields_jobs.contains(need) else {
        raise InvalidWorkflow(
          "jobs." +
          logical_id +
          ".needs references an unknown job or itself: " +
          need,
        )
      }
      for candidate in jobs {
        if candidate.id == need || candidate.matrix_group == need {
          needs.push(candidate.id)
        }
      }
    }
    { ..job, needs, }
  })
  let jobs = expanded
  let visited : Map[String, Bool] = Map([])
  while visited.length() < jobs.length() {
    let before = visited.length()
    for job in jobs {
      if job.needs.all(need => visited.contains(need)) {
        visited[job.id] = true
      }
    }
    guard visited.length() > before else {
      raise InvalidWorkflow("job dependency cycle")
    }
  }
  let workflow : Workflow = {
    run_name: schema_string(fields.get("run-name"), "run-name").unwrap_or(""),
    name: schema_string(fields.get("name"), "name").unwrap_or(""),
    concurrency: parse_concurrency(fields.get("concurrency")),
    jobs,
  }
  if !workflow.run_name.is_empty() {
    ignore(
      schedule_template(
        workflow.run_name,
        validation_context(WorkflowPolicy),
        validate_output=true,
      ),
    )
  }
  guard @utf8.encode(ToJson::to_json(workflow).stringify()).length() <= 1048576 else {
    raise InvalidWorkflow("normalized workflow exceeds 1 MiB")
  }
  workflow
}
