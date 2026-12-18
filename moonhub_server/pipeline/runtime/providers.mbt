///|
pub(all) suberror ExecutionError {
  Conflict(String)
  LogLimit
}

///|
pub struct Coordinator {
  priv pool : @database.Database
  priv clock : () -> Int64
}

///|
pub fn Coordinator::new(
  pool : @database.Database,
  clock~ : () -> Int64 = () => @env.now().reinterpret_as_int64(),
) -> Coordinator {
  { pool, clock, }
}

///|
#derive(Debug)
pub struct Provider {
  id : Int64
  name : String
  paused : Bool
  revoked : Bool
  labels : Array[String]
  scope : ProviderScope
  repositories : Array[String]
  last_seen_ms : Int64?
  online : Bool
  mode : String
}

///|
#derive(Eq, Debug)
pub enum ProviderScope {
  SelectedRepositories
  AllRepositories
}

///|
pub fn ProviderScope::parse(value : String) -> ProviderScope raise {
  match value {
    "selected" => SelectedRepositories
    "all" => AllRepositories
    _ =>
      raise @domain.BadRequest(
        message="Provider scope must be selected or all.",
      )
  }
}

///|
pub fn ProviderScope::value(self : ProviderScope) -> String {
  match self {
    SelectedRepositories => "selected"
    AllRepositories => "all"
  }
}

///|
let provider_contact_window_ms : Int64 = 60000L

///|
fn check_token(token : String) -> Unit raise {
  guard token.length() == 64 &&
    token.iter().all(ch => ch.is_ascii_digit() || (ch >= 'a' && ch <= 'f')) else {
    raise @domain.Unauthorized(message="invalid runner credentials")
  }
}

///|
async fn require_provider_admin(
  pool : @database.Database,
  actor : @domain.CurrentUser,
) -> Unit {
  let current = @identity.active_user_by_name(pool, actor.name_key)
  guard current.id == actor.id && current.is_site_admin else {
    raise @domain.Forbidden(
      message="site administrator required to manage providers",
    )
  }
}

///|
fn provider_from_record(
  repositories : Array[String],
  labels : Array[String],
  row : @queries.ProviderRecord,
  now : Int64,
) -> Provider raise {
  let id : Int64 = row.id
  let seen : Int64? = row.last_seen_ms
  {
    id,
    name: row.name,
    mode: row.mode,
    paused: row.paused,
    revoked: row.revoked,
    scope: ProviderScope::parse(row.repository_scope),
    repositories,
    last_seen_ms: seen,
    online: seen is Some(seen) &&
    seen <= now &&
    now - seen < provider_contact_window_ms,
    labels,
  }
}

///|
pub async fn Coordinator::create_provider(
  self : Coordinator,
  actor : @domain.CurrentUser,
  name : String,
  token : String,
  labels : Array[String],
  repositories : Array[@domain.RepoId],
  scope~ : ProviderScope = SelectedRepositories,
) -> Provider {
  require_provider_admin(self.pool, actor)
  check_token(token)
  guard @domain.valid_segment(name) && name.length() <= 64 else {
    raise @domain.BadRequest(message="invalid provider name")
  }
  let labels = normalize_provider_labels(labels)
  guard scope != AllRepositories || repositories.is_empty() else {
    raise @domain.BadRequest(
      message="All-repository scope cannot include a repository list.",
    )
  }
  let repository_ids = [
    for repo in repositories => {
      @repository.repository_scope(self.pool, actor, repo).id
    }
  ]
  self.pool.with_client(client => {
    client.with_transaction(tx => {
      guard @queries.provider_exists(tx, name, @identity.hash_token(token))
        is None &&
        @queries.provider_token_conflict(tx, @identity.hash_token(token))
        is None else {
        raise Conflict("provider name or credential already exists")
      }
      let id : Int64 = @queries.insert_provider(
        tx,
        name,
        @identity.hash_token(token),
        scope.value(),
      )
      for label in labels {
        let _ = @queries.add_label(tx, id, label)
      }
      for repository_id in repository_ids {
        let _ = @queries.add_repository(tx, id, repository_id)
      }
      let provider = @queries.provider_by_id(tx, id)
      provider_from_record(
        @queries.provider_repositories_tx(tx, provider.id),
        @queries.provider_labels_tx(tx, provider.id),
        provider,
        (self.clock)(),
      )
    })
  })
}

///|
fn normalize_provider_labels(labels : Array[String]) -> Array[String] raise {
  let labels = labels.map(label => label.to_lower())
  guard labels.contains("self-hosted") &&
    ["linux", "windows", "macos"].filter(os => labels.contains(os)).length() ==
    1 &&
    labels.length() <= 8 &&
    labels.all(label => {
      !label.is_empty() &&
      label.length() <= 64 &&
      label
      .iter()
      .all(ch => {
        ch.is_ascii_alphabetic() ||
        ch.is_ascii_digit() ||
        ch == '_' ||
        ch == '-' ||
        ch == '.'
      })
    }) else {
    raise @domain.BadRequest(
      message="Use up to 8 labels (1-64 letters, digits, underscores, dots or hyphens each), including self-hosted and exactly one of linux, windows or macos.",
    )
  }
  labels
}

///|
fn validate_macos_asg_labels(labels : Array[String]) -> Unit raise {
  guard labels.contains("macos") &&
    labels.contains("arm64") &&
    !labels.contains("x64") &&
    !labels.contains("macos-14") else {
    raise @domain.BadRequest(
      message="macOS ASG providers require macos and arm64 labels and support macOS 15.",
    )
  }
}

///|
pub async fn Coordinator::set_provider_labels(
  self : Coordinator,
  actor : @domain.CurrentUser,
  id : Int64,
  labels : Array[String],
) -> Unit {
  require_provider_admin(self.pool, actor)
  let labels = normalize_provider_labels(labels)
  let now = (self.clock)()
  self.pool.with_client(client => {
    client.with_transaction(tx => {
      guard @queries.configured_provider(tx, id) is Some(row) else {
        raise @domain.NotFound(message="provider not found")
      }
      if row.settings.execution_mode().bind(disposable_runner_os) ==
        Some("macos") {
        validate_macos_asg_labels(labels)
      }
      validate_environment_provider_labels(tx, id, labels)
      let _ = @queries.clear_labels(tx, id)
      for label in labels {
        let _ = @queries.add_label(tx, id, label)
      }
      // Match claim's all-labels rule and cancel obsolete leases atomically.
      let _ = @queries.expire_provider_attempts(tx, now, id)
    })
  })
}

///|
pub async fn Coordinator::ensure_provider(
  self : Coordinator,
  actor : @domain.CurrentUser,
  name : String,
  token : String,
  labels : Array[String],
  repositories : Array[@domain.RepoId],
  scope~ : ProviderScope? = None,
  preserve_existing~ : Bool = false,
) -> Provider {
  require_provider_admin(self.pool, actor)
  check_token(token)
  guard @domain.valid_segment(name) && name.length() <= 64 else {
    raise @domain.BadRequest(message="invalid provider name")
  }
  let hash = @identity.hash_token(token)
  self.pool.with_client(client => {
    client.with_transaction(tx => {
      let existing = @queries.provider_named(tx, name)
      if existing is Some(row) {
        guard (row.token_hash : String) == hash else {
          raise Conflict("provider name exists with a different credential")
        }
        guard !(row.revoked : Bool) else {
          raise Conflict("provider is revoked")
        }
        if preserve_existing {
          return {
            let provider = row
            provider_from_record(
              @queries.provider_repositories_tx(tx, provider.id),
              @queries.provider_labels_tx(tx, provider.id),
              provider,
              (self.clock)(),
            )
          }
        }
      }
      let labels = normalize_provider_labels(labels)
      guard scope != Some(AllRepositories) || repositories.is_empty() else {
        raise @domain.BadRequest(
          message="All-repository scope cannot include a repository list.",
        )
      }
      let repository_ids = [
        for repo in repositories => {
          @repository.repository_scope_tx(tx, actor, repo).id
        }
      ]
      let row = if existing is Some(row) {
        row
      } else {
        guard @queries.new_provider_conflict(tx, hash) is None else {
          raise Conflict("provider credential is already in use")
        }
        @queries.ensure_provider(tx, name, hash)
      }
      let id : Int64 = row.id
      validate_environment_provider_labels(tx, id, labels)
      for label in labels {
        let _ = @queries.add_label(tx, id, label)
      }
      for repository_id in repository_ids {
        let _ = @queries.add_repository(tx, id, repository_id)
      }
      if scope is Some(scope) {
        ignore(@queries.ensure_scope(tx, scope.value(), id))
        if scope == AllRepositories {
          ignore(@queries.clear_provider_repositories(tx, id))
        }
        cancel_unscoped_attempts(tx, id, (self.clock)())
      }
      let provider = @queries.provider_by_id(tx, id)
      provider_from_record(
        @queries.provider_repositories_tx(tx, provider.id),
        @queries.provider_labels_tx(tx, provider.id),
        provider,
        (self.clock)(),
      )
    })
  })
}

///|
pub async fn Coordinator::list_providers(
  self : Coordinator,
  actor : @domain.CurrentUser,
) -> Array[Provider] {
  require_provider_admin(self.pool, actor)
  self.pool.with_client(client => {
    let rows = @queries.all_providers(client)
    [
      for row in rows => {
        let provider = row
        provider_from_record(
          @queries.provider_repositories_client(client, provider.id),
          @queries.provider_labels_client(client, provider.id),
          provider,
          (self.clock)(),
        )
      }
    ]
  })
}

///|
async fn authenticate_provider(
  tx : @database.DbReadSnapshot,
  token : String,
) -> @queries.ProviderRecord {
  check_token(token)
  let row = @queries.provider_by_token(tx, @identity.hash_token(token))
  guard row is Some(row) else {
    raise @domain.Unauthorized(message="invalid runner credentials")
  }
  row
}

///|
pub async fn Coordinator::set_provider_paused(
  self : Coordinator,
  actor : @domain.CurrentUser,
  id : Int64,
  paused : Bool,
) -> Unit {
  require_provider_admin(self.pool, actor)
  self.pool.with_client(client => {
    guard @queries.pause_provider(client, paused, id) == 1 else {
      raise @domain.NotFound(message="provider not found")
    }
  })
}

///|
pub async fn Coordinator::revoke_provider(
  self : Coordinator,
  actor : @domain.CurrentUser,
  id : Int64,
) -> Unit {
  require_provider_admin(self.pool, actor)
  let now = (self.clock)()
  self.pool.with_client(client => {
    client.with_transaction(tx => {
      guard @queries.revoke_provider(tx, id) == 1 else {
        raise @domain.NotFound(message="provider not found")
      }
      let _ = @queries.cancel_revoked_attempts(tx, now, id)
    })
  })
}

///|
pub async fn Coordinator::require_active_provider(
  self : Coordinator,
  actor : @domain.CurrentUser,
  id : Int64,
) -> Provider {
  require_provider_admin(self.pool, actor)
  self.pool.with_client(client => {
    guard @queries.active_provider(client, id) is Some(row) else {
      raise @domain.NotFound(message="provider not found")
    }
    let provider = row
    provider_from_record(
      @queries.provider_repositories_client(client, provider.id),
      @queries.provider_labels_client(client, provider.id),
      provider,
      (self.clock)(),
    )
  })
}
