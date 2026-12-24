///|
pub struct ServerErrorDetails {
  sqlstate : String?
  message : String
}

///|
pub fn server_error_details(error : Error) -> ServerErrorDetails raise {
  match error {
    @pgclient.Database(detail) =>
      { sqlstate: detail.code, message: detail.message, }
    err => raise err
  }
}

///|
pub async fn simulate_database_error(kind : String, detail : String) -> Unit {
  // language = SQL
  let check_connection_sql =
    #|SELECT 1
  // language = SQL
  let cast_to_bigint_sql =
    #|SELECT $1::text::bigint
  // language = SQL
  let select_text_sql =
    #|SELECT $1::text AS value
  @async.with_task_group(group => {
    let db = @database.open_configured_database(
      group,
      postgres_config=test_database_config(group),
    )
    defer db.close()
    match kind {
      "closed" => {
        db.close()
        ignore(db.query_one(check_connection_sql))
      }
      "query" => ignore(db.query_one(cast_to_bigint_sql, params=[detail]))
      "type" =>
        ignore(
          (
            db.query_one(select_text_sql, params=[detail]).get_name("value") :
            Int64),
        )
      _ => fail("unknown test scenario")
    }
  })
}
