///|
let database_option : @argparse.OptionArg = @argparse.OptionArg(
  "db",
  long="db",
  env="MOONHUB_POSTGRES_CONFIG",
  default_values=[""],
  about="PostgreSQL configuration JSON file.",
)

///|
fn management_storage_options() -> Array[@argparse.OptionArg] {
  [
    database_option,
    @argparse.OptionArg(
      "root",
      long="root",
      env="MOONHUB_REPO_ROOT",
      default_values=["repos"],
      about="Repository storage root.",
    ),
  ]
}

///|
fn management_commands() -> Array[@argparse.Command] {
  [
    @argparse.Command(
      "migrate",
      about="Initialize PostgreSQL, upgrade schema 84 through 87, or verify schema 88 with all writers stopped.",
      options=[
        database_option,
        OptionArg(
          "pr-ref-evidence",
          long="pr-ref-evidence",
          about="Verified JSON from scripts/pr-sha-refs.py verify --evidence.",
        ),
        OptionArg(
          "timeout-seconds",
          long="timeout-seconds",
          default_values=["600"],
          about="Migration time limit in seconds.",
        ),
      ],
    ),
    @argparse.Command(
      "job-git-hook",
      options=management_storage_options(),
      hidden=true,
      positionals=[PositionArg("context-file"), PositionArg("phase")],
    ),
    @argparse.Command(
      "git-http-hook",
      options=management_storage_options(),
      hidden=true,
      positionals=[PositionArg("context-file"), PositionArg("phase")],
    ),
    @argparse.Command("bcrypt-worker", hidden=true),
    @argparse.Command(
      "ssh-authorized-key",
      options=management_storage_options(),
      hidden=true,
      positionals=[
        PositionArg("system-user"),
        PositionArg("type"),
        PositionArg("key"),
      ],
    ),
    @argparse.Command(
      "ssh-serve",
      hidden=true,
      positionals=[PositionArg("id")],
      options=management_storage_options() +
        [
          OptionArg(
            "read-idle-timeout-seconds",
            long="read-idle-timeout-seconds",
            env="MOONHUB_SSH_READ_IDLE_TIMEOUT_SECONDS",
            default_values=["120"],
          ),
          OptionArg(
            "read-max-seconds",
            long="read-max-seconds",
            env="MOONHUB_SSH_READ_MAX_SECONDS",
            default_values=["3600"],
          ),
        ],
    ),
    @argparse.Command(
      "ssh-pre-receive",
      options=management_storage_options(),
      hidden=true,
      positionals=[PositionArg("id"), PositionArg("repository")],
    ),
    @argparse.Command(
      "ssh-ref-transaction",
      options=management_storage_options(),
      hidden=true,
      positionals=[
        PositionArg("id"),
        PositionArg("repository"),
        PositionArg("push-id"),
        PositionArg("phase"),
      ],
    ),
    @argparse.Command(
      "ssh-key-add",
      about="Bind an Ed25519 public key to an active user.",
      positionals=[PositionArg("user")],
      options=management_storage_options() +
        [
          OptionArg("title", long="title", default_values=["SSH key"]),
          OptionArg(
            "file",
            long="file",
            about="Public key file; reads stdin when omitted.",
          ),
        ],
    ),
    @argparse.Command(
      "ssh-key-list",
      about="List registered SSH keys.",
      options=management_storage_options() + [OptionArg("user", long="user")],
    ),
    @argparse.Command(
      "ssh-key-revoke",
      options=management_storage_options(),
      about="Revoke an SSH key immediately for new operations.",
      positionals=[PositionArg("id")],
    ),
    @argparse.Command(
      "repo-pr-archive",
      about="Audit historical PR object pins with writers and GC stopped.",
      positionals=[PositionArg("repository")],
      flags=[
        FlagArg(
          "apply",
          long="apply",
          about="Repair missing pins and remove unowned PR archive pins.",
        ),
      ],
      options=management_storage_options(),
    ),
    @argparse.Command(
      "repo-create",
      about="Create a registered bare repository, or register an existing one.",
      positionals=[PositionArg("repository")],
      flags=[
        FlagArg(
          "archive-imported-refs",
          long="archive-imported-refs",
          about="Move reserved refs into refs/moonhub/imported/ before registration (requires --import).",
        ),
        FlagArg(
          "import",
          long="import",
          about="Register an existing bare repository without changing its Git data.",
        ),
      ],
      options=management_storage_options() +
        [OptionArg("visibility", long="visibility", default_values=["private"])],
    ),
    @argparse.Command(
      "deploy-key-add",
      about="Bind a new Ed25519 public key to exactly one repository.",
      positionals=[PositionArg("repository")],
      options=management_storage_options() +
        [
          OptionArg("actor", long="actor", required=true),
          OptionArg("title", long="title", required=true),
          OptionArg(
            "file",
            long="file",
            required=true,
            about="Public key file.",
          ),
        ],
      flags=[
        FlagArg(
          "write",
          long="write",
          about="Explicitly grant push access; defaults to read-only.",
        ),
      ],
    ),
    @argparse.Command(
      "deploy-key-list",
      about="List repository deploy keys.",
      positionals=[PositionArg("repository")],
      options=management_storage_options() +
        [OptionArg("actor", long="actor", required=true)],
    ),
    @argparse.Command(
      "deploy-key-revoke",
      about="Revoke a repository deploy key for subsequent operations.",
      positionals=[PositionArg("repository"), PositionArg("id")],
      options=management_storage_options() +
        [OptionArg("actor", long="actor", required=true)],
    ),
    @argparse.Command(
      "pipeline-provider-create",
      about="Register a pipeline provider from a token file.",
      options=management_storage_options() +
        [
          OptionArg("name", long="name", required=true),
          OptionArg("token-file", long="token-file", required=true),
          OptionArg("labels", long="labels", default_values=[
            "self-hosted,linux",
          ]),
          OptionArg(
            "scope",
            long="scope",
            default_values=["selected"],
            about="Repository access: selected or all.",
          ),
          OptionArg("repositories", long="repositories", default_values=[""]),
          OptionArg("admin", long="admin", default_values=["root"]),
        ],
    ),
    @argparse.Command(
      "pipeline-provider-ensure",
      about="Idempotently register a pipeline provider from a token file.",
      flags=[
        FlagArg(
          "preserve-existing",
          long="preserve-existing",
          about="Only initialize new providers; preserve existing Web settings.",
        ),
      ],
      options=management_storage_options() +
        [
          OptionArg("name", long="name", required=true),
          OptionArg("token-file", long="token-file", required=true),
          OptionArg("labels", long="labels", default_values=[
            "self-hosted,linux",
          ]),
          OptionArg(
            "scope",
            long="scope",
            about="Repository access: selected or all. Omit to preserve existing scope.",
          ),
          OptionArg("repositories", long="repositories", default_values=[""]),
          OptionArg("admin", long="admin", default_values=["root"]),
        ],
    ),
    @argparse.Command(
      "pipeline-rerun",
      about="Rerun a completed pipeline from its immutable source snapshot.",
      positionals=[PositionArg("repository"), PositionArg("number")],
      options=management_storage_options() +
        [OptionArg("admin", long="admin", default_values=["root"])],
    ),
  ]
}

///|
fn cli_value(matches : @argparse.Matches, name : String) -> String raise {
  guard single_value(matches, name) is Some(value) else {
    raise @domain.BadRequest(message="missing \{name}")
  }
  value
}

///|
fn cli_key_id(matches : @argparse.Matches) -> Int64 raise {
  let value = cli_value(matches, "id")
  let id = @string.parse_int64(value) catch {
    _ => raise @domain.BadRequest(message="invalid SSH key id")
  }
  guard id > 0L else { raise @domain.BadRequest(message="invalid SSH key id") }
  id
}

///|
fn cli_timeout_seconds(
  matches : @argparse.Matches,
  name : String,
) -> Int32 raise {
  let value = cli_value(matches, name)
  let seconds = @string.parse_int(value) catch { _ => 0 }
  guard !value.is_empty() &&
    value.iter().all(ch => ch.is_ascii_digit()) &&
    seconds >= 1 &&
    seconds <= 2147483 else {
    raise @domain.BadRequest(
      message="\{name} must be an integer between 1 and 2147483 seconds",
    )
  }
  seconds
}

///|
async fn run_management(command : String, options : @argparse.Matches) -> Int32 {
  let db_path = cli_value(options, "db")
  @async.with_task_group(group => {
    let pool = @database.open_configured_database(
      group,
      postgres_config=db_path,
      connections=1,
    )
    defer pool.close()
    if command == "migrate" {
      let seconds = cli_timeout_seconds(options, "timeout-seconds")
      @async.with_timeout(
        seconds * 1000,
        () => {
          let evidence = match single_value(options, "pr-ref-evidence") {
            Some(path) => Some(@fs.read_file(path).text())
            None => None
          }
          @database.initialize_db(pool, pr_ref_evidence?=evidence)
        },
        error=@domain.BadRequest(
          message="Migration timed out. Check the database version before retrying.",
        ),
      )
      println("Verified PostgreSQL schema \{@database.database_schema_version}")
      return 0
    }
    @database.require_current_schema(pool)
    match command {
      "git-http-hook" =>
        @git_transport.http_receive_hook(
          pool,
          cli_value(options, "context-file"),
          cli_value(options, "phase"),
        )
      "job-git-hook" =>
        @pipeline.job_git_hook(
          pool,
          cli_value(options, "context-file"),
          cli_value(options, "phase"),
        )
      "ssh-authorized-key" => {
        guard cli_value(options, "system-user") == "git" else { return 0 }
        let key = @ssh.parse_ssh_public_key(
          "\{cli_value(options, "type")} \{cli_value(options, "key")}",
        ) catch {
          _ => return 0
        }
        if @ssh.authorized_ssh_key(pool, key) is Some(line) {
          println(line)
        }
      }
      "ssh-serve" =>
        return @ssh.serve_git_ssh(
          pool,
          @ssh.SshCredential::parse(cli_value(options, "id")),
          cli_value(options, "root"),
          read_idle_timeout_seconds=cli_timeout_seconds(
            options, "read-idle-timeout-seconds",
          ),
          read_max_seconds=cli_timeout_seconds(options, "read-max-seconds"),
        )
      "ssh-ref-transaction" =>
        @ssh.record_ref_transaction(
          pool,
          @ssh.SshCredential::parse(cli_value(options, "id")),
          @domain.parse_repo_name(cli_value(options, "repository")),
          cli_value(options, "push-id"),
          cli_value(options, "phase"),
        )
      "ssh-pre-receive" =>
        @ssh.check_received_refs(
          pool,
          @ssh.SshCredential::parse(cli_value(options, "id")),
          @domain.parse_repo_name(cli_value(options, "repository")),
        )
      "ssh-key-add" => {
        let user = @identity.active_user_by_name(
          pool,
          cli_value(options, "user"),
        )
        let text = if single_value(options, "file") is Some(path) {
          @fs.read_file(path).text()
        } else {
          @stdio.stdin.read_all().text()
        }
        let key = @ssh.parse_ssh_public_key(text)
        let id = @ssh.add_ssh_key(pool, user, cli_value(options, "title"), key)
        println("\{id}\t\{user.name_key}\t\{key.fingerprint}")
      }
      "ssh-key-list" => {
        let user = single_value(options, "user").unwrap_or("")
        let rows = @queries.list_managed_keys(pool, user)
        println("ID\tUSER\tTITLE\tFINGERPRINT\tLAST_USED\tREVOKED")
        for row in rows {
          let id : Int64 = row.id
          let name : String = row.name_key
          let title : String = row.title
          let fingerprint : String = row.fingerprint
          let last_used : String? = row.last_used_at
          let revoked : String? = row.revoked_at
          println(
            "\{id}\t\{name}\t\{title}\t\{fingerprint}\t\{last_used.unwrap_or("-")}\t\{revoked.unwrap_or("-")}",
          )
        }
      }
      "ssh-key-revoke" => {
        let id = cli_key_id(options)
        let changed = pool.with_transaction(tx => {
          @queries.admin_revoke_key(tx, id)
        })
        guard changed == 1 else {
          raise @domain.NotFound(message="active SSH key not found")
        }
        println("Revoked SSH key \{id}")
      }
      "repo-pr-archive" => {
        let repo = @domain.parse_transport_repo(
          cli_value(options, "repository"),
        )
        let apply = options.flags.get("apply").unwrap_or(false)
        let (missing, orphaned) = @repository.reconcile_pull_archive(
          pool,
          cli_value(options, "root"),
          repo,
          apply~,
        )
        println(
          "PR archive \{repo.path()} missing=\{missing} orphaned=\{orphaned} applied=\{apply}",
        )
        if !apply && (missing > 0 || orphaned > 0) {
          return 1
        }
      }
      "repo-create" => {
        let repo = @domain.parse_transport_repo(
          cli_value(options, "repository"),
        )
        @repository.create_managed_repository(
          pool,
          cli_value(options, "root"),
          repo,
          cli_value(options, "visibility"),
          options.flags.get("import").unwrap_or(false),
          archive_imported_refs=options.flags
            .get("archive-imported-refs")
            .unwrap_or(false),
        )
        println("Registered \{repo.path()}")
      }
      "deploy-key-add" | "deploy-key-list" | "deploy-key-revoke" => {
        let repo = @domain.parse_transport_repo(
          cli_value(options, "repository"),
        )
        let actor = @identity.active_user_by_name(
          pool,
          cli_value(options, "actor"),
        )
        match command {
          "deploy-key-add" => {
            let path = cli_value(options, "file")
            guard @fs.kind(path, follow_symlink=false) is Regular &&
              @fs.file_size(path) <= 16384L else {
              raise @domain.BadRequest(
                message="public key file must be a regular small file",
              )
            }
            let key = @ssh.parse_ssh_public_key(@fs.read_file(path).text())
            let id = @ssh.add_repository_deploy_key(
              pool,
              actor,
              repo,
              cli_value(options, "title"),
              key,
              write_access=options.flags.get("write").unwrap_or(false),
            )
            println("\{id}\t\{repo.path()}\t\{key.fingerprint}")
          }
          "deploy-key-revoke" => {
            let id = cli_key_id(options)
            @ssh.revoke_repository_deploy_key(pool, actor, repo, id)
            println("Revoked deploy key \{id} for \{repo.path()}")
          }
          _ =>
            for key in @ssh.repository_deploy_keys(pool, actor, repo) {
              println(
                "\{key.id}\t\{key.title}\t\{key.fingerprint}\twrite=\{key.write_access}\tcreator=\{key.creator}\t\{key.created_at}\t\{key.last_used_at.unwrap_or("-")}\t\{key.revoked_at.unwrap_or("-")}",
              )
            }
        }
      }
      "pipeline-provider-create" => {
        let token_path = cli_value(options, "token-file")
        guard @fs.kind(token_path, follow_symlink=false) is Regular &&
          @fs.file_size(token_path) <= 256L else {
          raise @domain.BadRequest(
            message="provider token file must be a regular small file",
          )
        }
        let token = @fs.read_file(token_path).text().trim().to_owned()
        let labels = cli_value(options, "labels")
          .split(",")
          .filter(label => !label.trim().is_empty())
          .map(label => label.trim().to_owned())
          .collect()
        let repositories : Array[@domain.RepoId] = []
        for path in cli_value(options, "repositories").split(",") {
          let path = path.trim()
          if !path.is_empty() {
            repositories.push(@domain.parse_transport_repo(path.to_owned()))
          }
        }
        let admin = @identity.active_user_by_name(
          pool,
          cli_value(options, "admin"),
        )
        let provider = @runtime.Coordinator::new(pool).create_provider(
          admin,
          cli_value(options, "name"),
          token,
          labels,
          repositories,
          scope=@runtime.ProviderScope::parse(cli_value(options, "scope")),
        )
        println("Registered pipeline provider \{provider.id}:\{provider.name}")
      }
      "pipeline-provider-ensure" => {
        let token_path = cli_value(options, "token-file")
        guard @fs.kind(token_path, follow_symlink=false) is Regular &&
          @fs.file_size(token_path) <= 256L else {
          raise @domain.BadRequest(
            message="provider token file must be a regular small file",
          )
        }
        let token = @fs.read_file(token_path).text().trim().to_owned()
        let labels = cli_value(options, "labels")
          .split(",")
          .filter(label => !label.trim().is_empty())
          .map(label => label.trim().to_owned())
          .collect()
        let repositories : Array[@domain.RepoId] = []
        for path in cli_value(options, "repositories").split(",") {
          let path = path.trim()
          if !path.is_empty() {
            repositories.push(@domain.parse_transport_repo(path.to_owned()))
          }
        }
        let admin = @identity.active_user_by_name(
          pool,
          cli_value(options, "admin"),
        )
        let provider = @runtime.Coordinator::new(pool).ensure_provider(
          admin,
          cli_value(options, "name"),
          token,
          labels,
          repositories,
          preserve_existing=options.flags
            .get("preserve-existing")
            .unwrap_or(false),
          scope=single_value(options, "scope").map(
            @runtime.ProviderScope::parse,
          ),
        )
        println("Ensured pipeline provider \{provider.id}:\{provider.name}")
      }
      "pipeline-rerun" => {
        let number = @runtime.RunNumber::new(
          @string.parse_int64(cli_value(options, "number")),
        ) catch {
          _ => raise @domain.BadRequest(message="invalid pipeline run number")
        }
        let repo = @domain.parse_transport_repo(
          cli_value(options, "repository"),
        )
        let actor = @identity.active_user_by_name(
          pool,
          cli_value(options, "admin"),
        )
        let run = @pipeline.rerun_run(
          pool,
          cli_value(options, "root"),
          actor,
          repo,
          number,
        )
        println("Rerun pipeline \{repo.path()}#\{run.number}")
      }
      _ => raise @domain.BadRequest(message="unknown management command")
    }
    0
  })
}
