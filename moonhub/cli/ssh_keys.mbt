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
          ignore_bom=true,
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
        Some(
          ToJson::to_json(@v1.AddSshKey::{
            title,
            public_key: "ssh-ed25519 " + payload.to_owned(),
          }),
        ),
      )
    }
    "list" => (base, None)
    "delete" => {
      let id = decimal(required(options, "key-id"))
      ("\{base}/\{id}/revoke", Some(ToJson::to_json(@v1.EmptyRequest::{ })))
    }
    _ => raise Invalid("unknown ssh-key command")
  }
  let result = request(server, token, path, body, allow_http~)
  let json = options.flags.get("json").unwrap_or(false)
  match action {
    "add" => {
      let key : @v1.KeyCreated = decode_response(result)
      if !json {
        println(
          "Added SSH key \{key.id.0} (\{terminal_text(key.fingerprint)}).",
        )
      }
    }
    "delete" => {
      let key : @v1.KeyRevoked = decode_response(result)
      guard key.revoked else { raise InvalidResponse }
      if !json {
        println("Revoked SSH key \{key.id.0}.")
      }
    }
    _ => {
      let keys : @v1.ListResponse[@v1.SshKeyResponse] = decode_response(result)
      if !json {
        if keys.items.is_empty() {
          println("No SSH keys.")
        }
        for key in keys.items {
          let state = if key.revoked_at.0 is None {
            "active"
          } else {
            "revoked"
          }
          println(
            "\{key.id.0}\t\{terminal_text(key.title)}\t\{terminal_text(key.fingerprint)}\t\{state}",
          )
        }
      }
    }
  }
  if json {
    println(result.stringify())
  }
  0
}
