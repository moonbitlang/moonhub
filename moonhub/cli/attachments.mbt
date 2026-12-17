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
            about="Regular file up to \{@domain.MAX_ATTACHMENT_BYTES / 1048576} MiB, or \{@domain.MAX_IMAGE_BYTES / 1048576} MiB for images.",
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
    @domain.valid_attachment_size("", @fs.file_size(path)) else {
    raise Invalid(
      "attachment must be a regular file between 1 byte and \{@domain.MAX_ATTACHMENT_BYTES / 1048576} MiB",
    )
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
  let (result, attachment) : (Json, @v1.Attachment) = checked_output(result)
  if options.flags.get("json").unwrap_or(false) {
    println(result.stringify())
  } else {
    println(terminal_text(attachment.markdown))
  }
}
