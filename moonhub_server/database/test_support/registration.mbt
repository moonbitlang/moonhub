///|
pub async fn seed_registration_code(pool : @database.Database) -> String {
  let sql =
    // language = SQL
    #|INSERT INTO registration_code (code)
    #|VALUES
    #|  (
    #|    'mh-' || lpad(
    #|      to_hex(
    #|        (
    #|          SELECT COALESCE(MAX(id), 0) + 1
    #|          FROM registration_code
    #|        )
    #|      ),
    #|      32,
    #|      '0'
    #|    )
    #|  )
    #|RETURNING code
  pool.query_one(sql).get_name("code")
}
