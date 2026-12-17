///|
priv enum SettingOperation {
  VariableList
  VariableSet
  VariableDelete
  SecretList
  SecretSet
  SecretDelete
}

///|
fn variable_command() -> @argparse.Command {
  let name = @argparse.PositionArg(
    "name",
    num_args=@argparse.ValueRange::single(),
    about="Repository variable name.",
  )
  let version = @argparse.OptionArg(
    "version",
    required=true,
    about="Observed version from variable list --json. Use 0 with set to create.",
  )
  @argparse.Command(
    "variable",
    about="Manage readable CI variables.",
    arg_required_else_help=true,
    subcommand_required=true,
    subcommands=[
      @argparse.Command(
        "list",
        about=(
          #|List repository variables and their versions.
          #|Example: moonhub variable list --json
        ),
        options=[repo_option()],
      ),
      @argparse.Command(
        "set",
        about=(
          #|Save a readable CI variable.
          #|Example: moonhub variable set REGION --version 0 --body-file region.txt
        ),
        positionals=[name],
        options=[
          repo_option(),
          version,
          @argparse.OptionArg(
            "body-file",
            required=true,
            about="UTF-8 text file up to 48 KiB. Empty files are allowed.",
          ),
        ],
      ),
      @argparse.Command(
        "delete",
        about=(
          #|Delete a repository variable.
          #|Example: moonhub variable delete REGION --version 2
        ),
        positionals=[name],
        options=[repo_option(), version],
      ),
    ],
  )
}

///|
fn secret_command() -> @argparse.Command {
  let name = @argparse.PositionArg(
    "name",
    num_args=@argparse.ValueRange::single(),
    about="Repository secret name.",
  )
  let version = @argparse.OptionArg(
    "version",
    required=true,
    about="Observed version from secret list --json. Use 0 with set to create.",
  )
  @argparse.Command(
    "secret",
    about="Manage write-only CI secrets.",
    arg_required_else_help=true,
    subcommand_required=true,
    subcommands=[
      @argparse.Command(
        "list",
        about=(
          #|List repository secrets and their versions.
          #|Example: moonhub secret list --json
        ),
        options=[repo_option()],
      ),
      @argparse.Command(
        "set",
        about=(
          #|Save a secret scoped to a branch and workflow.
          #|Example: moonhub secret set TOKEN --branch main --workflow .github/workflows/build.yml --version 0 --body-file token.txt
        ),
        positionals=[name],
        options=[
          repo_option(),
          version,
          @argparse.OptionArg(
            "branch",
            required=true,
            about="Exact branch name.",
          ),
          @argparse.OptionArg(
            "workflow",
            required=true,
            about="Workflow file path.",
          ),
          @argparse.OptionArg(
            "body-file",
            about="Private value file. Omit on update to keep the value.",
          ),
        ],
      ),
      @argparse.Command(
        "delete",
        about=(
          #|Delete a repository secret.
          #|Example: moonhub secret delete TOKEN --version 2
        ),
        positionals=[name],
        options=[repo_option(), version],
      ),
    ],
  )
}

///|
async fn read_variable_value(path : String) -> String {
  let value = read_text_input(path, 49152L, "variable --body-file")
  guard !value.contains("\u{0000}") else {
    raise Invalid("variable value must not contain NUL characters")
  }
  value
}

///|
async fn run_setting(
  group : String,
  action : String,
  base : String,
  options : @argparse.Matches,
  server : String,
  token : String,
  allow_http~ : Bool,
) -> Unit {
  let operation : SettingOperation = match (group, action) {
    ("variable", "list") => VariableList
    ("variable", "set") => VariableSet
    ("variable", "delete") => VariableDelete
    ("secret", "list") => SecretList
    ("secret", "set") => SecretSet
    ("secret", "delete") => SecretDelete
    _ => raise Invalid("unsupported command")
  }
  let (path, body) : (String, Json?) = match operation {
    VariableList => ("\{base}/variables", None)
    VariableSet => {
      let name = required(options, "name")
      let input : @v1.SetVariable = {
        version: contract_option(options, "version"),
        value: read_variable_value(required(options, "body-file")),
      }
      ("\{base}/variables/\{escape(name)}", Some(ToJson::to_json(input)))
    }
    VariableDelete =>
      (
        "\{base}/variables/\{escape(required(options, "name"))}/delete",
        Some(
          ToJson::to_json(@v1.VersionRequest::{
            version: contract_option(options, "version"),
          }),
        ),
      )
    SecretList => ("\{base}/secrets", None)
    SecretSet => {
      let name = required(options, "name")
      let input : @v1.SetSecret = {
        version: contract_option(options, "version"),
        branch: required(options, "branch"),
        workflow: required(options, "workflow"),
        value: if option(options, "body-file") is Some(file) {
          Some(read_text_input(file, 16384L, "secret --body-file"))
        } else {
          None
        },
      }
      guard @v1.WriteRequest::validate(input) else {
        raise Invalid(
          "a non-empty secret value is required on creation and when supplied",
        )
      }
      ("\{base}/secrets/\{escape(name)}", Some(ToJson::to_json(input)))
    }
    SecretDelete =>
      (
        "\{base}/secrets/\{escape(required(options, "name"))}/delete",
        Some(
          ToJson::to_json(@v1.VersionRequest::{
            version: contract_option(options, "version"),
          }),
        ),
      )
  }
  let response = request(server, token, path, body, allow_http~)
  let result = match operation {
    SecretDelete => OutputPolicy::SecretDeleted(response).prepare()
    SecretList => OutputPolicy::SecretList(response).prepare()
    SecretSet => OutputPolicy::Secret(response).prepare()
    VariableDelete => {
      require_acknowledgement(response)
      response
    }
    VariableList => {
      ignore((decode_response(response) : @v1.ListResponse[@v1.Variable]))
      response
    }
    VariableSet => {
      ignore((decode_response(response) : @v1.Variable))
      response
    }
  }
  if operation is (SecretList | VariableList) {
    print_json_items(result, options.flags.get("json").unwrap_or(false))
  } else {
    println(result.stringify())
  }
}
