///|
priv struct Credential {
  username : String
  token_hash : String
}

///|
fn credential(req : @moonback.Request) -> Credential? raise {
  guard req.headers.get("Authorization") is Some(header) else { return None }
  guard header.length() <= 1024 &&
    header.split_once(" ") is Some((scheme, encoded)) &&
    scheme.to_owned().to_lower() == "basic" else {
    raise @domain.Unauthorized(message="Git access token required")
  }
  let decoded = @utf8.decode(@base64.decode(encoded)) catch {
    _ => raise @domain.Unauthorized(message="invalid Git credentials")
  }
  guard decoded.split_once(":") is Some((username, token)) &&
    @identity.valid_access_token(token.to_owned()) else {
    raise @domain.Unauthorized(message="invalid Git credentials")
  }
  Some({
    username: username.to_owned(),
    token_hash: @identity.hash_token(token.to_owned()),
  })
}

///|
fn authorize(
  pool : @database.Database,
  repo : @domain.RepoId,
  credential : Credential?,
  service : Service,
  touch~ : Bool = false,
) -> (@domain.CurrentUser?, @repository.RepositoryScope) raise {
  let write = service is ReceivePack
  if credential is Some(credential) {
    let actor = @identity.authenticate_git_token(
      pool,
      credential.token_hash,
      write~,
      touch~,
    )
    guard credential.username == actor.name_key else {
      raise @domain.Unauthorized(message="invalid Git credentials")
    }
    if write {
      @repository.authorize_repository(pool, actor, repo, @repository.Write)
    }
    (Some(actor), @repository.repository_scope(pool, actor, repo))
  } else {
    guard !write else {
      raise @domain.Unauthorized(message="Git access token required")
    }
    let scope = @repository.readable_repository_scope(pool, None, repo) catch {
      @domain.NotFound(_) =>
        raise @domain.Unauthorized(message="Git access token required")
      err => raise err
    }
    (None, scope)
  }
}
