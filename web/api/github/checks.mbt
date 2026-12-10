///|
fn check_write(fields : Map[String, Json]) -> @runtime.CheckRunWrite raise {
  let optional_string : (Map[String, Json], String) -> String? raise = (
    values,
    key,
  ) => {
    match values.get(key) {
      None => None
      Some(String(value)) => Some(value)
      _ => raise @domain.BadRequest(message="check field must be a string")
    }
  }
  let output = match fields.get("output") {
    None => None
    Some(Object(values)) => {
      guard values.keys().all(k => ["title", "summary", "text"].contains(k)) else {
        raise @domain.BadRequest(message="unsupported check output field")
      }
      Some(
        (
          {
            title: @common.field(values, "title"),
            summary: @common.field(values, "summary"),
            text: optional_string(values, "text"),
          } : @runtime.CheckOutput),
      )
    }
    _ => raise @domain.BadRequest(message="check output must be an object")
  }
  {
    name: optional_string(fields, "name"),
    head_sha: optional_string(fields, "head_sha"),
    status: optional_string(fields, "status"),
    conclusion: optional_string(fields, "conclusion"),
    output,
  }
}

///|
fn check_json(check : @runtime.CheckRun) -> Json {
  let output : Map[String, Json] = Map([])
  if check.output is Some(value) {
    output["title"] = Json::string(value.title)
    output["summary"] = Json::string(value.summary)
    if value.text is Some(text) {
      output["text"] = Json::string(text)
    }
  }
  {
    "id": check.id.to_double(),
    "name": check.name,
    "head_sha": check.head_sha,
    "status": check.status,
    "conclusion": check.conclusion.map(Json::string).unwrap_or(Json::null()),
    "output": Json::object(output),
    "writer": {
      "user_id": check.writer_id.to_double(),
      "attempt_id": check.attempt_id.to_double(),
      "run_record_id": check.run_id.to_double(),
    },
    "created_at": check.created_at,
    "updated_at": check.updated_at,
  }
}
