///|
fn release_command() -> @argparse.Command {
  let id = @argparse.PositionArg(
    "number",
    num_args=@argparse.ValueRange::single(),
    about="Release ID from release create --json.",
  )
  @argparse.Command(
    "release",
    about="Create, upload assets to, and publish repository releases.",
    arg_required_else_help=true,
    subcommand_required=true,
    subcommands=[
      @argparse.Command(
        "create",
        about=(
          #|Create a release draft. Notes must be UTF-8 without NUL, up to 65,536 bytes.
          #|Example: moonhub release create v1.2.3
        ),
        positionals=[
          @argparse.PositionArg(
            "tag",
            num_args=@argparse.ValueRange::single(),
            about="Git tag for the draft.",
          ),
        ],
        options=[
          repo_option(),
          @argparse.OptionArg(
            "title",
            about="Release title. Defaults to the tag.",
          ),
          @argparse.OptionArg(
            "target",
            default_values=["HEAD"],
            about="Target branch or commit.",
          ),
          body_file_option(),
        ],
        flags=[
          @argparse.FlagArg(
            "prerelease",
            about="Mark the draft as a prerelease.",
          ),
        ],
      ),
      @argparse.Command(
        "upload",
        about=(
          #|Stream a local file to a release draft.
          #|Example: moonhub release upload 12 --file dist.tar.gz
        ),
        positionals=[id],
        options=[
          repo_option(),
          @argparse.OptionArg(
            "file",
            required=true,
            about="Regular release asset file up to 2 GiB.",
          ),
          @argparse.OptionArg(
            "name",
            about="Asset name. Defaults to the file name.",
          ),
          @argparse.OptionArg("label", about="Asset label."),
        ],
      ),
      @argparse.Command(
        "publish",
        about=(
          #|Publish a release draft.
          #|Example: moonhub release publish 12
        ),
        positionals=[id],
        options=[repo_option()],
      ),
    ],
  )
}

///|
async fn run_release(
  action : String,
  base : String,
  options : @argparse.Matches,
  server : String,
  token : String,
  allow_http~ : Bool,
) -> Unit {
  let endpoint = base + "/releases"
  let result = match action {
    "create" => {
      let tag = required(options, "tag")
      let body = if option(options, "body-file") is Some(file) {
        read_text_input(
          file,
          @domain.MAX_RELEASE_BODY_BYTES.to_int64(),
          "--body-file",
        )
      } else {
        ""
      }
      guard !body.contains("\u0000") else {
        raise Invalid("release body cannot contain NUL")
      }
      request(
        server,
        token,
        endpoint,
        Some(
          ToJson::to_json(@v1.CreateRelease::{
            tag,
            latest: None,
            target: Some(required(options, "target")),
            title: Some(option(options, "title").unwrap_or(tag)),
            body: Some(body),
            draft: Some(true),
            prerelease: Some(options.flags.get("prerelease").unwrap_or(false)),
          }),
        ),
        allow_http~,
      )
    }
    "upload" => {
      let id = decimal(required(options, "number"))
      let path = required(options, "file")
      guard @fs.kind(path, follow_symlink=false) is Regular else {
        raise Invalid("release asset must be a regular file")
      }
      let file = @fs.open(path, mode=ReadOnly)
      defer file.close()
      let size = file.size()
      guard size > 0L && size <= 2147483648L else {
        raise Invalid("release asset must be between 1 byte and 2 GiB")
      }
      let basename = path.split("/").last().unwrap_or("").to_owned()
      let name = option(options, "name").unwrap_or(basename)
      let label = option(options, "label").unwrap_or("")
      guard exchange_api(
          server,
          token,
          Post,
          endpoint +
          "/" +
          id +
          "/assets?name=" +
          escape(name) +
          "&label=" +
          escape(label),
          None,
          "application/octet-stream",
          allow_http,
          upload=(file, size),
        )
        is Some(result) else {
        raise InvalidResponse
      }
      result
    }
    "publish" => {
      let id = decimal(required(options, "number"))
      request(
        server,
        token,
        endpoint + "/" + id + "/publish",
        Some(ToJson::to_json(@v1.PublishRelease::{ latest: Some(true), })),
        allow_http~,
      )
    }
    _ => raise Invalid("unsupported release command")
  }
  let message = if action == "upload" {
    let asset : @v1.ReleaseAsset = decode_response(result)
    "Uploaded \{terminal_text(asset.name)} (asset ID \{asset.id.0})."
  } else {
    let release : @v1.Release = decode_response(result)
    "Release \{release.id.0}: \{terminal_text(server + release.web_url)}"
  }
  if options.flags.get("json").unwrap_or(false) {
    println(result.stringify())
  } else {
    println(message)
  }
}
