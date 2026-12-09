///|
async fn run_release(
  action : String,
  base : String,
  matches : @argparse.Matches,
  options : @argparse.Matches,
  server : String,
  token : String,
  allow_http~ : Bool,
) -> Unit {
  let endpoint = base + "/releases"
  let result = match action {
    "create" => {
      let tag = required(options, "tag")
      request(
        server,
        token,
        endpoint,
        Some({
          "tag_name": tag,
          "target_commitish": option(matches, "target").unwrap_or("HEAD"),
          "name": option(matches, "title").unwrap_or(tag),
          "body": read_body(matches),
          "draft": true,
          "prerelease": options.flags.get("prerelease").unwrap_or(false),
        }),
        allow_http~,
      )
    }
    "upload" => {
      let id = decimal(required(options, "number"))
      let path = required(matches, "file")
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
      let payload = @utf8.encode(
        ({ "draft": false, "make_latest": "true" } : Json).stringify(),
      )
      guard exchange_api(
          server,
          token,
          Patch,
          endpoint + "/" + id,
          Some(payload),
          "application/json",
          allow_http,
        )
        is Some(result) else {
        raise InvalidResponse
      }
      result
    }
    _ => raise Invalid("unsupported release command")
  }
  let prefix = if action == "upload" { "RA_" } else { "R_" }
  guard result is Object(fields) &&
    fields.get("node_id") is Some(String(node)) &&
    node.strip_prefix(prefix) is Some(id) else {
    raise InvalidResponse
  }
  let id = decimal(id.to_owned()) catch { _ => raise InvalidResponse }
  fields["id"] = Json(id)
  if matches.flags.get("json").unwrap_or(false) {
    println(result.stringify())
  } else if action == "upload" && fields.get("name") is Some(String(name)) {
    println("Uploaded \{terminal_text(name)} (asset ID \{id}).")
  } else if fields.get("html_url") is Some(String(url)) {
    println("Release \{id}: \{terminal_text(url)}")
  } else {
    raise InvalidResponse
  }
}
