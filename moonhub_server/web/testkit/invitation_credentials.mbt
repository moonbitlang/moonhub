///|
pub async fn seed_legacy_invitation_credentials(
  pool : @database.Database,
) -> Int64 {
  let password = "LegacyInvitation123"
  pool.with_transaction(tx => {
    let row = @db_test.seed_invitation_credentials(
      tx,
      @identity.hash_password(password),
    )
    let id : Int64 = row.id
    ignore(
      @db_test.seed_invitation_mail(
        tx,
        id,
        "One-time password: \{password}\nSign in to accept.",
      ),
    )
    id
  })
}
