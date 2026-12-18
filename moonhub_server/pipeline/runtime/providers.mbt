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
async fn provider_from_row(
  query_all : async (String, Array[&@database.DbParam]) -> Array[
    @database.DbRow,
  ],
  row : @database.DbRow,
  now : Int64,
) -> Provider {
  let id : Int64 = row.get_name("id")
  let seen : Int64? = row.get_name("last_seen_ms")
  {
    id,
    name: row.get_name("name"),
    mode: row.get_name("mode"),
    paused: row.get_name("paused"),
    revoked: row.get_name("revoked"),
    scope: ProviderScope::parse(row.get_name("repository_scope")),
    repositories: query_all(
      "SELECT t.name_key AS owner, r.name FROM pipeline_provider_repository g JOIN repository r ON r.id = g.repository_id JOIN team t ON t.id = r.team_id WHERE g.provider_id = ? ORDER BY t.name_key, r.name",
      [id],
    ).map(repo => {
      let owner : String = repo.get_name("owner")
      let name : String = repo.get_name("name")
      owner + "/" + name
    }),
    last_seen_ms: seen,
    online: seen is Some(seen) &&
    seen <= now &&
    now - seen < provider_contact_window_ms,
    labels: query_all(
      "SELECT label FROM pipeline_provider_label WHERE provider_id = ? ORDER BY label",
      [id],
    ).map(label => label.get_name("label")),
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
      guard tx.query_opt(
          "SELECT id FROM pipeline_provider WHERE name = ? OR token_hash = ? LIMIT 1",
          params=[name, @identity.hash_token(token)],
        )
        is None &&
        tx.query_opt(
          "SELECT id FROM pipeline_job_attempt WHERE token_hash = ? UNION SELECT id FROM pipeline_worker WHERE token_hash = ? UNION SELECT id FROM pipeline_provider WHERE registration_hash = ?",
          params=[
            @identity.hash_token(token),
            @identity.hash_token(token),
            @identity.hash_token(token),
          ],
        )
        is None else {
        raise Conflict("provider name or credential already exists")
      }
      let id : Int64 = tx
        .query_one(
          "INSERT INTO pipeline_provider (name, token_hash, repository_scope) VALUES (?, ?, ?) RETURNING id",
          params=[name, @identity.hash_token(token), scope.value()],
        )
        .get_name("id")
      for label in labels {
        let _ = tx.execute(
          "INSERT INTO pipeline_provider_label (provider_id, label) VALUES (?, ?) ON CONFLICT DO NOTHING",
          params=[id, label],
        )
      }
      for repository_id in repository_ids {
        let _ = tx.execute(
          "INSERT INTO pipeline_provider_repository (provider_id, repository_id) VALUES (?, ?) ON CONFLICT DO NOTHING",
          params=[id, repository_id],
        )
      }
      provider_from_row(
        (sql, params) => tx.query_all(sql, params~),
        tx.query_one("SELECT * FROM pipeline_provider WHERE id = ?", params=[id]),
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
      guard tx.query_opt(
          "SELECT config_json FROM pipeline_provider WHERE id = ? AND revoked = 0",
          params=[id],
        )
        is Some(row) else {
        raise @domain.NotFound(message="provider not found")
      }
      if disposable_provider_os(row) == Some("macos") {
        validate_macos_asg_labels(labels)
      }
      validate_environment_provider_labels(tx, id, labels)
      let _ = tx.execute(
        "DELETE FROM pipeline_provider_label WHERE provider_id = ?",
        params=[id],
      )
      for label in labels {
        let _ = tx.execute(
          "INSERT INTO pipeline_provider_label (provider_id, label) VALUES (?, ?) ON CONFLICT DO NOTHING",
          params=[id, label],
        )
      }
      // Match claim's all-labels rule and cancel obsolete leases atomically.
      let _ = tx.execute(
        (
          #|UPDATE pipeline_job_attempt SET cancel_at_ms = COALESCE(cancel_at_ms, ?)
          #|WHERE provider_id = ? AND status <> 'completed'
          #|AND EXISTS (SELECT 1 FROM pipeline_job_label required
          #|  LEFT JOIN pipeline_job_environment pinned ON pinned.job_id=required.job_id
          #|  WHERE required.job_id=pipeline_job_attempt.job_id
          #|  AND NOT EXISTS (SELECT 1 FROM pipeline_provider_label current
          #|    WHERE current.provider_id=pipeline_job_attempt.provider_id AND current.label=required.label
          #|    AND (pinned.job_id IS NULL OR (current.label NOT LIKE 'ubuntu-%' AND current.label NOT LIKE 'debian-%' AND current.label NOT IN ('x64','arm64'))))
          #|  AND (pinned.job_id IS NULL OR (required.label NOT IN (
          #|    json_extract(pinned.environment_json,'$.name'),json_extract(pinned.environment_json,'$.selector'),json_extract(pinned.environment_json,'$.architecture'))
          #|    AND NOT EXISTS (SELECT 1 FROM json_each(pinned.environment_json,'$.labels') own WHERE own.value=required.label))))
        ),
        params=[now, id],
      )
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
      let existing = tx.query_opt(
        "SELECT * FROM pipeline_provider WHERE name = ?",
        params=[name],
      )
      if existing is Some(row) {
        guard (row.get_name("token_hash") : String) == hash else {
          raise Conflict("provider name exists with a different credential")
        }
        guard !(row.get_name("revoked") : Bool) else {
          raise Conflict("provider is revoked")
        }
        if preserve_existing {
          return provider_from_row(
            (sql, params) => tx.query_all(sql, params~),
            row,
            (self.clock)(),
          )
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
        guard tx.query_opt(
            "SELECT id FROM pipeline_provider WHERE token_hash = ? OR registration_hash=? UNION SELECT id FROM pipeline_job_attempt WHERE token_hash = ? UNION SELECT id FROM pipeline_worker WHERE token_hash=?",
            params=[hash, hash, hash, hash],
          )
          is None else {
          raise Conflict("provider credential is already in use")
        }
        tx.query_one(
          "INSERT INTO pipeline_provider (name, token_hash) VALUES (?, ?) RETURNING *",
          params=[name, hash],
        )
      }
      let id : Int64 = row.get_name("id")
      validate_environment_provider_labels(tx, id, labels)
      for label in labels {
        let _ = tx.execute(
          "INSERT INTO pipeline_provider_label (provider_id, label) VALUES (?, ?) ON CONFLICT DO NOTHING",
          params=[id, label],
        )
      }
      for repository_id in repository_ids {
        let _ = tx.execute(
          "INSERT INTO pipeline_provider_repository (provider_id, repository_id) VALUES (?, ?) ON CONFLICT DO NOTHING",
          params=[id, repository_id],
        )
      }
      if scope is Some(scope) {
        ignore(
          tx.execute(
            "UPDATE pipeline_provider SET repository_scope = ? WHERE id = ?",
            params=[scope.value(), id],
          ),
        )
        if scope == AllRepositories {
          ignore(
            tx.execute(
              "DELETE FROM pipeline_provider_repository WHERE provider_id = ?",
              params=[id],
            ),
          )
        }
        cancel_unscoped_attempts(tx, id, (self.clock)())
      }
      provider_from_row(
        (sql, params) => tx.query_all(sql, params~),
        tx.query_one("SELECT * FROM pipeline_provider WHERE id = ?", params=[id]),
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
    let rows = client.query_all("SELECT * FROM pipeline_provider ORDER BY id")
    [
      for row in rows => {
        provider_from_row(
          (sql, params) => client.query_all(sql, params~),
          row,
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
) -> @database.DbRow {
  check_token(token)
  let row = tx.query_opt(
    "SELECT * FROM pipeline_provider WHERE token_hash = ? AND revoked = 0",
    params=[@identity.hash_token(token)],
  )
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
    guard client.execute(
        "UPDATE pipeline_provider SET paused = ? WHERE id = ? AND revoked = 0",
        params=[paused, id],
      ) ==
      1 else {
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
      guard tx.execute(
          "UPDATE pipeline_provider SET revoked = 1 WHERE id = ?",
          params=[id],
        ) ==
        1 else {
        raise @domain.NotFound(message="provider not found")
      }
      let _ = tx.execute(
        "UPDATE pipeline_job_attempt SET cancel_at_ms = COALESCE(cancel_at_ms, ?) WHERE provider_id = ? AND status <> 'completed'",
        params=[now, id],
      )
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
    guard client.query_opt(
        "SELECT * FROM pipeline_provider WHERE id = ? AND revoked = 0",
        params=[id],
      )
      is Some(row) else {
      raise @domain.NotFound(message="provider not found")
    }
    provider_from_row(
      (sql, params) => client.query_all(sql, params~),
      row,
      (self.clock)(),
    )
  })
}
