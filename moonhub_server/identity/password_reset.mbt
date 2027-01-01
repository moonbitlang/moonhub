///|
pub async fn request_password_reset(
  pool : @database.Database,
  email : String,
) -> Unit {
  let email = @domain.normalize_email(email)
  guard @domain.valid_email(email) && email.length() <= 254 else { return }
  pool.with_transaction(tx => {
    guard @queries.active_user_id(tx, email) is Some(user) else { return }
    let user_id = user
    // Keep throttling history even after a code is consumed. Requesting a new
    // code does not invalidate an earlier one that is still in transit.
    let recent = @queries.recent_resets(tx, user_id)

    guard !(recent.cooling_down : Bool) && (recent.count : Int64) < 5L else {
      return
    }
    let code = random_hex(16)
    let reset = @queries.insert_reset(tx, user_id, email, hash_token(code))

    let reset_id = reset
    let body =
      $|A password reset was requested for your Moonhub account.
      $|
      $|Reset code: \{code}
      $|
      $|On your Moonhub site, choose Forgot password, then I have a reset code.
      $|Enter your email, this code, and a new password. The code expires in 30 minutes.
      $|If you did not request this, ignore this email. Your password has not changed.
    let _ = @outbox.enqueue_reset(tx, reset_id, email, body)
  })
}

///|
pub fn new_password_error(password : String) -> String? {
  if password.length() < 8 {
    Some("New password must be at least 8 characters.")
  } else if @utf8.encode(password).length() > 72 {
    Some("New password must be at most 72 bytes.")
  } else {
    None
  }
}

///|
pub async fn reset_password(
  pool : @database.Database,
  email : String,
  code : String,
  password : String,
) -> Bool {
  if new_password_error(password) is Some(message) {
    raise @domain.BadRequest(message~)
  }
  let email = @domain.normalize_email(email)
  let code = code.trim().to_owned().to_lower()
  guard code.length() == 32 &&
    code.iter().all(ch => (ch >= '0' && ch <= '9') || (ch >= 'a' && ch <= 'f')) else {
    return false
  }
  // Hash outside the write transaction so user and password_reset row locks are
  // never held during bcrypt work.
  let password_hash = hash_password_async(password)
  pool.with_transaction(tx => {
    guard @queries.reset_user(tx, hash_token(code), email) is Some(reset) else {
      return false
    }
    let user_id = reset
    let _ = @queries.change_password(tx, password_hash, user_id)

    let _ = @queries.revoke_user_sessions(tx, user_id)

    let _ = @queries.revoke_user_tokens(tx, user_id)

    let _ = @queries.revoke_user_device_codes(tx, user_id)
    let _ = @queries.revoke_user_authorization_codes(tx, user_id)

    let _ = @queries.consume_resets(tx, user_id)

    let _ = @outbox.invalidate_resets(tx, user_id)

    let _ = @outbox.enqueue_password_changed(tx, email)

    true
  })
}
