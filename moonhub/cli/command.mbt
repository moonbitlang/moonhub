///|
const CLI_VERSION : String = MODULE_VERSION

///|
fn command() -> @argparse.Command {
  @argparse.Command(
    "moonhub",
    about="MoonHub CLI \{CLI_VERSION}: merge requests, issues and CI on your MoonHub server.\n\n" +
      setup_instructions("https://your-moonhub-server") +
      "\n\nStart with: moonx hackwaly/moonhub/cmd/moonhub@latest mr list --repo OWNER/NAME\n" +
      "Optional Bash/Zsh shortcut: alias moonhub='moonx hackwaly/moonhub/cmd/moonhub@latest'\n" +
      "Use moonhub help COMMAND or moonhub COMMAND ACTION --help for examples.\n" +
      "MR descriptions can use Closes #123 to close an issue after merge.\n" +
      "Exit codes: 0 success/help, 1 failed operation or wait, 2 invalid input or missing setup.\n" +
      "Automation: MOONHUB_SERVER, MOONHUB_TOKEN, MOONHUB_REPOSITORY; --json prints API JSON and structured errors.\n" +
      "Unix credentials: $XDG_CONFIG_HOME/moonhub/auth.json (default $HOME/.config/moonhub/auth.json).\n" +
      "Windows credentials: moonhub\\auth.json under XDG_CONFIG_HOME, LOCALAPPDATA, USERPROFILE\\AppData\\Local, APPDATA or HOME\\.config, in that order.",
    version="moonhub \{CLI_VERSION}",
    arg_required_else_help=true,
    subcommand_required=true,
    options=[
      @argparse.OptionArg(
        "server",
        global=true,
        env="MOONHUB_SERVER",
        about="MoonHub origin, overriding the saved server.",
      ),
      @argparse.OptionArg(
        "token-file",
        global=true,
        about="Private token file. Overrides MOONHUB_TOKEN and the saved login.",
      ),
    ],
    flags=[
      @argparse.FlagArg(
        "allow-http",
        global=true,
        about="Allow HTTP for a trusted local test server.",
      ),
      @argparse.FlagArg(
        "json",
        global=true,
        about="Print API JSON to stdout and structured errors to stderr.",
      ),
    ],
    subcommands=[
      auth_command(),
      api_command(),
      org_command(),
      repo_command(),
      collaborator_command(),
      release_command(),
      ssh_key_command(),
      branch_protection_command(),
      mirror_command(),
      mr_command(),
      stack_command(),
      issue_command(),
      ci_command(),
      inbox_command(),
      attachment_command(),
      webhook_command(),
      secret_command(),
      variable_command(),
      xet_transfer_command(),
    ],
  )
}
