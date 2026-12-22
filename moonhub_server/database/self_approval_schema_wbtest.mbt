///|
async test "baseline disables self approval and validates policy updates" {
  let insert_branch_rule_sql =
    // language = SQL
    #|INSERT INTO branch_rule (repository_id, branch, required_approvals)
    #|VALUES (1, 'main', 1);
    #|
    #|INSERT INTO branch_required_check (repository_id, branch, workflow_path)
    #|VALUES (1, 'main', '.github/workflows/check.yml');
  let select_approval_settings_sql =
    // language = SQL
    #|SELECT required_approvals, allow_self_approval
    #|FROM branch_rule
    #|WHERE repository_id = 1
    #|  AND branch = 'main'
  let select_branch_required_check_sql =
    // language = SQL
    #|SELECT workflow_path
    #|FROM branch_required_check
  let set_invalid_self_approval_sql =
    // language = SQL
    #|UPDATE branch_rule
    #|SET allow_self_approval = 2
  let enable_self_approval_sql =
    // language = SQL
    #|UPDATE branch_rule
    #|SET allow_self_approval = TRUE
  let select_branch_rule_sql =
    // language = SQL
    #|SELECT allow_self_approval
    #|FROM branch_rule
  @db_test.with_ssh_test_db(fresh=true, pool => {
    pool.batch_execute(insert_branch_rule_sql)
    initialize_db(pool)
    {
      let rule = pool.query_one(select_approval_settings_sql)
      assert_eq((rule.get_name("required_approvals") : Int64), 1L)
      assert_false((rule.get_name("allow_self_approval") : Bool))
      assert_eq(
        (
          pool
          .query_one(select_branch_required_check_sql)
          .get_name("workflow_path") : String),
        ".github/workflows/check.yml",
      )
      assert_eq(
        (pool.query_one(select_moonhub_schema_sql).get_name("version") : Int64),
        database_schema_version,
      )
      try pool.execute(set_invalid_self_approval_sql) catch {
        @pgclient.Database(_) => ()
        err => raise err
      } noraise {
        _ => fail("invalid self approval policy accepted")
      }
      ignore(pool.execute(enable_self_approval_sql))
    }
    initialize_db(pool)
    assert_true(
      (
        pool.query_one(select_branch_rule_sql).get_name("allow_self_approval") :
        Bool),
    )
    assert_true(@db_test.foreign_keys_valid(pool))
  })
}
