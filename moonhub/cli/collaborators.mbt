///|
fn collaborator_command() -> @argparse.Command {
  let username = @argparse.PositionArg(
    "username",
    num_args=@argparse.ValueRange::single(),
    about="Collaborator username.",
  )
  @argparse.Command(
    "collaborator",
    about="Manage external single-repository collaborators.",
    arg_required_else_help=true,
    subcommand_required=true,
    subcommands=[
      @argparse.Command(
        "list",
        about=(
          #|List external collaborators on a repository.
          #|Example: moonhub collaborator list --json
        ),
        options=[repo_option()],
      ),
      @argparse.Command(
        "set",
        about=(
          #|Add or update a single-repository collaborator role (read, write, or maintain).
          #|Example: moonhub collaborator set bob --role write
        ),
        positionals=[username],
        options=[
          repo_option(),
          @argparse.OptionArg(
            "role",
            required=true,
            about="Collaborator role: read, write, or maintain.",
          ),
        ],
      ),
      @argparse.Command(
        "remove",
        about=(
          #|Remove an external collaborator from a repository.
          #|Example: moonhub collaborator remove bob
        ),
        positionals=[username],
        options=[repo_option()],
      ),
    ],
  )
}

///|
async fn run_collaborator(
  action : String,
  base : String,
  options : @argparse.Matches,
  server : String,
  token : String,
  allow_http~ : Bool,
) -> Unit {
  let json = options.flags.get("json").unwrap_or(false)
  match action {
    "list" => {
      let result = request_with_method(
        server,
        token,
        @http.Get,
        "\{base}/collaborators",
        None,
        allow_http~,
      )
      let list : @v1.ListResponse[@v1.RepositoryCollaborator] = decode_response(
        result,
      )
      if json {
        println(result.stringify())
      } else {
        for item in list.items {
          println(
            terminal_text(
              "\{item.username}\t\{item.display_name}\t\{item.role}\t\{item.created_at}",
            ),
          )
        }
      }
    }
    "set" => {
      let username = required(options, "username")
      let role = required(options, "role")
      let input : @v1.SetCollaborator = { role, }
      let result = request_with_method(
        server,
        token,
        @http.Put,
        "\{base}/collaborators/\{escape(username)}",
        Some(ToJson::to_json(input)),
        allow_http~,
      )
      let item : @v1.RepositoryCollaborator = decode_response(result)
      if json {
        println(result.stringify())
      } else {
        println(
          terminal_text("Saved collaborator \{item.username} (\{item.role})"),
        )
      }
    }
    "remove" => {
      let username = required(options, "username")
      let result = request_with_method(
        server,
        token,
        @http.Delete,
        "\{base}/collaborators/\{escape(username)}",
        None,
        allow_http~,
      )
      require_acknowledgement(result)
      if json {
        println(result.stringify())
      } else {
        println(terminal_text("Removed collaborator \{username}"))
      }
    }
    _ => raise Invalid("unsupported command")
  }
}
