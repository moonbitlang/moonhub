///|
async test "baseline stores image and file attachments and cascades references" {
  let insert_user_sql =
    // language = SQL
    #|INSERT INTO "user" (id, name_key, display_name, password_hash)
    #|VALUES (1, 'alice', 'Alice', 'hash');
    #|
    #|INSERT INTO team (id, name_key, display_name, kind)
    #|VALUES (1, 'alice', 'Alice', 'personal');
    #|
    #|INSERT INTO repository (id, team_id, name)
    #|VALUES (1, 1, 'demo');
    #|
    #|INSERT INTO issue (id, repository_id, number, author_id, title)
    #|VALUES (1, 1, 1, 1, 'Images');
  let insert_image_sql =
    // language = SQL
    #|INSERT INTO attachment (
    #|  id,
    #|  repository_id,
    #|  uploader_id,
    #|  filename,
    #|  media_type,
    #|  byte_size,
    #|  sha256,
    #|  ready,
    #|  claimed
    #|)
    #|VALUES ($1, 1, 1, 'image.png', 'image/png', 42, 'digest', 1, $2)
  let insert_attachment_reference_sql =
    // language = SQL
    #|INSERT INTO attachment_reference (attachment_id, issue_id)
    #|VALUES ($1, 1)
  let select_attachment_details_sql =
    // language = SQL
    #|SELECT filename, byte_size, claimed
    #|FROM attachment
    #|WHERE id = $1
  let select_issue_attachment_sql =
    // language = SQL
    #|SELECT attachment_id
    #|FROM attachment_reference
    #|WHERE issue_id = 1
  let select_claimed_sql =
    // language = SQL
    #|SELECT claimed
    #|FROM attachment
    #|WHERE id = $1
  let insert_attachment_sql =
    // language = SQL
    #|INSERT INTO attachment (id, repository_id, uploader_id, filename, media_type, byte_size, sha256)
    #|VALUES ($1, 1, 1, 'archive.zip', 'application/octet-stream', 26214400, 'digest')
  let delete_issue_sql =
    // language = SQL
    #|DELETE FROM issue
    #|WHERE id = 1
  let select_attachment_reference_sql =
    // language = SQL
    #|SELECT *
    #|FROM attachment_reference
  let select_attachment_sql =
    // language = SQL
    #|SELECT id
    #|FROM attachment
  @async.with_task_group(group => {
    let pool = open_configured_database(
      group,
      postgres_config=@db_test.test_database_config(group),
    )
    defer pool.close()
    initialize_db(pool)
    let linked = "".pad_start(64, 'a')
    let pending = "".pad_start(64, 'b')
    {
      pool.batch_execute(insert_user_sql)
      for (id, claimed) in [(linked, true), (pending, false)] {
        ignore(pool.execute(insert_image_sql, params=[id, claimed]))
      }
      ignore(pool.execute(insert_attachment_reference_sql, params=[linked]))
    }
    initialize_db(pool)
    assert_eq(pool.query_all(select_attachment_sql).length(), 2)
    let row = pool.query_one(select_attachment_details_sql, params=[linked])
    assert_eq((row.get_name("filename") : String), "image.png")
    assert_eq((row.get_name("byte_size") : Int64), 42L)
    assert_eq((row.get_name("claimed") : Bool), true)
    assert_eq(
      (
        pool.query_one(select_issue_attachment_sql).get_name("attachment_id") :
        String),
      linked,
    )
    assert_eq(
      (
        pool.query_one(select_claimed_sql, params=[pending]).get_name("claimed") :
        Bool),
      false,
    )
    ignore(pool.execute(insert_attachment_sql, params=["".pad_start(64, 'c')]))
    assert_true(@db_test.foreign_keys_valid(pool))
    ignore(pool.execute(delete_issue_sql))
    assert_true(pool.query_all(select_attachment_reference_sql).is_empty())
    assert_eq(pool.query_all(select_attachment_sql).length(), 3)
  })
}
