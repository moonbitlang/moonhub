///|
async test "mail worker discards unusable registration verification messages" {
  for
    mutation in [
      "expire_verification", "expire_registration_code", "revoke_registration_code",
      "redeem_registration_code",
    ] {
    @db_test.with_ssh_test_db(pool => {
      let code = @db_test.seed_registration_code(pool)
      @identity.request_registration_email(
        pool, "test-browser", code, "guest@example.com",
      )
      {
        @db_test.invalidate_registration_mail(pool, mutation)
        ignore(@db_test.enqueue_guest_mail(pool))
      }
      let message = claim_next_email(pool, "test-worker").unwrap()
      assert_eq(message.subject, "Ordinary email")
      mark_email_delivered(pool, message, "test-provider")
      assert_true(claim_next_email(pool, "test-worker") is None)
      let row = @db_test.registration_message(pool)
      assert_eq((row.status : String), "failed")
      assert_eq(
        (row.body : String),
        "Registration verification code is no longer valid.",
      )
    })
  }
}
