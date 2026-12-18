///|
pub using @queries {type RegistrationCode}

///|
pub struct RegistrationCodePage {
  codes : Array[RegistrationCode]
  total : Int64
  first : Int64
  page : Int64
  pages : Int64
}

///|
pub async fn list_registration_codes(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  query~ : String = "",
  status~ : String = "",
  page~ : Int64 = 1L,
) -> RegistrationCodePage {
  guard actor.is_site_admin else {
    raise @domain.Forbidden(message="site administrator required")
  }
  let page_size = 25L

  pool.with_client(client => {
    client.with_read_snapshot(tx => {
      let row = @queries.count_codes(tx, status, query)

      let total = row
      let pages = if total == 0L { 1L } else { (total - 1L) / page_size + 1L }
      let page = page.clamp(min=1L, max=pages)
      let offset = (page - 1L) * page_size
      let codes = @queries.list_codes(tx, status, query, page_size, offset)

      { codes, total, first: offset + 1L, page, pages, }
    })
  })
}

///|
pub async fn get_registration_code(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  id : Int64,
) -> RegistrationCode {
  guard actor.is_site_admin else {
    raise @domain.Forbidden(message="site administrator required")
  }
  pool.with_client(client => {
    guard @queries.find_code(client, id) is Some(row) else {
      raise @domain.NotFound(message="registration code not found")
    }
    row
  })
}

///|
pub async fn generate_registration_codes(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  count : Int32,
  mnemonic : String,
) -> Unit {
  guard actor.is_site_admin else {
    raise @domain.Forbidden(message="site administrator required")
  }
  guard count >= 1 && count <= 100 else {
    raise @domain.BadRequest(
      message="Generate between 1 and 100 codes at a time.",
    )
  }
  let mnemonic = registration_mnemonic(mnemonic)
  pool.with_client(client => {
    client.with_transaction(tx => {
      for _ in 0..<count {
        ignore(
          @queries.insert_code(tx, "mh-\{random_hex(16)}", mnemonic, actor.id),
        )
      }
    })
  })
}

///|
fn registration_mnemonic(text : String) -> String raise {
  let mnemonic = text.trim().to_owned()
  guard mnemonic.length() <= 120 else {
    raise @domain.BadRequest(
      message="Enter a mnemonic of at most 120 characters.",
    )
  }
  mnemonic
}

///|
pub async fn set_registration_code_mnemonic(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  id : Int64,
  mnemonic : String,
) -> Unit {
  guard actor.is_site_admin else {
    raise @domain.Forbidden(message="site administrator required")
  }
  let mnemonic = registration_mnemonic(mnemonic)
  pool.with_client(client => {
    guard @queries.set_mnemonic(client, mnemonic, id) == 1 else {
      raise @domain.NotFound(message="registration code not found")
    }
  })
}

///|
pub async fn revoke_registration_code(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  id : Int64,
) -> Unit {
  guard actor.is_site_admin else {
    raise @domain.Forbidden(message="site administrator required")
  }
  pool.with_client(client => {
    guard @queries.revoke_code(client, id) == 1 else {
      raise @domain.NotFound(message="unused registration code not found")
    }
  })
}

///|
let unavailable_registration_code = "Enter a valid, unused registration invitation code."

///|
async fn redeem_registration_code(
  tx : @database.DbTransaction,
  code_id : Int64,
  user_id : @domain.UserId,
) -> Unit {
  guard @queries.redeem_code(tx, user_id, code_id) == 1 else {
    raise @domain.BadRequest(message=unavailable_registration_code)
  }
}

///|
async fn available_registration_code_id(
  tx : @database.DbTransaction,
  code : String,
) -> Int64 {
  let code = code.trim().to_owned().to_lower()
  guard code.length() == 35 && @queries.available_code(tx, code) is Some(row) else {
    raise @domain.BadRequest(message=unavailable_registration_code)
  }
  row
}

///|
pub async fn request_registration_email(
  pool : @database.Database,
  browser_secret : String,
  code : String,
  email : String,
) -> Unit {
  let email = @domain.normalize_email(email)
  guard @domain.valid_email(email) else {
    raise @domain.BadRequest(message="Enter a valid email address.")
  }
  pool.with_client(client => {
    client.with_transaction(tx => {
      let code_id = available_registration_code_id(tx, code)
      let browser_hash = hash_token(browser_secret)
      let recent = @queries.recent_verifications(tx, code_id)

      guard !(recent.cooling_down : Bool) && (recent.count : Int64) < 5L else {
        raise @domain.BadRequest(
          message="Please wait before requesting another verification email.",
        )
      }
      let verification_code = random_hex(16)
      let row = @queries.insert_verification(
        tx,
        code_id,
        browser_hash,
        email,
        hash_token(verification_code),
      )

      let id = row
      let body =
        $|Your MoonHub email verification code is \{verification_code}.
        $|Enter it on the registration page within 30 minutes.
        $|If you did not request this, you can ignore this email.
      ignore(@outbox.enqueue_verification(tx, id, email, body))
    })
  })
}

///|
pub async fn registration_email(
  pool : @database.Database,
  browser_secret : String,
) -> String? {
  pool.with_client(client => {
    @queries.registration_email(client, hash_token(browser_secret))
  })
}

///|
pub async fn register_user(
  pool : @database.Database,
  browser_secret : String,
  verification_code : String,
  name_key : String,
  display_name : String,
  password : String,
) -> String {
  let name_key = name_key.trim().to_owned()
  let display_name = display_name.trim().to_owned()
  guard @domain.valid_name_key(name_key) else {
    raise @domain.BadRequest(
      message="Enter a valid username; assets, api and twirp are reserved for system routes.",
    )
  }
  guard !display_name.is_empty() && display_name.length() <= 120 else {
    raise @domain.BadRequest(
      message="Enter a display name of at most 120 characters.",
    )
  }
  if new_password_error(password) is Some(message) {
    raise @domain.BadRequest(message~)
  }
  let verification_code = verification_code.trim().to_owned().to_lower()
  let browser_hash = hash_token(browser_secret)
  pool.with_client(client => {
    client.with_transaction(tx => {
      guard verification_code.length() == 32 &&
        @queries.find_verification(tx, browser_hash) is Some(verification) &&
        (verification.token_hash : String) == hash_token(verification_code) else {
        raise @domain.BadRequest(
          message="The email verification code is invalid or expired.",
        )
      }
      let email : String = verification.email
      let code_id : Int64 = verification.registration_code_id
      guard !@queries.username_reserved(tx, name_key) else {
        raise @domain.BadRequest(message="This username is already in use.")
      }
      guard @queries.register_user(
          tx,
          name_key,
          display_name,
          email,
          hash_password(password),
        )
        is Some(row) else {
        raise @domain.BadRequest(
          message="This username or email is already in use.",
        )
      }
      let user_id = row
      ensure_personal_namespace(tx, {
        id: user_id,
        name_key,
        display_name,
        is_site_admin: false,
        time_zone: None,
      })
      redeem_registration_code(tx, code_id, user_id)
      create_session_token(tx, user_id)
    })
  })
}
