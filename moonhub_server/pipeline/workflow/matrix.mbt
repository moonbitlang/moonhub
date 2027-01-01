///|
pub let max_matrix_combinations : Int32 = 1024

///|
pub let max_workflow_jobs : Int32 = 1024

///|
pub let max_workflow_steps : Int32 = 8192

///|
pub let max_workflow_plan_bytes : Int32 = 4194304

///|
fn matrix_value(
  value : @yaml.Yaml,
  nested~ : Bool = false,
) -> Json raise InvalidWorkflow {
  match value {
    String(text) => {
      guard !text.contains("${{") else {
        raise InvalidWorkflow("matrix values must be literal")
      }
      Json::string(text)
    }
    Integer(n) => Json::number(n.to_double())
    Real(_, repr~) =>
      @json.parse(repr) catch {
        _ => raise InvalidWorkflow("invalid matrix number")
      }
    Boolean(b) => Json::boolean(b)
    Null => Json::null()
    Map(fields) =>
      Json::object(fields.map((_, field) => matrix_value(field, nested=true)))
    Array(items) if nested =>
      Json::array(items.map(item => matrix_value(item, nested=true)))
    _ => raise InvalidWorkflow("matrix entries must be scalars or objects")
  }
}

///|
fn matrix_entries(
  value : @yaml.Yaml?,
  ctx : String,
) -> Array[Map[String, Json]] raise InvalidWorkflow {
  guard value is Some(value) else { return [] }
  guard value is Array(items) && items.length() <= max_matrix_combinations else {
    raise InvalidWorkflow(
      ctx + " requires at most \{max_matrix_combinations} entries",
    )
  }
  items.map(item => {
    let fields = yaml_as_obj(item, ctx)
    guard !fields.is_empty() && fields.length() <= 16 else {
      raise InvalidWorkflow(ctx + " requires 1 to 16 fields")
    }
    let row : Map[String, Json] = Map([])
    for key, value in fields {
      guard valid_identifier(key) else {
        raise InvalidWorkflow("invalid matrix key")
      }
      row[key] = matrix_value(value, nested=true)
    }
    row
  })
}

///|
fn expand_matrix(
  value : @yaml.Yaml,
) -> Array[Map[String, Json]] raise InvalidWorkflow {
  let fields = yaml_as_obj(value, "strategy.matrix")
  let axes = fields
    .iter()
    .filter(entry => entry.0 != "include" && entry.0 != "exclude")
    .collect()
  guard axes.length() <= 16 else {
    raise InvalidWorkflow("matrix exceeds 16 axes")
  }
  let mut rows : Array[Map[String, Json]] = if axes.is_empty() {
    []
  } else {
    [Map([])]
  }
  let axis_names : Array[String] = []
  for (name, axis) in axes {
    guard valid_identifier(name) &&
      !axis_names.any(key => key.to_lower() == name.to_lower()) else {
      raise InvalidWorkflow("invalid or duplicate matrix axis")
    }
    axis_names.push(name)
    guard axis is Array(items) &&
      !items.is_empty() &&
      items.length() <= max_matrix_combinations else {
      raise InvalidWorkflow(
        "matrix axes require 1 to \{max_matrix_combinations} values",
      )
    }
    guard rows.length() * items.length() <= max_matrix_combinations else {
      raise InvalidWorkflow(
        "matrix exceeds \{max_matrix_combinations} combinations",
      )
    }
    let values = items.map(item => matrix_value(item))
    let next : Array[Map[String, Json]] = []
    for row in rows {
      for value in values {
        let row = row.copy()
        row[name] = value
        next.push(row)
      }
    }
    rows = next
  }
  let excluded = matrix_entries(fields.get("exclude"), "matrix.exclude")
  for entry in excluded {
    guard entry.keys().all(key => axis_names.contains(key)) else {
      raise InvalidWorkflow("matrix.exclude contains unknown axis")
    }
  }
  rows = rows.filter(row => {
    !excluded.any(entry => {
      entry.iter().all(field => row.get(field.0) == Some(field.1))
    })
  })
  // Includes only consider the original combinations. Preserve their axis
  // values, including the field order of axis objects.
  let original_count = rows.length()
  for entry in matrix_entries(fields.get("include"), "matrix.include") {
    let mut matched = false
    for i in 0..<original_count {
      let row = rows[i]
      if axis_names.all(key => {
          entry.get(key) is None || entry.get(key) == row.get(key)
        }) {
        matched = true
        for key, value in entry {
          if !axis_names.contains(key) {
            row[key] = value
          }
        }
      }
    }
    if !matched {
      rows.push(entry.copy())
    }
    guard rows.length() <= max_matrix_combinations else {
      raise InvalidWorkflow(
        "matrix exceeds \{max_matrix_combinations} combinations",
      )
    }
  }
  guard !rows.is_empty() else {
    raise InvalidWorkflow("matrix produces no jobs")
  }
  rows
}

///|
fn expand_job(
  id : String,
  value : @yaml.Yaml,
  env : Map[String, String],
  defaults : RunDefaults,
  permissions : @protocol.JobPermissions,
  remaining_jobs~ : Int32 = max_workflow_jobs,
  remaining_steps~ : Int32 = max_workflow_steps,
  remaining_bytes~ : Int32 = max_workflow_plan_bytes,
  base_context~ : Map[String, Json] = Map([]),
  defer_metadata~ : Bool = false,
) -> Array[Job] raise InvalidWorkflow {
  let fields = yaml_as_obj(value, "jobs." + id)
  guard fields.get("strategy") is Some(strategy) else {
    return [parse_job(id, value, env, defaults, permissions)]
  }
  let strategy = yaml_as_obj(strategy, "strategy")
  check_fields(strategy, ["matrix", "fail-fast", "max-parallel"], "strategy")
  let fail_fast = match strategy.get("fail-fast") {
    None => true
    Some(Boolean(b)) => b
    _ => raise InvalidWorkflow("strategy.fail-fast requires a literal boolean")
  }
  let max_parallel = match strategy.get("max-parallel") {
    None => 256
    Some(Integer(n)) if n > 0L && n <= 256L => n.to_int()
    _ => raise InvalidWorkflow("strategy.max-parallel requires 1 to 256")
  }
  guard strategy.get("matrix") is Some(matrix) else {
    raise InvalidWorkflow("strategy requires a static matrix")
  }
  if matrix is String(expression) {
    guard whole_scheduling_expression(expression) else {
      raise InvalidWorkflow("dynamic matrix requires a complete expression")
    }
    let expr = schedule_parse(expression)
    expr.check_context(validation_context(JobInputs), output=true)
    expr.check_needs(yaml_as_string_list(fields.get("needs"), "job.needs"))
    let template : DynamicMatrix = {
      expression,
      source: yaml_snapshot(value),
      env,
      shell: defaults.shell,
      directory: defaults.working_directory,
      permissions,
    }
    let placeholder = fields.copy()
    ignore(placeholder.remove("strategy"))
    placeholder["runs-on"] = @yaml.String("self-hosted")
    let job = parse_job(id, @yaml.Map(placeholder), env, defaults, permissions)
    return [{ ..job, dynamic_matrix: Some(template), }]
  }
  let rows = expand_matrix(matrix)
  let step_count = match fields.get("steps") {
    Some(Array(steps)) => steps.length()
    _ => 0
  }
  guard rows.length() <= remaining_jobs &&
    rows.length() * step_count <= remaining_steps else {
    raise InvalidWorkflow(
      "expanded workflow exceeds \{max_workflow_jobs} jobs or \{max_workflow_steps} steps",
    )
  }
  let mut expanded_bytes = 0
  rows.mapi((index, matrix) => {
    let fields = fields.copy()
    ignore(fields.remove("strategy"))
    let context = base_context.copy()
    context["matrix"] = ToJson::to_json(matrix)
    let strategy : @protocol.MatrixStrategy = {
      job_index: Some(index),
      job_total: Some(rows.length()),
      fail_fast: Some(fail_fast),
      max_parallel: Some(max_parallel),
    }
    context["strategy"] = ToJson::to_json(strategy)
    if fields.get("runs-on") is Some(value) {
      fields["runs-on"] = match value {
        Map(selector) => {
          let selector = selector.copy()
          if selector.get("group") is Some(String(group)) {
            selector["group"] = @yaml.String(
              scheduling_template(group, context),
            )
          }
          if selector.get("labels") is Some(labels) {
            selector["labels"] = expand_runner_labels(labels, context)
          }
          @yaml.Map(selector)
        }
        _ => expand_runner_labels(value, context)
      }
    }
    let job = parse_job(
      id,
      @yaml.Map(fields),
      env,
      defaults,
      permissions,
      available=if defer_metadata { Map([]) } else { context },
    )
    let instance = {
      ..job,
      id: id + "[" + (index + 1).to_string() + "]",
      name: if fields.contains("name") {
        job.name
      } else {
        id +
        " (" +
        matrix
        .values()
        .map(value => schedule_string(value))
        .collect()
        .join(", ") +
        ")"
      },
      matrix,
      strategy,
      matrix_group: id,
      fail_fast,
      max_parallel,
    }
    expanded_bytes += @utf8.encode(ToJson::to_json(instance).stringify()).length()
    guard expanded_bytes <= remaining_bytes else {
      raise InvalidWorkflow("normalized workflow exceeds 4 MiB")
    }
    instance
  })
}

///|
fn expand_runner_labels(
  value : @yaml.Yaml,
  context : Map[String, Json],
) -> @yaml.Yaml raise InvalidWorkflow {
  match value {
    String(text) if whole_scheduling_expression(text) =>
      match scheduling_expression(text, context) {
        String(label) => @yaml.String(label)
        Array(labels) =>
          @yaml.Array(
            labels.map(label => {
              match label {
                String(label) => @yaml.String(label)
                _ => raise InvalidWorkflow("runs-on requires strings")
              }
            }),
          )
        _ => raise InvalidWorkflow("runs-on requires strings")
      }
    String(text) => @yaml.String(scheduling_template(text, context))
    Array(items) =>
      @yaml.Array(
        items.map(item => {
          match item {
            String(text) => @yaml.String(scheduling_template(text, context))
            _ => raise InvalidWorkflow("runs-on requires strings")
          }
        }),
      )
    _ => value
  }
}
