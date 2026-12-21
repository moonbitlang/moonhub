///|
pub fn assert_check_violation(error : Error) -> Unit raise {
  match error {
    @moondb.Server(detail) => assert_eq(detail.sqlstate, Some("23514"))
    err => raise err
  }
}

///|
pub fn assert_rejected_acceptance(error : Error) -> Unit raise {
  match error {
    @moondb.Server(detail) =>
      assert_true(detail.message.contains("reject_acceptance"))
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
