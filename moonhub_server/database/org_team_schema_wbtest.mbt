///|
async test "schema 99 enforces org, namespace, flat team and same-org DB invariants" {
  let legacy_cols_sql =
    // language = SQL
    #|SELECT COUNT(*) AS n
    #|FROM information_schema.columns
    #|WHERE table_schema = current_schema()
    #|  AND table_name = 'team'
    #|  AND column_name IN ('parent_team_id', 'kind')
  let dup_org_ns_sql =
    // language = SQL
    #|INSERT INTO namespace (name_key, kind, organization_id) VALUES ('alice', 'organization', 3)
  let dup_user_ns_sql =
    // language = SQL
    #|INSERT INTO namespace (name_key, kind, user_id) VALUES ('workshop', 'user', 3)
  let bad_inv_sql =
    // language = SQL
    #|INSERT INTO invitation (kind, email, name_key, display_name, password_hash, organization_id, organization_role, invited_by_user_id)
    #|VALUES ('organization_member', 'bad@example.com', 'bad', 'Bad', 'hash', 1, 'member', 1)
  let create_team_sql =
    // language = SQL
    #|INSERT INTO team (organization_id, slug, display_name)
    #|VALUES (3, 'core', 'Core')
    #|RETURNING id
  let add_team_member_sql =
    // language = SQL
    #|INSERT INTO team_member (organization_id, team_id, user_id, role)
    #|VALUES (3, $1, 2, $2)
  let add_org_member_sql =
    // language = SQL
    #|INSERT INTO organization_member (organization_id, user_id, role)
    #|VALUES (3, 2, 'member')
  let remove_org_member_sql =
    // language = SQL
    #|DELETE FROM organization_member WHERE organization_id = 3 AND user_id = 2
  let count_team_member_sql =
    // language = SQL
    #|SELECT COUNT(*) AS n FROM team_member WHERE team_id = $1 AND user_id = 2
  let create_squad_repo_sql =
    // language = SQL
    #|INSERT INTO repository (namespace_id, name, visibility)
    #|VALUES (4, 'squad-repo', 'private')
    #|RETURNING id
  let add_team_repo_sql =
    // language = SQL
    #|INSERT INTO team_repository (organization_id, team_id, repository_id, role)
    #|VALUES (3, $1, $2, 'write')
  let create_secret_sql =
    // language = SQL
    #|INSERT INTO organization_secret (organization_id, name, value, visibility)
    #|VALUES (3, 'ORG_TOKEN', 'enc', 'selected')
  let add_secret_repo_sql =
    // language = SQL
    #|INSERT INTO organization_secret_repository (organization_id, secret_name, repository_id)
    #|VALUES (3, 'ORG_TOKEN', $1)
  @db_test.with_ssh_test_db(fresh=true, pool => {
    // 1. team table is flat: no parent_team_id, no kind column.
    let legacy_cols : Int64 = pool.query_one(legacy_cols_sql).get_name("n")
    assert_eq(legacy_cols, 0L)

    // 2. namespace.name_key uniqueness prevents user/org handle collisions (23505).
    try pool.execute(dup_org_ns_sql) catch {
      @pgclient.Database(detail) => assert_eq(detail.code, Some("23505"))
      err => raise err
    } noraise {
      _ => fail("accepted organization namespace colliding with existing user")
    }
    try pool.execute(dup_user_ns_sql) catch {
      @pgclient.Database(detail) => assert_eq(detail.code, Some("23505"))
      err => raise err
    } noraise {
      _ => fail("accepted user namespace colliding with existing organization")
    }

    // 3. invitation rejects organization_member targeting a non-organization (personal id 1) (23503).
    try pool.execute(bad_inv_sql) catch {
      @pgclient.Database(detail) => assert_eq(detail.code, Some("23503"))
      err => raise err
    } noraise {
      _ => fail("accepted invitation targeting personal namespace id")
    }

    // 4. Create a flat team under workshop (organization_id = 3) and test team_member invariants.
    let team_id : Int64 = pool.query_one(create_team_sql).get_name("id")
    // Non-member bob (user 2) cannot be added to workshop team (composite FK -> 23503).
    try pool.execute(add_team_member_sql, params=[team_id, "member"]) catch {
      @pgclient.Database(detail) => assert_eq(detail.code, Some("23503"))
      err => raise err
    } noraise {
      _ => fail("accepted non-org user in team_member")
    }

    // Add bob to organization 3, then add bob to team -> succeeds; delete from org -> cascades team_member!
    ignore(pool.execute(add_org_member_sql))
    ignore(pool.execute(add_team_member_sql, params=[team_id, "maintainer"]))
    ignore(pool.execute(remove_org_member_sql))
    let remaining : Int64 = pool
      .query_one(count_team_member_sql, params=[team_id])
      .get_name("n")
    assert_eq(remaining, 0L)

    // 5. Same-org triggers reject cross-org or personal repo bindings (23514).
    let squad_repo_id : Int64 = pool
      .query_one(create_squad_repo_sql)
      .get_name("id")
    for wrong_repo in [1L, squad_repo_id] {
      try pool.execute(add_team_repo_sql, params=[team_id, wrong_repo]) catch {
        @pgclient.Database(detail) => assert_eq(detail.code, Some("23514"))
        err => raise err
      } noraise {
        _ => fail("accepted cross-org/personal repository in team_repository")
      }
    }

    ignore(pool.execute(create_secret_sql))
    for wrong_repo in [1L, squad_repo_id] {
      try pool.execute(add_secret_repo_sql, params=[wrong_repo]) catch {
        @pgclient.Database(detail) => assert_eq(detail.code, Some("23514"))
        err => raise err
      } noraise {
        _ =>
          fail(
            "accepted cross-org/personal repository in organization_secret_repository",
          )
      }
    }
  })
}

///|
async test "schema 98 to 99 preserves org and repo ids and rolls back on preflight error" {
  let bad_secret_sql =
    // language = SQL
    #|INSERT INTO team_secret (team_id, name, value) VALUES (1, 'BAD', 'enc');
  let seed_valid_sql =
    // language = SQL
    #|DELETE FROM team_secret WHERE team_id = 1;
    #|INSERT INTO team_secret (team_id, name, value) VALUES (3, 'DEPLOY_KEY', 'enc-val');
    #|INSERT INTO team_webhook (team_id, creator_id, url, secret, events)
    #|VALUES (3, 1, 'https://example.test/hook', 'secret-1234567890', 'push,team_membership');
    #|INSERT INTO repository (id, team_id, name, visibility) VALUES (10, 3, 'org-app', 'private');
    #|INSERT INTO invitation (kind, email, name_key, display_name, password_hash, team_id, team_role, invited_by_user_id)
    #|VALUES ('team_member', 'newbie@example.com', 'newbie', 'Newbie', 'hash', 3, 'admin', 1);
  let select_org_sql =
    // language = SQL
    #|SELECT o.id, o.display_name, o.default_repo_permission, n.id AS ns_id, n.name_key
    #|FROM organization o JOIN namespace n ON n.organization_id = o.id
    #|WHERE n.name_key = 'workshop'
  let select_repo_sql =
    // language = SQL
    #|SELECT id, namespace_id FROM repository WHERE id = 10
  let select_secret_sql =
    // language = SQL
    #|SELECT organization_id, name, visibility FROM organization_secret WHERE name = 'DEPLOY_KEY'
  let select_inv_sql =
    // language = SQL
    #|SELECT kind, organization_id, organization_role FROM invitation WHERE name_key = 'newbie'
  let select_hook_sql =
    // language = SQL
    #|SELECT events FROM organization_webhook WHERE organization_id = 3
  @db_test.with_ssh_test_db(fresh=true, legacy=true, pool => {
    upgrade_legacy_to_version(pool, 98L)
    pool.batch_execute(bad_secret_sql)
    try initialize_db(pool) catch {
      @pgclient.Database(detail) => {
        assert_eq(detail.code, Some("23514"))
        assert_true(detail.message.contains("team_secret"))
      }
      err => raise err
    } noraise {
      _ => fail("migration accepted team_secret attached to personal team")
    }
    assert_eq(@db_test.schema_version(pool), 98L)

    pool.batch_execute(seed_valid_sql)
    initialize_db(pool)
    assert_eq(@db_test.schema_version(pool), database_schema_version)

    let org_row = pool.query_one(select_org_sql)
    assert_eq((org_row.get_name("id") : Int64), 3L)
    assert_eq((org_row.get_name("ns_id") : Int64), 3L)
    assert_eq((org_row.get_name("display_name") : String), "Workshop")
    assert_eq((org_row.get_name("default_repo_permission") : String), "write")

    let repo_row = pool.query_one(select_repo_sql)
    assert_eq((repo_row.get_name("namespace_id") : Int64), 3L)

    let secret_row = pool.query_one(select_secret_sql)
    assert_eq((secret_row.get_name("organization_id") : Int64), 3L)
    assert_eq((secret_row.get_name("visibility") : String), "all")

    let inv_row = pool.query_one(select_inv_sql)
    assert_eq((inv_row.get_name("kind") : String), "organization_member")
    assert_eq((inv_row.get_name("organization_id") : Int64), 3L)
    assert_eq((inv_row.get_name("organization_role") : String), "admin")

    let hook_events : String = pool
      .query_one(select_hook_sql)
      .get_name("events")
    assert_eq(hook_events, "push,organization_membership")
  })
}
