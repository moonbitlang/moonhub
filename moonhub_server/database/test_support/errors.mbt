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
  @async.with_task_group(group => {
    let db = @database.open_configured_database(
      group,
      postgres_config=test_database_config(group),
    )
    defer db.close()
    match kind {
      "closed" => {
        db.close()
        ignore(db.query_one("SELECT 1"))
      }
      "query" =>
        ignore(db.query_one("SELECT $1::text::bigint", params=[detail]))
      "type" =>
        ignore(
          (
            db
            .query_one("SELECT $1::text AS value", params=[detail])
            .get_name("value") : Int64),
        )
      _ => fail("unknown test scenario")
    }
  })
}
