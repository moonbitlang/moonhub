///|
#derive(ToJson(fields(job_index(rename="job-index"), job_total(rename="job-total"), fail_fast(rename="fail-fast"), max_parallel(rename="max-parallel"))))
priv struct MatrixStrategy {
  job_index : Int32
  job_total : Int32
  fail_fast : Bool
  max_parallel : Int32
}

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
  guard value is Array(items) && items.length() <= 256 else {
    raise InvalidWorkflow(ctx + " requires at most 256 entries")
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
    guard axis is Array(items) && !items.is_empty() && items.length() <= 256 else {
      raise InvalidWorkflow("matrix axes require 1 to 256 values")
    }
    guard rows.length() * items.length() <= 256 else {
      raise InvalidWorkflow("matrix exceeds 256 combinations")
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
    guard rows.length() <= 256 else {
      raise InvalidWorkflow("matrix exceeds 256 combinations")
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
  permissions : (Bool, Bool, Int32),
  remaining_jobs~ : Int32 = 256,
  remaining_steps~ : Int32 = 4096,
  remaining_bytes~ : Int32 = 1048576,
  base_context~ : Map[String, Json] = Map([]),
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
      contents_read: permissions.0,
      id_token_write: permissions.1,
      api_permissions: permissions.2,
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
    raise InvalidWorkflow("expanded workflow exceeds 256 jobs or 4096 steps")
  }
  let mut expanded_bytes = 0
  rows.mapi((index, matrix) => {
    let fields = fields.copy()
    ignore(fields.remove("strategy"))
    let context = base_context.copy()
    context["matrix"] = ToJson::to_json(matrix)
    let strategy = ToJson::to_json(MatrixStrategy::{
      job_index: index,
      job_total: rows.length(),
      fail_fast,
      max_parallel,
    })
    context["strategy"] = strategy
    guard strategy is Object(strategy) else {
      abort("expected strategy object")
    }
    if fields.get("name") is Some(String(text)) {
      fields["name"] = @yaml.String(scheduling_template(text, context))
    }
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
    // Step display names have scheduling context too; executable text remains
    // a runtime template, never recursively interpolated from matrix values.
    if fields.get("steps") is Some(Array(steps)) {
      fields["steps"] = @yaml.Array(
        steps.map(step => {
          let step = yaml_as_obj(step, "step").copy()
          if step.get("name") is Some(String(name)) {
            step["name"] = @yaml.String(scheduling_template(name, context))
          }
          @yaml.Map(step)
        }),
      )
    }
    let job = parse_job(id, @yaml.Map(fields), env, defaults, permissions)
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
      raise InvalidWorkflow("normalized workflow exceeds 1 MiB")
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
