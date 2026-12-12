///|
async test "PostgreSQL and SQLite upgrades from schema 71 preserve full mirrors and schedule exact branch changes" {
  @test_support.with_ssh_test_db(db => {
    db.with_client(client => {
      @test_support.revert_mirror_branch_schema(client)
      if @test_support.postgres_test_configured() {
        // Ensure the migration replaces both functions on existing triggers.
        client.batch_execute(
          (
            #|CREATE OR REPLACE FUNCTION mh_mirror_ref_ready() RETURNS trigger
            #|LANGUAGE plpgsql AS $$ BEGIN RETURN NEW; END; $$;
            #|CREATE OR REPLACE FUNCTION mh_mirror_merge_push() RETURNS trigger
            #|LANGUAGE plpgsql AS $$ BEGIN RETURN NEW; END; $$;
            #|UPDATE moonhub_schema SET version=71;
          ),
        )
      } else {
        client.batch_execute("PRAGMA user_version=71")
      }
      client.batch_execute(
        (
          #|INSERT INTO repository_mirror(repository_id,creator_id,url,active,force_push,prune,status)
          #|VALUES(1,1,'git@source.example:org/full.git',1,1,1,'succeeded');
        ),
      )
    })
    initialize_db(db)
    initialize_db(db)
    require_current_schema(db)
    db.with_client(client => {
      let full = client.query_one(
        "SELECT branch,force_push,prune FROM repository_mirror",
      )
      assert_eq((full.get_name("branch") : String?), None)
      assert_true((full.get_name("force_push") : Bool))
      assert_true((full.get_name("prune") : Bool))
      client.batch_execute(
        (
          #|INSERT INTO repository_mirror(repository_id,creator_id,url,active,force_push,prune,status,branch)
          #|VALUES (1,1,'git@source.example:org/main.git',1,0,0,'syncing','main'),
          #|       (1,1,'git@source.example:org/next.git',1,0,0,'succeeded','feature/next'),
          #|       (1,1,'git@source.example:org/off.git',0,0,0,'disabled','main'),
          #|       (2,1,'git@source.example:org/other.git',1,0,0,'succeeded','main');
          #|INSERT INTO mirror_ref_intent(repository_id,source_key,reference,old_sha,new_sha,state)
          #|VALUES (1,'push','refs/tags/main','old','new','prepared'),
          #|       (1,'push','refs/heads/Main','old','new','prepared'),
          #|       (1,'push','refs/heads/main','old','new','prepared');
          #|UPDATE mirror_ref_intent SET state='ready';
        ),
      )
      let generations = async fn() {
        client
        .query_all("SELECT generation FROM repository_mirror ORDER BY id")
        .map(row => (row.get_name("generation") : Int64))
      }
      assert_eq(generations(), [4L, 2L, 1L, 1L, 1L])
      client.batch_execute(
        (
          #|INSERT INTO merge_request(id,repository_id,number,author_id,title,source_branch,target_branch)
          #|VALUES (1,1,1,1,'First','topic','feature/next'),(2,1,2,1,'Second','topic','main');
          #|INSERT INTO merge_activity(merge_request_id,actor_id,kind) VALUES (1,1,'merged'),(2,1,'opened');
        ),
      )
      assert_eq(generations(), [5L, 2L, 2L, 1L, 1L])
      client.batch_execute(
        "INSERT INTO merge_activity(merge_request_id,actor_id,kind) VALUES (2,1,'merged')",
      )
      assert_eq(generations(), [6L, 3L, 2L, 1L, 1L])
      let statuses : Array[String] = client
        .query_all("SELECT status FROM repository_mirror ORDER BY id")
        .map(row => row.get_name("status"))
      assert_eq(statuses, [
        "pending", "syncing", "pending", "disabled", "succeeded",
      ])
      for change in ["branch=''", "force_push=1", "prune=1"] {
        try
          client.execute(
            "UPDATE repository_mirror SET " + change + " WHERE branch='main'",
          )
        catch {
          @moondb.QueryError(_) => ()
          @moondb.Server(detail) => assert_eq(detail.sqlstate, Some("23514"))
          err => raise err
        } noraise {
          _ => fail("single-branch mirror accepted " + change)
        }
      }
    })
  })
}
