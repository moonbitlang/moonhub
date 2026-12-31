///|
#derive(FromJson)
priv struct IssuerConfig {
  issuer : String
  private_key : String
  previous_keys : Array[PublicKey]?
  audiences : Array[String]?
}

///|
#derive(ToJson)
priv struct SigningRequest {
  issuer : String
  private_key : String
  previous_keys : Array[PublicKey]?
  allow_http : Bool
  input : String?
}

///|
#derive(ToJson(fields(purpose(rename="use"))), FromJson(fields(purpose(rename="use"))))
priv struct PublicKey {
  kty : String
  n : String
  e : String
  kid : String?
  alg : String?
  purpose : String?
}

///|
#derive(FromJson)
priv struct SigningKeys {
  kid : String
  keys : Array[PublicKey]
}

///|
#derive(ToJson)
priv struct KeySet {
  keys : Array[PublicKey]
}

///|
#derive(FromJson)
priv struct Signature {
  signature : String
}

///|
#derive(ToJson)
priv struct DiscoveryDocument {
  issuer : String
  jwks_uri : String
  response_types_supported : Array[String]
  subject_types_supported : Array[String]
  id_token_signing_alg_values_supported : Array[String]
  claims_supported : Array[String]
}

///|
#derive(ToJson)
priv struct JwtHeader {
  alg : String
  typ : String
  kid : String
}

///|
// Private material stays in the coordinator process. Node's standard crypto
// implementation receives it through stdin, never argv, env, logs or a job plan.
struct OidcIssuer {
  config : SigningRequest
  node : String
  kid : String
  issuer : String
  audiences : Array[String]
  keys : Array[PublicKey]
  signing : @async.Semaphore
}

///|
let oidc_crypto_program : String =
  #|const fs = require('node:fs');
  #|const crypto = require('node:crypto');
  #|try {
  #|  const x = JSON.parse(fs.readFileSync(0, 'utf8'));
  #|  const key = crypto.createPrivateKey(x.private_key);
  #|  if (key.asymmetricKeyType !== 'rsa' || key.asymmetricKeyDetails.modulusLength < 2048 || key.asymmetricKeyDetails.modulusLength > 4096) throw Error();
  #|  const pub = crypto.createPublicKey(key);
  #|  const active = pub.export({format:'jwk'});
  #|  active.kid = crypto.createHash('sha256').update(pub.export({format:'der',type:'spki'})).digest('base64url');
  #|  active.alg = 'RS256'; active.use = 'sig';
  #|  const previous = x.previous_keys || [];
  #|  if (!Array.isArray(previous) || previous.length > 7) throw Error();
  #|  const keys = [active];
  #|  for (const jwk of previous) {
  #|    if (Object.keys(jwk).some(k => !['kty','n','e','kid','alg','use'].includes(k)) || jwk.kty !== 'RSA') throw Error();
  #|    const p = crypto.createPublicKey({key:jwk,format:'jwk'});
  #|    if (p.asymmetricKeyDetails.modulusLength < 2048 || p.asymmetricKeyDetails.modulusLength > 4096) throw Error();
  #|    const k = p.export({format:'jwk'});
  #|    k.kid = crypto.createHash('sha256').update(p.export({format:'der',type:'spki'})).digest('base64url');
  #|    k.alg = 'RS256'; k.use = 'sig';
  #|    if (keys.some(v => v.kid === k.kid)) throw Error();
  #|    keys.push(k);
  #|  }
  #|  const u = new URL(x.issuer);
  #|  if (u.origin !== x.issuer || u.username || u.password || (!x.allow_http && (u.protocol !== 'https:' || u.port)) || (x.allow_http && !['http:','https:'].includes(u.protocol))) throw Error();
  #|  if (x.input !== undefined) {
  #|    if (typeof x.input !== 'string' || x.input.length > 32768) throw Error();
  #|    process.stdout.write(JSON.stringify({signature:crypto.sign('RSA-SHA256',Buffer.from(x.input),{key,padding:crypto.constants.RSA_PKCS1_PADDING}).toString('base64url')}));
  #|  } else process.stdout.write(JSON.stringify({kid:active.kid,keys}));
  #|} catch { process.stderr.write('Invalid OIDC signing configuration'); process.exitCode = 1; }

///|
async fn oidc_crypto(node : String, config : SigningRequest) -> Json {
  @async.with_timeout(10000, () => {
    let mut result = Json::null()
    @async.with_task_group(group => {
      let (input, writer) = @process.write_to_process()
      defer input.close()
      defer writer.close()
      group.spawn_bg(() => {
        writer.text.write(ToJson::to_json(config).stringify())
        writer.close()
      })
      let output_result = @process.run(
        node,
        ["-e", oidc_crypto_program],
        stdin=Shared(input),
        inherit_env=false,
        stdout=Collect,
        stderr=Collect,
      )
      let code = output_result.exit_code
      guard code == 0 && output_result.stdout_binary().length() <= 16384 else {
        raise @domain.BadRequest(message="invalid OIDC signing configuration")
      }
      result = @json.parse(output_result.stdout_text())
    })
    result
  })
}

///|
pub async fn OidcIssuer::load(
  path : String,
  node~ : String = "node",
  allow_http~ : Bool = false,
) -> OidcIssuer {
  let bytes = @fs.read_binary(path)
  guard bytes.length() <= 65536 else {
    raise @domain.BadRequest(message="OIDC configuration exceeds 64 KiB")
  }
  let config = @json.parse(@utf8.decode(bytes))
  guard config is Object(fields) &&
    fields
    .keys()
    .all(key => {
      ["issuer", "private_key", "previous_keys", "audiences"].contains(key)
    }) else {
    raise @domain.BadRequest(message="invalid OIDC signing configuration")
  }
  let disk : IssuerConfig = @json.from_json(config) catch {
    _ => raise @domain.BadRequest(message="invalid OIDC signing configuration")
  }
  let issuer = disk.issuer
  guard issuer.length() <= 320 else {
    raise @domain.BadRequest(message="invalid OIDC signing configuration")
  }
  let audiences = disk.audiences.unwrap_or(["sts.amazonaws.com"])
  guard !audiences.is_empty() &&
    audiences.length() <= 16 &&
    audiences.all(aud => {
      !aud.is_empty() &&
      @utf8.encode(aud).length() <= 256 &&
      aud.iter().all(ch => ch.to_int() > 32 && ch.to_int() < 127)
    }) else {
    raise @domain.BadRequest(message="invalid OIDC audiences")
  }
  if fields.get("previous_keys") is Some(Array(keys)) {
    for key in keys {
      guard key is Object(properties) &&
        properties
        .keys()
        .all(k => ["kty", "n", "e", "kid", "alg", "use"].contains(k)) else {
        raise @domain.BadRequest(message="invalid OIDC signing configuration")
      }
    }
  }
  let config : SigningRequest = {
    issuer,
    private_key: disk.private_key,
    previous_keys: disk.previous_keys,
    allow_http,
    input: None,
  }
  let public : SigningKeys = @json.from_json(oidc_crypto(node, config)) catch {
    _ => raise @domain.BadRequest(message="invalid OIDC signing configuration")
  }
  {
    config,
    node,
    kid: public.kid,
    issuer,
    audiences,
    keys: public.keys,
    signing: @async.Semaphore(4),
  }
}

///|
pub fn OidcIssuer::discovery(self : OidcIssuer) -> Json {
  ToJson::to_json(DiscoveryDocument::{
    issuer: self.issuer,
    jwks_uri: self.issuer + "/-/oidc/jwks",
    response_types_supported: ["id_token"],
    subject_types_supported: ["public"],
    id_token_signing_alg_values_supported: ["RS256"],
    claims_supported: [
      "iss", "sub", "aud", "iat", "nbf", "exp", "jti", "repository", "repository_id",
      "ref", "sha", "run_id", "job_id", "event_name", "workflow_ref",
    ],
  })
}

///|
pub fn OidcIssuer::jwks(self : OidcIssuer) -> Json {
  ToJson::to_json(KeySet::{ keys: self.keys, })
}

///|
async fn OidcIssuer::sign(self : OidcIssuer, claims : OidcClaims) -> String {
  let header : Json = ToJson::to_json(JwtHeader::{
    alg: "RS256",
    typ: "JWT",
    kid: self.kid,
  })
  let input = base64url(@utf8.encode(header.stringify())) +
    "." +
    base64url(@utf8.encode(ToJson::to_json(claims).stringify()))
  let result : Signature = @json.from_json(
    oidc_crypto(self.node, { ..self.config, input: Some(input), }),
  ) catch {
    _ => raise @domain.BadRequest(message="OIDC signing failed")
  }
  input + "." + result.signature
}

///|
fn base64url(bytes : Bytes) -> String {
  @base64.encode(bytes)
  .replace_all(old="+", new="-")
  .replace_all(old="/", new="_")
  .trim_end(chars="=")
  .to_owned()
}
