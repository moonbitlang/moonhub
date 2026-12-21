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
