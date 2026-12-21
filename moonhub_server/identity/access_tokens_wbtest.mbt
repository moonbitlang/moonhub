///|
async test "API token scope expiry revocation disabled accounts and secret storage" {
  @db_test.with_ssh_test_db(pool => {
    let alice = active_user_by_name(pool, "alice")
    let bob = active_user_by_name(pool, "bob")
    let read = create_access_token(pool, alice, "Read CLI", "read", 30)
    assert_true(valid_access_token(read))
    assert_eq(authenticate_access_token(pool, read, "read").id, alice.id)
    try authenticate_access_token(pool, read, "write") catch {
      @domain.Forbidden(_) => ()
      err => raise err
    } noraise {
      _ => fail("read token wrote")
    }
    let execute = create_access_token(pool, alice, "Execute", "execute", 1)
    assert_eq(authenticate_access_token(pool, execute, "write").id, alice.id)
    assert_eq(authenticate_access_token(pool, execute, "execute").id, alice.id)
    try authenticate_access_token(pool, execute, "merge") catch {
      @domain.Forbidden(_) => ()
      err => raise err
    } noraise {
      _ => fail("execute token granted merge")
    }
    let id = access_tokens(pool, alice)[0].id
    try revoke_access_token(pool, bob, id) catch {
      @domain.NotFound(_) => ()
      err => raise err
    } noraise {
      _ => fail("other user revoked token")
    }
    revoke_access_token(pool, alice, id)
    try authenticate_access_token(pool, execute, "read") catch {
      @domain.Unauthorized(_) => ()
      err => raise err
    } noraise {
      _ => fail("revoked token authenticated")
    }
    pool.with_client(client => {
      let stored : String = @db_test.stored_token_hash(client, hash_token(read))
      assert_true(stored != read)
      ignore(@db_test.expire_access_token(client, stored))
    })
    try authenticate_access_token(pool, read, "read") catch {
      @domain.Unauthorized(_) => ()
      err => raise err
    } noraise {
      _ => fail("expired token authenticated")
    }
    let token = create_access_token(pool, alice, "Disabled", "merge", 1)
    pool.with_client(client => {
      @db_test.set_user_status(client, alice.id, "disabled")
    })
    try authenticate_access_token(pool, token, "merge") catch {
      @domain.Unauthorized(_) => ()
      err => raise err
    } noraise {
      _ => fail("disabled account token authenticated")
    }
  })
}

///|
async test "access token permission sets retain independent and implied capabilities" {
  @db_test.with_ssh_test_db(pool => {
    let alice = active_user_by_name(pool, "alice")
    let token = create_access_token(
      pool, alice, "Combined", "read,execute,ssh,git:write", 30,
    )
    assert_eq(authenticate_access_token(pool, token, "read").id, alice.id)
    assert_eq(authenticate_access_token(pool, token, "write").id, alice.id)
    assert_eq(authenticate_access_token(pool, token, "execute").id, alice.id)
    assert_eq(authenticate_access_token(pool, token, "ssh").id, alice.id)
    assert_eq(
      authenticate_git_token(pool, hash_token(token), write=true).id,
      alice.id,
    )
    try create_access_token(pool, alice, "Unsorted", "ssh,read", 30) catch {
      @domain.BadRequest(_) => ()
      error => raise error
    } noraise {
      _ => fail("accepted noncanonical permissions")
    }
    try authenticate_access_token(pool, token, "merge") catch {
      @domain.Forbidden(_) => ()
      error => raise error
    } noraise {
      _ => fail("combined token gained unselected merge permission")
    }
    pool.with_client(client => {
      let stored = @db_test.token_permissions(client, hash_token(token))
      assert_eq((stored.permission : String), "read")
      assert_eq((stored.permission_set : String), "read,execute,ssh,git:write")
    })
  })
}

///|
async test "malformed permission sets fail authentication and delegation while legacy NULL falls back" {
  @db_test.with_ssh_test_db(pool => {
    let alice = active_user_by_name(pool, "alice")
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let parent = create_access_token(pool, alice, "issuer", "read,git:write", 1)
    let child = issue_repository_token(
      pool, parent, repo, "delegate", "read", 60L,
    )
    pool.with_client(client => {
      ignore(@db_test.clear_token_permissions(client, hash_token(parent)))
      ignore(@db_test.corrupt_token_permissions(client, child.id))
    })
    assert_eq(authenticate_access_token(pool, parent, "read").id, alice.id)
    assert_eq(
      access_tokens(pool, alice)[1].permission.unwrap().encode(),
      "read",
    )
    assert_invalid_permission(() => {
      ignore(authenticate_repository_token(pool, child.token, "read", repo))
    })
    for malformed in ["git:write,read", "read,read", "unknown"] {
      pool.with_client(client => {
        ignore(
          @db_test.set_token_permissions(client, malformed, hash_token(parent)),
        )
      })
      assert_true(access_tokens(pool, alice)[1].permission is None)
      assert_invalid_permission(() => {
        ignore(authenticate_access_token(pool, parent, "read"))
      })
      for write in [false, true] {
        assert_invalid_permission(() => {
          ignore(authenticate_git_token(pool, hash_token(parent), write~))
        })
      }
      assert_invalid_permission(() => {
        ignore(
          issue_repository_token(pool, parent, repo, "delegate", "read", 60L),
        )
      })
    }
  })
}

///|
async fn assert_invalid_permission(action : async () -> Unit) -> Unit {
  try action() catch {
    @domain.Unauthorized(message="invalid token permission") => ()
    err => raise err
  } noraise {
    _ => fail("accepted malformed token permissions")
  }
}
