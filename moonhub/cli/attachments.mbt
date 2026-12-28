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
  let (file, size) = open_upload(path)
  defer file.close()
  guard @domain.valid_attachment_size("", size) else {
    raise Invalid(
      "attachment must be a regular file between 1 byte and \{@domain.MAX_ATTACHMENT_BYTES / 1048576} MiB",
    )
  }
  let filename = @path.Path(path).basename().to_owned()
  let data = file.read_exactly(size.to_int()) catch {
    err if @async.is_being_cancelled() => raise err
    _ =>
      raise Invalid(
        "Cannot read --file. Check that the attachment is still available.",
      )
  }
  let result = request(
    server,
    token,
    "\{base}/attachments?filename=\{escape(filename)}",
    None,
    allow_http~,
    raw_body=data,
  )
  let (result, attachment) : (Json, @v1.Attachment) = checked_output(result)
  if options.flags.get("json").unwrap_or(false) {
    println(result.stringify())
  } else {
    println(terminal_text(attachment.markdown))
  }
}
