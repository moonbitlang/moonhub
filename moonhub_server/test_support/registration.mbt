///|
pub async fn seed_registration_code(pool : @database.Database) -> String {
  let next_id = "(SELECT COALESCE(MAX(id), 0) + 1 FROM registration_code)"
  let code = "'mh-' || lpad(to_hex(\{next_id}), 32, '0')"
  pool.with_client(client => {
    client
    .query_one(
      "INSERT INTO registration_code (code) VALUES (\{code}) RETURNING code",
    )
    .get_name("code")
  })
}
