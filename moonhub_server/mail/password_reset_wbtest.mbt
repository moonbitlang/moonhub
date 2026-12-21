///|
async test "reset mail delivers through SMTP and removes the delivered code from the outbox" {
  @db_test.with_ssh_test_db(pool => {
    pool.with_client(client => {
      let _ = @db_test.set_alice_email(client)
    })
    @identity.request_password_reset(pool, "alice@example.com")
    @async.with_task_group(group => {
      let server = @socket.TcpServer::TcpServer(
        @socket.Addr::parse("127.0.0.1:0"),
        reuse_addr=true,
      )
      let transcript : @test_support.TestSmtpTranscript = {
        lines: [],
        data: "",
      }
      group.spawn_bg(() => {
        @test_support.run_one_message_smtp_server(server, transcript)
      })
      let config = @transport.SmtpConfig::new(
        "127.0.0.1",
        server.addr.port(),
        auth=Plain("smtp-user", "smtp-password"),
      )
      assert_true(
        deliver_next_email(
          pool,
          "test-worker",
          Smtp(config~, from="noreply@example.com"),
        ),
      )
      assert_true(
        transcript.data.contains("Subject: Reset your Moonhub password"),
      )
      assert_true(transcript.data.contains("Reset code: "))
      pool.with_client(client => {
        let row = @db_test.only_message(client)
        assert_eq((row.status : String), "sent")
        assert_eq(
          (row.body : String),
          "Password reset code removed after delivery.",
        )
      })
    })
  })
}

///|
async test "mail worker discards invalid reset mail while continuing to deliver ordinary messages" {
  for
    mutation in [
      "expire_password_reset", "use_password_reset", "disable_alice", "change_alice_email",
      "delete_alice",
    ] {
    @db_test.with_ssh_test_db(pool => {
      pool.with_client(client => {
        let _ = @db_test.set_alice_email(client)
      })
      @identity.request_password_reset(pool, "alice@example.com")
      pool.with_client(client => {
        @db_test.invalidate_reset_mail(client, mutation)
        let _ = @db_test.enqueue_alice_mail(client)
      })
      let message = claim_next_email(pool, "test-worker").unwrap()
      assert_eq(message.subject, "Ordinary email")
      assert_eq(message.body, "Unchanged")
      mark_email_delivered(pool, message, "test-provider")
      assert_true(claim_next_email(pool, "test-worker") is None)
      pool.with_client(client => {
        let row = @db_test.reset_message(client)
        assert_eq((row.status : String), "failed")
        assert_eq(
          (row.body : String),
          "Password reset code is no longer valid.",
        )
      })
    })
  }
}
