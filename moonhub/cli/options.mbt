///|
fn repo_option(required~ : Bool = false) -> @argparse.OptionArg {
  @argparse.OptionArg(
    "repo",
    short='R',
    env="MOONHUB_REPOSITORY",
    required~,
    about=if required {
      "Specify OWNER/NAME here or in MOONHUB_REPOSITORY."
    } else {
      "OWNER/NAME. Defaults to MOONHUB_REPOSITORY or a matching Git origin."
    },
  )
}

///|
fn page_option() -> @argparse.OptionArg {
  @argparse.OptionArg(
    "page",
    default_values=["1"],
    about="Page number from 1 to 100000 (default 1). Continue when has_more is true.",
  )
}

///|
fn edit_version_option() -> @argparse.OptionArg {
  @argparse.OptionArg(
    "edit-version",
    required=true,
    about="Observed edit_version from view --json.",
  )
}

///|
fn body_file_option(required~ : Bool = false) -> @argparse.OptionArg {
  @argparse.OptionArg(
    "body-file",
    required~,
    about="UTF-8 description or comment file.",
  )
}

///|
// Argparse checks presence. Reject empty arguments before looking up credentials
// so an empty path, revision or edit field cannot silently become an omission.
fn validate_values(options : @argparse.Matches) -> Unit raise CliError {
  if options.subcommand is Some((_, child)) {
    return validate_values(child)
  }
  for name, values in options.values {
    if options.sources.get(name) is Some(Argv) && values.contains("") {
      match name {
        "body" => () // An empty MR description is valid.
        "input" => raise Invalid("--input must name a JSON file")
        "server" | "token-file" =>
          raise Invalid("--\{name} must specify a value")
        _ => raise Invalid("\{name} must not be empty")
      }
    }
  }
}

///|
fn option(matches : @argparse.Matches, name : String) -> String? {
  matches.values
  .get(name)
  .bind(values => values.get(0).filter(value => !value.is_empty()))
}

///|
fn required(
  matches : @argparse.Matches,
  name : String,
) -> String raise CliError {
  option(matches, name).unwrap_or_else(() => {
    raise Invalid("--\{name} is required")
  })
}

///|
// Validate both upload kinds against the same open file used for the request.
async fn open_upload(path : String) -> (@fs.File, Int64) {
  try {
    guard @fs.kind(path, follow_symlink=false) is Regular else {
      raise Invalid("--file must name a regular file")
    }
    let file = @fs.open(path, mode=ReadOnly)
    errdefer file.close()
    (file, file.size())
  } catch {
    err if @async.is_being_cancelled() => raise err
    Invalid(_) as err => raise err
    _ =>
      raise Invalid(
        "Cannot open --file. Check the file path and read permissions.",
      )
  }
}

///|
// Text inputs require regular non-symlink files, a bounded size,
// valid UTF-8, and actionable diagnostics without echoing file contents.
async fn read_text_input(
  path : String,
  limit : Int64,
  label : String,
  ignore_bom~ : Bool = false,
) -> String {
  let bytes = try {
    guard @fs.kind(path, follow_symlink=false) is Regular &&
      @fs.file_size(path) <= limit else {
      raise Invalid("\{label} must be a regular file of at most \{limit} bytes")
    }
    let bytes = @fs.read_file(path).binary()
    guard bytes.length().to_int64() <= limit else {
      raise Invalid("\{label} exceeds \{limit} bytes")
    }
    bytes
  } catch {
    err if @async.is_being_cancelled() => raise err
    Invalid(_) as err => raise err
    _ =>
      raise Invalid(
        "Cannot read \{label}; check the file path and read permissions",
      )
  }
  if bytes is [0xff, 0xfe, ..] || bytes is [0xfe, 0xff, ..] {
    raise Invalid("\{label} appears to be UTF-16; convert the file to UTF-8")
  }
  @utf8.decode(bytes, ignore_bom~) catch {
    @utf8.Malformed::_ => raise Invalid("\{label} must contain valid UTF-8")
  }
}

///|
async fn read_body(matches : @argparse.Matches) -> String {
  if option(matches, "body-file") is Some(path) {
    read_text_input(
      path,
      @domain.MAX_MARKDOWN_SOURCE_BYTES.to_int64(),
      "--body-file",
    )
  } else {
    ""
  }
}

///|
fn[T : @json.FromJson] contract_option(
  options : @argparse.Matches,
  key : String,
) -> T raise CliError {
  let value = required(options, key)
  @json.from_json(Json::string(value)) catch {
    _ => raise Invalid("invalid --\{key}")
  }
}

///|
fn page_number(options : @argparse.Matches) -> String raise CliError {
  let page : @v1.Page = contract_option(options, "page")
  page.0.to_string()
}
