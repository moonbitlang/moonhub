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
  pool.with_client(client => {
    client.with_transaction(
      tx => {
        let parent = load_access_token(tx.reader(), hash_token(parent_token))
        require_unscoped_token(parent)
        guard parent.permission
          .split(",")
          .any(permission => {
            ["read", "write", "execute", "merge"].contains(
              permission.to_owned(),
            )
          }) else {
          raise @domain.Forbidden(
            message="access token cannot delegate repository permissions",
          )
        }
        require_access_permission(parent, permission)
        let actor = parent.actor
        guard tx.query_opt(
            (
              #|SELECT r.id FROM repository r
              #|JOIN team t ON t.id = r.team_id
              #|LEFT JOIN team_member m ON m.team_id = t.id AND m.user_id = ?
              #|WHERE t.name_key = ? AND r.name = ? AND r.ready = 1
              #|  AND (? = 1 OR m.role IN ('owner', 'admin', 'member') OR (? = 'read' AND r.visibility = 'public'))
            ),
            params=[
              actor.id,
              repo.owner,
              repo.name,
              if actor.is_site_admin {
                1L
              } else {
                0L
              },
              permission,
            ],
          )
          is Some(row) else {
          raise @domain.NotFound(
            message="repository not found or access denied",
          )
        }
        let repository_id : Int64 = row.get_name("id")
        require_token_capacity(tx, actor.id)
        let requested : String = tx
          .query_one("SELECT datetime('now', ?) AS expiry", params=[
            "+\{minutes} minutes",
          ])
          .get_name("expiry")
        let expires_at = if requested.lexical_compare(parent.expires_at) < 0 {
          requested
        } else {
          parent.expires_at
        }
        let id : Int64 = tx
          .query_one(
            "INSERT INTO access_token(user_id, name, token_hash, permission, expires_at) VALUES (?, ?, ?, ?, ?) RETURNING id",
            params=[
              actor.id,
              name.trim().to_owned(),
              hash_token("repository:" + token),
              permission,
              expires_at,
            ],
          )
          .get_name("id")
        ignore(
          tx.execute(
            "INSERT INTO delegated_access_token(token_id, parent_token_id, repository_id) VALUES (?, ?, ?)",
            params=[id, parent.id, repository_id],
          ),
        )
        { id, token, expires_at, }
      },
      immediate=true,
    )
  })
}

///|
pub async fn authenticate_repository_token(
  pool : @database.Database,
  token : String,
  required : String,
  repo : @domain.RepoId,
) -> (@domain.CurrentUser, Int64?) {
  pool.with_client(client => {
    client.with_read_snapshot(reader => {
      authenticate_repository(reader, token, required, repo)
    })
  })
}

///|
pub async fn authenticate_repository_token_tx(
  tx : @database.DbTransaction,
  token : String,
  required : String,
  repo : @domain.RepoId,
) -> (@domain.CurrentUser, Int64?) {
  authenticate_repository(tx.reader(), token, required, repo)
}

///|
async fn authenticate_repository(
  reader : @database.DbReadSnapshot,
  token : String,
  required : String,
  repo : @domain.RepoId,
) -> (@domain.CurrentUser, Int64?) {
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
    guard reader.query_opt(
        (
          #|SELECT r.id FROM repository r JOIN team t ON t.id = r.team_id
          #|WHERE r.id = ? AND t.name_key = ? AND r.name = ? AND r.ready = 1
        ),
        params=[id, repo.owner, repo.name],
      )
      is Some(_) else {
      raise @domain.NotFound(message="repository not found or access denied")
    }
  }
  (access.actor, access.repository_id)
}
