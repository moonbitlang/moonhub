///|
#derive(ToJson)
priv struct MirrorPublicKey {
  public_key : String
}

///|
/// Preserve response extensions except credentials in mirror and webhook data.
fn remove_credentials(value : Json) -> Unit {
  match value {
    Object(fields) => {
      for key in ["secret", "private_key", "token"] {
        fields.remove(key)
      }
      for _, child in fields {
        remove_credentials(child)
      }
    }
    Array(items) => items.each(remove_credentials)
    _ => ()
  }
}

///|
priv enum OutputPolicy {
  SecretList(Json)
  Secret(Json)
  SecretDeleted(Json)
  TokenMetadata(@v1.RepositoryTokenMetadata)
  PublicKey(@v1.Mirror)
}

///|
fn OutputPolicy::prepare(self : OutputPolicy) -> Json raise CliError {
  match self {
    SecretList(response) =>
      ToJson::to_json(
        (decode_response(response) : @v1.ListResponse[@v1.SecretMetadata]),
      )
    Secret(response) =>
      ToJson::to_json((decode_response(response) : @v1.SecretMetadata))
    SecretDeleted(response) => {
      require_acknowledgement(response)
      ToJson::to_json(@v1.Acknowledgement::{ ok: true, })
    }
    TokenMetadata(metadata) => ToJson::to_json(metadata)
    PublicKey(response) => {
      let key = response.public_key
      guard !key.is_empty() else {
        raise Invalid(
          "This mirror has no SSH key. Save its settings to generate one.",
        )
      }
      ToJson::to_json(MirrorPublicKey::{ public_key: key, })
    }
  }
}

///|
/// Keep the wire object for JSON output and the decoded value for custom text renderers.
fn[T : @json.FromJson] checked_output(
  response : Json,
) -> (Json, T) raise CliError {
  (response, decode_response(response))
}

///|
fn require_acknowledgement(response : Json) -> Unit raise CliError {
  let ack : @v1.Acknowledgement = decode_response(response)
  guard ack.ok else { raise InvalidResponse }
}

///|
// These commands print each original item, including server extensions, in text mode.
// Call only after decoding the entire typed response.
fn print_json_items(response : Json, json : Bool) -> Unit raise CliError {
  if json {
    println(response.stringify())
  } else {
    let list : @v1.ListResponse[Json] = decode_response(response)
    for item in list.items {
      println(item.stringify())
    }
  }
}
