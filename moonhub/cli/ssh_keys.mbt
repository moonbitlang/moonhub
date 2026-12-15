///|
fn ssh_key_command() -> @argparse.Command {
  @argparse.Command(
    "ssh-key",
    about="Manage account SSH keys with a token that has ssh permission.",
    arg_required_else_help=true,
    subcommand_required=true,
    subcommands=[
      @argparse.Command(
        "add",
        about=(
          #|Register an OpenSSH Ed25519 public key.
          #|Example: moonhub ssh-key add --title Laptop --key-file id_ed25519.pub
        ),
        options=[
          @argparse.OptionArg(
            "title",
            required=true,
            about="Label for the key.",
          ),
          @argparse.OptionArg(
            "key-file",
            required=true,
            about="File containing a single Ed25519 public key.",
          ),
        ],
      ),
      @argparse.Command(
        "list",
        about=(
          #|List account key IDs, fingerprints and revocation status.
          #|Example: moonhub ssh-key list
        ),
      ),
      @argparse.Command(
        "delete",
        about=(
          #|Revoke an account SSH key.
          #|Example: moonhub ssh-key delete 12
        ),
        positionals=[
          @argparse.PositionArg(
            "key-id",
            num_args=@argparse.ValueRange::single(),
            about="SSH key ID from ssh-key list.",
          ),
        ],
      ),
    ],
  )
}

///|
async fn run_ssh_key(
  action : String,
  options : @argparse.Matches,
  server : String,
  token : String,
  allow_http~ : Bool,
) -> Int32 {
  let base = "/user/ssh-keys"
  let (path, body) : (String, Json?) = match action {
    "add" => {
      let title = required(options, "title")
      let key = read_text_input(
          required(options, "key-file"),
          16384L,
          "--key-file",
        )
        .trim()
        .to_owned()
      let fields = key
        .replace(old="\t", new=" ")
        .split(" ")
        .filter(field => !field.is_empty())
      guard !key.contains("\n") &&
        !key.contains("\r") &&
        fields.next() is Some("ssh-ed25519") &&
        fields.next() is Some(payload) else {
        raise Invalid("--key-file must contain one OpenSSH Ed25519 public key")
      }
      // Submit the key fields only, without the local comment.
      (
        base,
        Some({
          "title": title,
          "public_key": "ssh-ed25519 " + payload.to_owned(),
        }),
      )
    }
    "list" => (base, None)
    "delete" => {
      let id = decimal(required(options, "key-id"))
      ("\{base}/\{id}/revoke", Some(Json::empty_object()))
    }
    _ => raise Invalid("unknown ssh-key command")
  }
  let result = request(server, token, path, body, allow_http~)
  if options.flags.get("json").unwrap_or(false) {
    println(result.stringify())
  } else {
    match (action, result) {
      ("add", { "id": String(id), "fingerprint": String(fingerprint), .. }) =>
        println(
          "Added SSH key \{terminal_text(id)} (\{terminal_text(fingerprint)}).",
        )
      ("delete", { "id": String(id), "revoked": True, .. }) =>
        println("Revoked SSH key \{terminal_text(id)}.")
      ("list", { "items": Array(keys), .. }) => {
        if keys.is_empty() {
          println("No SSH keys.")
        }
        for key in keys {
          guard key
            is {
              "id": String(id),
              "title": String(title),
              "fingerprint": String(fingerprint),
              "revoked_at": revoked,
              ..
            } else {
            raise InvalidResponse
          }
          let state = if revoked is Null { "active" } else { "revoked" }
          println(
            "\{terminal_text(id)}\t\{terminal_text(title)}\t\{terminal_text(fingerprint)}\t\{state}",
          )
        }
      }
      _ => raise InvalidResponse
    }
  }
  0
}
