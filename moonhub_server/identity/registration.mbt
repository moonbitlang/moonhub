///|
pub struct RegistrationCode {
  id : Int64
  code : String
  mnemonic : String
  created_at : String
  expires_at : String
  status : String
  redeemed_by : String?
}

///|
pub struct RegistrationCodePage {
  codes : Array[RegistrationCode]
  total : Int64
  first : Int64
  page : Int64
  pages : Int64
}

///|
let registration_code_rows : String =
  #|SELECT c.id, c.code, c.mnemonic, c.created_at, c.expires_at, u.name_key,
  #|  CASE WHEN c.redeemed_at IS NOT NULL THEN 'Used'
  #|       WHEN c.revoked_at IS NOT NULL THEN 'Revoked'
  #|       WHEN c.expires_at <= datetime('now') THEN 'Expired'
  #|       ELSE 'Available' END AS status
  #|FROM registration_code c LEFT JOIN "user" u ON u.id = c.redeemed_by_user_id

///|
fn registration_code_from_row(row : @database.DbRow) -> RegistrationCode raise {
  {
    id: row.get_name("id"),
    code: row.get_name("code"),
    mnemonic: row.get_name("mnemonic"),
    created_at: row.get_name("created_at"),
    expires_at: row.get_name("expires_at"),
    status: row.get_name("status"),
    redeemed_by: row.get_name("name_key"),
  }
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
  let filtered =
    $|WITH codes AS (\{registration_code_rows}), filtered AS (
    $|  SELECT * FROM codes WHERE (? = '' OR lower(status) = ?)
    $|    AND (instr(lower(mnemonic), lower(?)) > 0 OR instr(lower(COALESCE(name_key, '')), lower(?)) > 0)
    $|)
  pool.with_client(client => {
    client.with_read_snapshot(tx => {
      let row = tx.query_one(
        filtered + " SELECT count(*) AS total FROM filtered",
        params=[status, status, query, query],
      )
      let total : Int64 = row.get_name("total")
      let pages = if total == 0L { 1L } else { (total - 1L) / page_size + 1L }
      let page = page.clamp(min=1L, max=pages)
      let offset = (page - 1L) * page_size
      let codes = tx
        .query_all(
          filtered + " SELECT * FROM filtered ORDER BY id DESC LIMIT ? OFFSET ?",
          params=[status, status, query, query, page_size, offset],
        )
        .map(row => registration_code_from_row(row))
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
    guard client.query_opt(registration_code_rows + " WHERE c.id = ?", params=[
        id,
      ])
      is Some(row) else {
      raise @domain.NotFound(message="registration code not found")
    }
    registration_code_from_row(row)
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
          tx.execute(
            "INSERT INTO registration_code (code, mnemonic, created_by_user_id) VALUES (?, ?, ?)",
            params=["mh-\{random_hex(16)}", mnemonic, actor.id],
          ),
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
    guard client.execute(
        "UPDATE registration_code SET mnemonic = ? WHERE id = ?",
        params=[mnemonic, id],
      ) ==
      1 else {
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
    guard client.execute(
        "UPDATE registration_code SET revoked_at = datetime('now') WHERE id = ? AND redeemed_at IS NULL AND revoked_at IS NULL AND expires_at > datetime('now')",
        params=[id],
      ) ==
      1 else {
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
  user_id : Int64,
) -> Unit {
  guard tx.execute(
      (
        #|UPDATE registration_code SET redeemed_by_user_id = ?, redeemed_at = datetime('now')
        #|WHERE id = ? AND redeemed_at IS NULL AND revoked_at IS NULL AND expires_at > datetime('now')
      ),
      params=[user_id, code_id],
    ) ==
    1 else {
    raise @domain.BadRequest(message=unavailable_registration_code)
  }
}

///|
async fn available_registration_code_id(
  tx : @database.DbTransaction,
  code : String,
) -> Int64 {
  let code = code.trim().to_owned().to_lower()
  guard code.length() == 35 &&
    tx.query_opt(
      (
        #|SELECT id FROM registration_code
        #|WHERE code = ? AND redeemed_at IS NULL AND revoked_at IS NULL AND expires_at > datetime('now')
      ),
      params=[code],
    )
    is Some(row) else {
    raise @domain.BadRequest(message=unavailable_registration_code)
  }
  row.get_name("id")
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
    client.with_transaction(
      tx => {
        let code_id = available_registration_code_id(tx, code)
        let browser_hash = hash_token(browser_secret)
        let recent = tx.query_one(
          (
            #|SELECT COUNT(*) AS count,
            #|  COALESCE(MAX(created_at) > datetime('now', '-1 minute'), FALSE) AS cooling_down
            #|FROM registration_email_verification
            #|WHERE registration_code_id = ? AND created_at > datetime('now', '-1 hour')
          ),
          params=[code_id],
        )
        guard !(recent.get_name("cooling_down") : Bool) &&
          (recent.get_name("count") : Int64) < 5L else {
          raise @domain.BadRequest(
            message="Please wait before requesting another verification email.",
          )
        }
        let verification_code = random_hex(16)
        let row = tx.query_one(
          (
            #|INSERT INTO registration_email_verification (registration_code_id, browser_hash, email, token_hash)
            #|VALUES (?, ?, ?, ?) RETURNING id
          ),
          params=[code_id, browser_hash, email, hash_token(verification_code)],
        )
        let id : Int64 = row.get_name("id")
        let body =
          $|Your MoonHub email verification code is \{verification_code}.
          $|Enter it on the registration page within 30 minutes.
          $|If you did not request this, you can ignore this email.
        ignore(
          tx.execute(
            (
              #|INSERT INTO email_outbox (registration_verification_id, to_email, subject, body, template)
              #|VALUES (?, ?, 'Verify your MoonHub email address', ?, 'registration_verification')
            ),
            params=[id, email, body],
          ),
        )
      },
      immediate=true,
    )
  })
}

///|
pub async fn registration_email(
  pool : @database.Database,
  browser_secret : String,
) -> String? {
  pool.with_client(client => {
    client
    .query_opt(
      (
        #|SELECT v.email FROM registration_email_verification v
        #|JOIN registration_code c ON c.id = v.registration_code_id
        #|WHERE v.browser_hash = ? AND v.expires_at > datetime('now')
        #|  AND c.redeemed_at IS NULL AND c.revoked_at IS NULL AND c.expires_at > datetime('now')
        #|ORDER BY v.id DESC LIMIT 1
      ),
      params=[hash_token(browser_secret)],
    )
    .map(row => row.get_name("email"))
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
    client.with_transaction(
      tx => {
        guard verification_code.length() == 32 &&
          tx.query_opt(
            (
              #|SELECT v.email, v.registration_code_id, v.token_hash
              #|FROM registration_email_verification v
              #|JOIN registration_code c ON c.id = v.registration_code_id
              #|WHERE v.browser_hash = ? AND v.expires_at > datetime('now')
              #|  AND c.redeemed_at IS NULL AND c.revoked_at IS NULL AND c.expires_at > datetime('now')
              #|ORDER BY v.id DESC LIMIT 1
            ),
            params=[browser_hash],
          )
          is Some(verification) &&
          (verification.get_name("token_hash") : String) ==
          hash_token(verification_code) else {
          raise @domain.BadRequest(
            message="The email verification code is invalid or expired.",
          )
        }
        let email : String = verification.get_name("email")
        let code_id : Int64 = verification.get_name("registration_code_id")
        guard tx.query_opt(
            (
              #|SELECT 1 FROM team WHERE name_key = ?
              #|UNION ALL
              #|SELECT 1 FROM invitation WHERE name_key = ? AND invited_user_id IS NULL
              #|  AND status = 'sent' AND expires_at > datetime('now')
              #|LIMIT 1
            ),
            params=[name_key, name_key],
          )
          is None else {
          raise @domain.BadRequest(message="This username is already in use.")
        }
        guard tx.query_opt(
            (
              #|INSERT INTO "user" (name_key, display_name, email, password_hash)
              #|VALUES (?, ?, ?, ?) ON CONFLICT DO NOTHING RETURNING id
            ),
            params=[name_key, display_name, email, hash_password(password)],
          )
          is Some(row) else {
          raise @domain.BadRequest(
            message="This username or email is already in use.",
          )
        }
        let user_id : Int64 = row.get_name("id")
        ensure_personal_namespace(tx, {
          id: user_id,
          name_key,
          display_name,
          is_site_admin: false,
          time_zone: None,
        })
        redeem_registration_code(tx, code_id, user_id)
        create_session_token(tx, user_id)
      },
      immediate=true,
    )
  })
}
