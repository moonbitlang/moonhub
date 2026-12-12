///|
async test "mail worker discards unusable registration verification messages" {
  for
    mutation in [
      "UPDATE registration_email_verification SET expires_at = datetime('now', '-1 second')",
      "UPDATE registration_code SET expires_at = datetime('now', '-1 second')", "UPDATE registration_code SET revoked_at = datetime('now')",
      "UPDATE registration_code SET redeemed_at = datetime('now')",
    ] {
    @test_support.with_ssh_test_db(pool => {
      let code = @test_support.seed_registration_code(pool)
      @identity.request_registration_email(
        pool, "test-browser", code, "guest@example.com",
      )
      pool.with_client(client => {
        client.batch_execute(mutation)
        ignore(
          client.execute(
            "INSERT INTO email_outbox (to_email, subject, body) VALUES ('guest@example.com', 'Ordinary email', 'Unchanged')",
          ),
        )
      })
      let message = claim_next_email(pool, "test-worker").unwrap()
      assert_eq(message.subject, "Ordinary email")
      mark_email_delivered(pool, message, "test-provider")
      assert_true(claim_next_email(pool, "test-worker") is None)
      pool.with_client(client => {
        let row = client.query_one(
          "SELECT body, status FROM email_outbox WHERE template = 'registration_verification'",
        )
        assert_eq((row.get_name("status") : String), "failed")
        assert_eq(
          (row.get_name("body") : String),
          "Registration verification code is no longer valid.",
        )
      })
    })
  }
}
