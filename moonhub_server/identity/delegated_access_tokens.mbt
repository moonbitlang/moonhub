///|
pub(all) struct IssuedRepositoryToken {
  id : Int64
  token : String
  expires_at : String
}

///|
pub fn valid_repository_token(token : String) -> Bool {
  token.length() == 68 &&
  token.has_prefix("mhr_") &&
  token[4:].iter().all(ch => ch.is_ascii_digit() || (ch >= 'a' && ch <= 'f'))
}

///|
/// Mint under the same transaction as the parent, quota and repository checks.
pub async fn issue_repository_token(
  pool : @database.Database,
  parent_token : String,
  repo : @domain.RepoId,
  name : String,
  permission : String,
  minutes : Int64,
) -> IssuedRepositoryToken {
  guard valid_access_token(parent_token) else {
    raise @domain.Unauthorized(message="valid access token required")
  }
  guard valid_token_name(name) &&
    permission is ("read" | "write") &&
    minutes >= 1L &&
    minutes <= 1440L else {
    raise @domain.BadRequest(
      message="invalid repository token name, permission or expiry",
    )
  }
  let token = "mhr_" + random_hex(32)
  pool.with_transaction(tx => {
    @queries.lock_token(tx, hash_token(parent_token))
    let parent = load_access_token(tx.reader(), hash_token(parent_token))
    require_unscoped_token(parent)
    guard parent.permission.can_delegate() else {
      raise @domain.Forbidden(
        message="access token cannot delegate repository permissions",
      )
    }
    require_access_permission(parent, permission)
    let actor = parent.actor
    guard @queries.delegation_target(
        tx,
        actor.id,
        repo.owner,
        repo.name,
        actor.is_site_admin,
        permission,
      )
      is Some(row) else {
      raise @domain.NotFound(message="repository not found or access denied")
    }
    let repository_id = row
    require_token_capacity(tx, actor.id)
    let requested : String = @queries.requested_expiry(tx, minutes)

    let expires_at = if requested.lexical_compare(parent.expires_at) < 0 {
      requested
    } else {
      parent.expires_at
    }
    let id : Int64 = @queries.insert_repository_token(
      tx,
      actor.id,
      name.trim().to_owned(),
      hash_token("repository:" + token),
      permission,
      expires_at,
    )

    ignore(@queries.record_delegation(tx, id, parent.id, repository_id))
    { id, token, expires_at, }
  })
}

///|
pub async fn authenticate_repository_token(
  pool : @database.Database,
  token : String,
  required : String,
  repo : @domain.RepoId,
) -> (@domain.CurrentUser, @domain.RepositoryId?) {
  pool.with_read_snapshot(reader => {
    authenticate_repository(reader, token, required, repo)
  })
}

///|
pub async fn authenticate_repository_token_tx(
  tx : @database.DbTransaction,
  token : String,
  required : String,
  repo : @domain.RepoId,
) -> (@domain.CurrentUser, @domain.RepositoryId?) {
  @queries.lock_token(
    tx,
    hash_token(
      if valid_repository_token(token) {
        "repository:" + token
      } else {
        token
      },
    ),
  )
  authenticate_repository(tx.reader(), token, required, repo)
}

///|
async fn authenticate_repository(
  reader : @database.DbReadSnapshot,
  token : String,
  required : String,
  repo : @domain.RepoId,
) -> (@domain.CurrentUser, @domain.RepositoryId?) {
  let delegated = valid_repository_token(token)
  guard delegated || valid_access_token(token) else {
    raise @domain.Unauthorized(message="valid access token required")
  }
  let access = load_access_token(
    reader,
    hash_token(if delegated { "repository:" + token } else { token }),
  )
  guard delegated == (access.delegation is Some(_)) else {
    raise @domain.Unauthorized(
      message="access token expired, revoked or invalid",
    )
  }
  require_access_permission(access, required)
  if access.repository_id is Some(id) {
    guard @queries.matches_repository(reader, id, repo.owner, repo.name) else {
      raise @domain.NotFound(message="repository not found or access denied")
    }
  }
  (access.actor, access.repository_id)
}
