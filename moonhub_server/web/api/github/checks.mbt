///|
#derive(ToJson)
priv struct CheckWriter {
  user_id : Double
  attempt_id : Double
  run_record_id : Double
}

///|
priv struct CheckDetails(@runtime.CheckOutput?)

///|
impl ToJson for CheckDetails with fn to_json(self) {
  match self.0 {
    Some(output) => ToJson::to_json(output)
    None => {}
  }
}

///|
#derive(ToJson)
priv struct CheckResponse {
  id : Double
  name : String
  head_sha : String
  status : String
  conclusion : @v1.Nullable[String]
  output : CheckDetails
  writer : CheckWriter
  created_at : String
  updated_at : String
}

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
fn check_json(check : @runtime.CheckRun) -> CheckResponse {
  CheckResponse::{
    id: check.id.to_double(),
    name: check.name,
    head_sha: check.head_sha,
    status: check.status,
    conclusion: @v1.Nullable(check.conclusion),
    output: CheckDetails(check.output),
    writer: CheckWriter::{
      user_id: check.writer_id.to_double(),
      attempt_id: check.attempt_id.0.to_double(),
      run_record_id: check.run_id.0.to_double(),
    },
    created_at: check.created_at,
    updated_at: check.updated_at,
  }
}
