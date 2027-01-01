///|
async test "organization webhook worker delivers pending team deliveries with signature" {
  @db_test.with_ssh_test_db(pool => {
    @async.with_task_group(group => {
      let server = @socket.TcpServer(@socket.Addr::parse("127.0.0.1:0"))
      defer server.close()
      let origin = "http://127.0.0.1:\{server.addr.port()}"
      let received : Ref[String] = { val: "", }
      group.spawn_bg(no_wait=true, () => {
        let (conn, _) = server.accept()
        defer conn.close()
        let buf = conn.read_some(max_len=8192)
        if buf is Some(bytes) {
          received.val = @utf8.decode_lossy(bytes)
        }
        @io.Writer::write(
          conn, "HTTP/1.1 204 No Content\r\nContent-Length: 0\r\n\r\n",
        )
      })
      let alice = @identity.active_user_by_name(pool, "alice")
      assert_true(@identity.create_team(pool, alice, "acme", "Acme Org"))
      let team = @identity.get_team_by_name_key(pool, "acme").unwrap()
      let policy = Policy::new(allowed_origins=[origin])
      let hook = create_org_hook(
        pool,
        alice,
        team,
        origin + "/org-hook",
        "0123456789abcdef",
        [TeamMembership],
        true,
        policy,
      )
      // Trigger a real team_membership webhook event via SQL trigger.
      let bob = @identity.active_user_by_name(pool, "bob")
      @db_test.add_team_member(pool, team.id, bob.id.0, "member")
      let before = list_org_deliveries(pool, alice, team, hook.id)
      assert_eq(before.length(), 1)
      assert_eq(before[0].status, "pending")
      assert_true(deliver_next(pool, policy))
      let after = list_org_deliveries(pool, alice, team, hook.id)
      assert_eq(after[0].status, "succeeded")
      assert_eq(after[0].response_code, 204L)
      assert_eq(after[0].attempts, 1L)
      assert_true(received.val.contains("X-MoonHub-Event: team_membership"))
      assert_true(received.val.contains("X-MoonHub-Signature-256: sha256="))
      assert_false(deliver_next(pool, policy))
    })
  })
}

///|
async test "organization webhook worker retries HTTP 500 and cancels revoked creator deliveries" {
  @db_test.with_ssh_test_db(pool => {
    @async.with_task_group(group => {
      let server = @socket.TcpServer(@socket.Addr::parse("127.0.0.1:0"))
      defer server.close()
      let origin = "http://127.0.0.1:\{server.addr.port()}"
      group.spawn_bg(no_wait=true, () => {
        let (conn, _) = server.accept()
        defer conn.close()
        ignore(conn.read_some(max_len=8192))
        @io.Writer::write(
          conn, "HTTP/1.1 500 Internal Server Error\r\nContent-Length: 0\r\n\r\n",
        )
      })
      let alice = @identity.active_user_by_name(pool, "alice")
      let bob = @identity.active_user_by_name(pool, "bob")
      assert_true(@identity.create_team(pool, alice, "beta", "Beta Org"))
      let team = @identity.get_team_by_name_key(pool, "beta").unwrap()
      @db_test.add_team_member(pool, team.id, bob.id.0, "admin")
      let policy = Policy::new(allowed_origins=[origin])
      let hook = create_org_hook(
        pool,
        bob,
        team,
        origin + "/org-retry",
        "fedcba9876543210",
        [TeamMembership],
        true,
        policy,
      )
      // Trigger a real team_membership webhook event via role change.
      @identity.update_team_member_role(pool, alice, team, bob.id, "owner")
      assert_true(deliver_next(pool, policy))
      let retried = list_org_deliveries(pool, alice, team, hook.id)
      assert_eq(retried[0].status, "pending")
      assert_eq(retried[0].response_code, 500L)
      assert_eq(retried[0].attempts, 1L)
      // Demote creator bob from owner to member; pending deliveries must be cancelled without sending.
      @identity.update_team_member_role(pool, alice, team, bob.id, "member")
      assert_false(deliver_next(pool, policy))
      let cancelled = list_org_deliveries(pool, alice, team, hook.id)
      assert_true(cancelled.iter().all(d => d.status == "cancelled"))
    })
  })
}
