///|
fn attachment_command() -> @argparse.Command {
  @argparse.Command(
    "attachment",
    about="Upload files for descriptions or comments.",
    arg_required_else_help=true,
    subcommand_required=true,
    subcommands=[
      @argparse.Command(
        "upload",
        about=(
          #|Upload a file and print its Markdown.
          #|Example: moonhub attachment upload --file report.pdf
        ),
        options=[
          repo_option(),
          @argparse.OptionArg(
            "file",
            required=true,
            about="Regular file up to 25 MiB, or 5 MiB for images.",
          ),
        ],
      ),
    ],
  )
}

///|
async fn upload_attachment(
  base : String,
  options : @argparse.Matches,
  server : String,
  token : String,
  allow_http~ : Bool,
) -> Unit {
  let path = required(options, "file")
  guard @fs.kind(path, follow_symlink=false) is Regular &&
    @fs.file_size(path) > 0L &&
    @fs.file_size(path) <= 26214400L else {
    raise Invalid("attachment must be a regular file between 1 byte and 25 MiB")
  }
  let filename = path.split("/").collect().last().unwrap().to_owned()
  let result = request(
    server,
    token,
    "\{base}/attachments?filename=\{escape(filename)}",
    None,
    allow_http~,
    raw_body=@fs.read_file(path).binary(),
  )
  if options.flags.get("json").unwrap_or(false) {
    println(result.stringify())
  } else {
    guard result is { "markdown": String(markdown), .. } else {
      raise InvalidResponse
    }
    println(terminal_text(markdown))
  }
}
