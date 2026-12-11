///|
pub async fn seed_registration_code(pool : @database.Database) -> String {
  pool.with_client(client => {
    client
    .query_one(
      (
        #|INSERT INTO registration_code (code)
        #|VALUES (printf('mh-%032x', (SELECT COALESCE(MAX(id), 0) + 1 FROM registration_code)))
        #|RETURNING code
      ),
    )
    .get_name("code")
  })
}
