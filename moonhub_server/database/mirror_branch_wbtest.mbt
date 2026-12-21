///|
async test "PostgreSQL current mirrors preserve full mirrors and schedule exact branch changes" {
  @db_test.with_ssh_test_db(fresh=true, db => {
    db.batch_execute(
      (
        #|INSERT INTO repository_mirror(repository_id,creator_id,url,active,force_push,prune,status)
        #|VALUES(1,1,'git@source.example:org/full.git',TRUE,TRUE,TRUE,'succeeded');
      ),
    )
    initialize_db(db)
    initialize_db(db)
    require_current_schema(db)
    let full = db.query_one(
      "SELECT branch,force_push,prune FROM repository_mirror",
    )
    assert_eq((full.get_name("branch") : String?), None)
    assert_true((full.get_name("force_push") : Bool))
    assert_true((full.get_name("prune") : Bool))
    db.batch_execute(
      (
        #|INSERT INTO repository_mirror(repository_id,creator_id,url,active,force_push,prune,status,branch)
        #|VALUES (1,1,'git@source.example:org/main.git',TRUE,FALSE,FALSE,'syncing','main'),
        #|       (1,1,'git@source.example:org/next.git',TRUE,FALSE,FALSE,'succeeded','feature/next'),
        #|       (1,1,'git@source.example:org/off.git',FALSE,FALSE,FALSE,'disabled','main'),
        #|       (2,1,'git@source.example:org/other.git',TRUE,FALSE,FALSE,'succeeded','main');
        #|INSERT INTO mirror_ref_intent(repository_id,source_key,reference,old_sha,new_sha,state)
        #|VALUES (1,'push','refs/tags/main','old','new','prepared'),
        #|       (1,'push','refs/heads/Main','old','new','prepared'),
        #|       (1,'push','refs/heads/main','old','new','prepared');
        #|UPDATE mirror_ref_intent SET state='ready';
      ),
    )
    let generations = async fn() {
      db
      .query_all("SELECT generation FROM repository_mirror ORDER BY id")
      .map(row => (row.get_name("generation") : Int64))
    }
    assert_eq(generations(), [4L, 2L, 1L, 1L, 1L])
    db.batch_execute(
      (
        #|INSERT INTO merge_request(id,repository_id,number,author_id,title,source_branch,target_branch)
        #|VALUES (1,1,1,1,'First','topic','feature/next'),(2,1,2,1,'Second','topic','main');
        #|INSERT INTO merge_activity(merge_request_id,actor_id,kind) VALUES (1,1,'merged'),(2,1,'opened');
      ),
    )
    assert_eq(generations(), [5L, 2L, 2L, 1L, 1L])
    db.batch_execute(
      "INSERT INTO merge_activity(merge_request_id,actor_id,kind) VALUES (2,1,'merged')",
    )
    assert_eq(generations(), [6L, 3L, 2L, 1L, 1L])
    let statuses : Array[String] = db
      .query_all("SELECT status FROM repository_mirror ORDER BY id")
      .map(row => row.get_name("status"))
    assert_eq(statuses, [
      "pending", "syncing", "pending", "disabled", "succeeded",
    ])
    for change in ["branch=''", "force_push=TRUE", "prune=TRUE"] {
      try
        db.execute(
          "UPDATE repository_mirror SET " + change + " WHERE branch='main'",
        )
      catch {
        @pgclient.RowCount(_) => ()
        @pgclient.Database(detail) => assert_eq(detail.code, Some("23514"))
        err => raise err
      } noraise {
        _ => fail("single-branch mirror accepted " + change)
      }
    }
  })
}
