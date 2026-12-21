///|
async test "baseline disables self approval and validates policy updates" {
  @db_test.with_ssh_test_db(fresh=true, pool => {
    pool.batch_execute(
      "INSERT INTO branch_rule (repository_id, branch, required_approvals) VALUES (1, 'main', 1); INSERT INTO branch_required_check (repository_id, branch, workflow_path) VALUES (1, 'main', '.github/workflows/check.yml');",
    )
    initialize_db(pool)
    initialize_db(pool)
    {
      let rule = pool.query_one(
        "SELECT required_approvals, allow_self_approval FROM branch_rule WHERE repository_id = 1 AND branch = 'main'",
      )
      assert_eq((rule.get_name("required_approvals") : Int64), 1L)
      assert_false((rule.get_name("allow_self_approval") : Bool))
      assert_eq(
        (
          pool
          .query_one("SELECT workflow_path FROM branch_required_check")
          .get_name("workflow_path") : String),
        ".github/workflows/check.yml",
      )
      assert_eq(
        (
          pool
          .query_one("SELECT version FROM moonhub_schema")
          .get_name("version") : Int64),
        database_schema_version,
      )
      try pool.execute("UPDATE branch_rule SET allow_self_approval = 2") catch {
        @pgclient.Database(_) => ()
        err => raise err
      } noraise {
        _ => fail("invalid self approval policy accepted")
      }
      ignore(pool.execute("UPDATE branch_rule SET allow_self_approval = TRUE"))
    }
    initialize_db(pool)
    assert_true(
      (
        pool
        .query_one("SELECT allow_self_approval FROM branch_rule")
        .get_name("allow_self_approval") : Bool),
    )
    assert_true(@db_test.foreign_keys_valid(pool))
  })
}
