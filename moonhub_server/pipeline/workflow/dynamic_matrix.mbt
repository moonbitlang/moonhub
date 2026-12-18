///|
fn yaml_snapshot(value : @yaml.Yaml) -> Json raise InvalidWorkflow {
  match value {
    Map(fields) => Json::object(fields.map((_, value) => yaml_snapshot(value)))
    Array(items) => Json::array(items.map(yaml_snapshot))
    String(value) => Json::string(value)
    Integer(value) => Json::number(value.to_double())
    Real(_, repr~) =>
      @json.parse(repr) catch {
        _ => raise InvalidWorkflow("invalid YAML number")
      }
    Boolean(value) => Json::boolean(value)
    Null => Json::null()
    _ => raise InvalidWorkflow("unsupported YAML snapshot value")
  }
}

///|
fn snapshot_yaml(value : Json) -> @yaml.Yaml {
  match value {
    Object(fields) => @yaml.Map(fields.map((_, value) => snapshot_yaml(value)))
    Array(items) => @yaml.Array(items.map(snapshot_yaml))
    String(value) => @yaml.String(value)
    Number(value, repr~) =>
      if value == value.to_int64().to_double() {
        @yaml.Integer(value.to_int64())
      } else {
        @yaml.Real(value, repr=repr.unwrap_or(value.to_string()))
      }
    True => @yaml.Boolean(true)
    False => @yaml.Boolean(false)
    Null => @yaml.Null
  }
}

///|
pub fn expand_dynamic_matrix(
  job : Job,
  context : Map[String, Json],
  remaining_jobs~ : Int32,
  remaining_steps~ : Int32,
  remaining_bytes~ : Int32,
  saved_matrix~ : Json? = None,
) -> (Json, Array[Job]) raise InvalidWorkflow {
  guard job.dynamic_matrix is Some(template) else {
    raise InvalidWorkflow("missing matrix template")
  }
  let value = match saved_matrix {
    Some(value) => value
    None => scheduling_expression(template.expression, context, extended=true)
  }
  validate_expression_json(value, 0, [0])
  guard @utf8.encode(value.stringify()).length() <= max_source_bytes else {
    raise InvalidWorkflow("dynamic matrix exceeds 64 KiB")
  }
  let fields = yaml_as_obj(snapshot_yaml(template.source), "dynamic job")
  let strategy = yaml_as_obj(fields.get("strategy").unwrap(), "strategy")
  strategy["matrix"] = snapshot_yaml(value)
  guard @protocol.JobPermissions::decode(
      contents_read=template.contents_read,
      id_token_write=template.id_token_write,
      api_permissions=template.api_permissions,
    )
    is Some(permissions) else {
    raise InvalidWorkflow("invalid matrix template permissions")
  }
  let jobs = expand_job(
    job.id.strip_prefix(job.context_prefix).unwrap_or(job.id).to_owned(),
    @yaml.Map(fields),
    template.env,
    { shell: template.shell, working_directory: template.directory, },
    permissions,
    remaining_jobs~,
    remaining_steps~,
    remaining_bytes~,
    base_context=context,
  )
  let jobs = jobs.map(child => {
    ..child.limit_permissions(job),
    id: job.context_prefix + child.id,
    matrix_group: job.context_prefix + child.matrix_group,
    context_prefix: job.context_prefix,
    call_inputs: job.call_inputs,
    reports: job.reports,
    source_access: job.source_access,
    needs: job.needs,
    condition: "always()",
    // These fields were resolved against the pinned event when the template
    // was saved. Display names and matrix/runtime templates stay per instance.
    steps: child.steps.mapi((index, step) => {
      ..step,
      env: job.steps[index].env,
      kind: match (step.kind, job.steps[index].kind) {
        (Action(action), Action(saved)) =>
          Action({ ..action, inputs: saved.inputs, })
        (other, _) => other
      },
    }),
  })
  guard jobs.fold(init=0, (bytes, job) => {
      bytes + @utf8.encode(ToJson::to_json(job).stringify()).length()
    }) <=
    remaining_bytes else {
    raise InvalidWorkflow("normalized workflow exceeds 1 MiB")
  }
  (value, jobs)
}
