///|
pub struct ServerErrorDetails {
  sqlstate : String?
  message : String
}

///|
pub fn server_error_details(error : Error) -> ServerErrorDetails raise {
  match error {
    @moondb.Server(detail) =>
      { sqlstate: detail.sqlstate, message: detail.message, }
    err => raise err
  }
}

///|
pub fn simulate_database_error(kind : String, detail : String) -> Unit raise {
  match kind {
    "connect" => raise @moondb.ConnectError(detail)
    "query" => raise @moondb.QueryError(detail)
    "type" => raise @moondb.TypeError(detail)
    "closed" => raise @moondb.Closed
    _ => fail("unknown database error kind")
  }
}
