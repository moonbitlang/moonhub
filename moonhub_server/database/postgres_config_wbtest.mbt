///|
test "Postgres config allows nullable credentials but rejects null settings" {
  let fields : Map[String, Json] = {
    "host": "localhost",
    "database": "test",
    "user": "test",
    "extra": true,
  }
  let minimal : PostgresConfig = @json.from_json(Json(fields))
  assert_true(
    minimal.password is None && minimal.tls is None && minimal.port is None,
  )
  fields["password"] = Json::null()
  fields["root_certificate"] = Json::null()
  let empty : PostgresConfig = @json.from_json(Json(fields))
  assert_true(empty.password is Some(@v1.Nullable(None)))
  assert_true(empty.root_certificate is Some(@v1.Nullable(None)))
  for key in ["port", "tls", "schema"] {
    fields[key] = Json::null()
    let parsed : PostgresConfig? = Some(@json.from_json(Json(fields))) catch {
      _ => None
    }
    assert_true(parsed is None)
    fields.remove(key)
  }
}
