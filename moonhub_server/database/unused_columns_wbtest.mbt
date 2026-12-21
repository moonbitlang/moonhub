///|
async test "fresh installs and upgrades from 76 and 79 omit unused columns" {
  @test_support.with_ssh_test_db(fresh=true, pool => {
    let columns =
      #|SELECT 1 FROM information_schema.columns
      #|WHERE table_schema = current_schema() AND (table_name, column_name) IN (
      #|  ('session', 'last_seen_at'), ('merge_request', 'reviews_poll_after'),
      #|  ('email_outbox', 'payload'), ('repository', 'display_name'), ('repository', 'git_path'))
    for version in [79L, 76L] {
      pool.with_client(client => {
        assert_true(client.query_all(columns).is_empty())
        client.batch_execute(
          (
            #|ALTER TABLE session ADD COLUMN last_seen_at TEXT;
            #|ALTER TABLE merge_request ADD COLUMN reviews_poll_after BIGINT NOT NULL DEFAULT 0;
            #|ALTER TABLE email_outbox ADD COLUMN payload TEXT NOT NULL DEFAULT '{}';
            #|ALTER TABLE repository
            #|  ADD COLUMN display_name TEXT CHECK (display_name IS NULL OR display_name <> ''),
            #|  ADD COLUMN git_path TEXT CHECK (git_path IS NULL OR git_path <> '');
          ),
        )
        if version == 76L {
          @test_support.revert_pipeline_scheduling_schema(client)
          client.batch_execute(
            "ALTER TABLE access_token ADD COLUMN last_used_at TEXT",
          )
        }
        ignore(
          client.execute("UPDATE moonhub_schema SET version = ?", params=[
            version,
          ]),
        )
        assert_eq(client.query_all(columns).length(), 5)
      })
      initialize_db(pool)
      pool.with_client(client => {
        assert_true(client.query_all(columns).is_empty())
        assert_eq(
          (
            client
            .query_one("SELECT version FROM moonhub_schema")
            .get_name("version") : Int64),
          database_schema_version,
        )
      })
    }
  })
}
