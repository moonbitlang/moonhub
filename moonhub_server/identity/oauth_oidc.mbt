///|
/// Dedicated Human OIDC ID-Token signer (Ed25519 / EdDSA), strictly isolated
/// from Workflow OIDC (`pipeline/oidc`, RS256 at `/-/oidc/jwks`).
/// Private key material is never passed via argv, env, or logs.
pub struct HumanOidcSigner {
  private_pem : String
  kid : String
  jwk : Json
  previous_jwks : Array[Json]
  node : String
  signing : @async.Semaphore
}

///|
let human_oidc_keygen_script : String =
  #|const crypto = require('node:crypto');
  #|const { privateKey, publicKey } = crypto.generateKeyPairSync('ed25519');
  #|const jwk = publicKey.export({ format: 'jwk' });
  #|const spki = publicKey.export({ format: 'der', type: 'spki' });
  #|jwk.kid = 'human-' + crypto.createHash('sha256').update(spki).digest('base64url').slice(0, 24);
  #|jwk.alg = 'EdDSA';
  #|jwk.use = 'sig';
  #|process.stdout.write(JSON.stringify({
  #|  private_pem: privateKey.export({ format: 'pem', type: 'pkcs8' }),
  #|  kid: jwk.kid,
  #|  jwk
  #|}));

///|
let human_oidc_load_script : String =
  #|const fs = require('node:fs');
  #|const crypto = require('node:crypto');
  #|function exportEd25519Jwk(pub) {
  #|  if (pub.asymmetricKeyType !== 'ed25519') throw new Error('ed25519 required');
  #|  const jwk = pub.export({ format: 'jwk' });
  #|  const spki = pub.export({ format: 'der', type: 'spki' });
  #|  jwk.kid = 'human-' + crypto.createHash('sha256').update(spki).digest('base64url').slice(0, 24);
  #|  jwk.alg = 'EdDSA';
  #|  jwk.use = 'sig';
  #|  return jwk;
  #|}
  #|try {
  #|  const req = JSON.parse(fs.readFileSync(0, 'utf8'));
  #|  if (typeof req.private_key !== 'string' || !req.private_key.trim()) {
  #|    throw new Error('private_key required');
  #|  }
  #|  const priv = crypto.createPrivateKey(req.private_key);
  #|  if (priv.asymmetricKeyType !== 'ed25519') throw new Error('ed25519 required');
  #|  const pub = crypto.createPublicKey(priv);
  #|  const jwk = exportEd25519Jwk(pub);
  #|  const seen = new Set([jwk.kid]);
  #|  const previous_jwks = [];
  #|  const prev = Array.isArray(req.previous_keys) ? req.previous_keys : [];
  #|  if (prev.length > 8) throw new Error('too many previous_keys');
  #|  for (const raw of prev) {
  #|    if (typeof raw !== 'string' || !raw.trim()) throw new Error('invalid previous key');
  #|    const prevPub = crypto.createPublicKey(raw);
  #|    const prevJwk = exportEd25519Jwk(prevPub);
  #|    if (!seen.has(prevJwk.kid)) {
  #|      seen.add(prevJwk.kid);
  #|      previous_jwks.push(prevJwk);
  #|    }
  #|  }
  #|  process.stdout.write(JSON.stringify({
  #|    private_pem: priv.export({ format: 'pem', type: 'pkcs8' }),
  #|    kid: jwk.kid,
  #|    jwk,
  #|    previous_jwks
  #|  }));
  #|} catch {
  #|  process.stderr.write('invalid human oidc signing config');
  #|  process.exitCode = 1;
  #|}

///|
let human_oidc_sign_script : String =
  #|const fs = require('node:fs');
  #|const crypto = require('node:crypto');
  #|try {
  #|  const req = JSON.parse(fs.readFileSync(0, 'utf8'));
  #|  const key = crypto.createPrivateKey(req.private_pem);
  #|  if (key.asymmetricKeyType !== 'ed25519') throw new Error('ed25519 required');
  #|  const sig = crypto.sign(null, Buffer.from(req.input, 'utf8'), key).toString('base64url');
  #|  process.stdout.write(JSON.stringify({ signature: sig }));
  #|} catch (e) {
  #|  process.stderr.write('human oidc sign failed');
  #|  process.exitCode = 1;
  #|}

///|
let human_oidc_verify_script : String =
  #|const fs = require('node:fs');
  #|const crypto = require('node:crypto');
  #|try {
  #|  const req = JSON.parse(fs.readFileSync(0, 'utf8'));
  #|  const parts = String(req.jwt || '').split('.');
  #|  if (parts.length !== 3) throw new Error('malformed');
  #|  const header = JSON.parse(Buffer.from(parts[0], 'base64url').toString('utf8'));
  #|  const payload = JSON.parse(Buffer.from(parts[1], 'base64url').toString('utf8'));
  #|  const jwk = (req.jwks && Array.isArray(req.jwks.keys)) ? req.jwks.keys.find(k => k.kid === header.kid) : null;
  #|  if (!jwk) { process.stdout.write(JSON.stringify({ valid: false })); process.exit(0); }
  #|  const pub = crypto.createPublicKey({ key: jwk, format: 'jwk' });
  #|  const ok = header.alg === 'EdDSA'
  #|    ? crypto.verify(null, Buffer.from(parts[0] + '.' + parts[1], 'utf8'), pub, Buffer.from(parts[2], 'base64url'))
  #|    : (header.alg === 'RS256'
  #|        ? crypto.verify('RSA-SHA256', Buffer.from(parts[0] + '.' + parts[1], 'utf8'), { key: pub, padding: crypto.constants.RSA_PKCS1_PADDING }, Buffer.from(parts[2], 'base64url'))
  #|        : false);
  #|  process.stdout.write(JSON.stringify({ valid: Boolean(ok), header, payload }));
  #|} catch {
  #|  process.stdout.write(JSON.stringify({ valid: false }));
  #|}

///|
pub async fn HumanOidcSigner::ephemeral(
  node~ : String = "node",
) -> HumanOidcSigner {
  let (code, output, _) = @process.collect_output(
    node,
    ["-e", human_oidc_keygen_script],
    inherit_env=false,
  )
  guard code == 0 else {
    raise @domain.BadRequest(
      message="could not initialize human OIDC signing key",
    )
  }
  let parsed = @json.parse(output.text())
  guard parsed
    is {
      "private_pem": String(private_pem),
      "kid": String(kid),
      "jwk": jwk,
      ..
    } else {
    raise @domain.BadRequest(message="invalid human OIDC key output")
  }
  {
    private_pem,
    kid,
    jwk,
    previous_jwks: [],
    node,
    signing: @async.Semaphore(4),
  }
}

///|
/// Load a persistent Human OIDC signing key configuration from disk.
/// Expects a JSON object with allowlisted keys `private_key` (Ed25519 PKCS#8 PEM)
/// and optional `previous_keys` (up to 8 Ed25519 public key PEMs for JWKS rotation).
/// Fails closed on unreadable, oversized, or non-Ed25519 key material.
pub async fn HumanOidcSigner::load(
  path : String,
  node~ : String = "node",
) -> HumanOidcSigner {
  let bytes = @fs.read_file(path)
  guard bytes.binary().length() <= 65536 else {
    raise @domain.BadRequest(message="human OIDC configuration exceeds 64 KiB")
  }
  let config = @json.parse(bytes.text())
  guard config is Object(fields) &&
    fields.keys().all(key => ["private_key", "previous_keys"].contains(key)) &&
    fields.get("private_key") is Some(String(_)) else {
    raise @domain.BadRequest(message="invalid human OIDC signing configuration")
  }
  if fields.get("previous_keys") is Some(prev) {
    guard prev is Array(items) &&
      items.length() <= 8 &&
      items.all(item => item is String(_)) else {
      raise @domain.BadRequest(
        message="invalid human OIDC previous_keys configuration",
      )
    }
  }
  let raw_json = config.stringify()
  let parsed = @async.with_timeout(10000, () => {
    @async.with_task_group(group => {
      let (stdin_pipe, writer) = @process.write_to_process()
      defer writer.close()
      group.spawn_bg(() => {
        writer.write(raw_json)
        writer.close()
      })
      let (code, output, _) = @process.collect_output(
        node,
        ["-e", human_oidc_load_script],
        stdin=stdin_pipe,
        inherit_env=false,
      )
      guard code == 0 else {
        raise @domain.BadRequest(
          message="invalid human OIDC signing key configuration",
        )
      }
      @json.parse(output.text())
    })
  })
  guard parsed
    is {
      "private_pem": String(private_pem),
      "kid": String(kid),
      "jwk": jwk,
      "previous_jwks": Array(previous_jwks),
      ..
    } else {
    raise @domain.BadRequest(message="invalid human OIDC key output")
  }
  { private_pem, kid, jwk, previous_jwks, node, signing: @async.Semaphore(4), }
}

///|
pub fn HumanOidcSigner::jwks_json(self : HumanOidcSigner) -> Json {
  let keys : Array[Json] = [self.jwk]
  for prev in self.previous_jwks {
    keys.push(prev)
  }
  { "keys": Json::array(keys) }
}

///|
pub fn HumanOidcSigner::discovery_json(origin : String) -> Json {
  let clean = origin.trim_end(chars="/").to_owned()
  let issuer = "\{clean}/-/oauth"
  {
    "issuer": Json::string(issuer),
    "authorization_endpoint": Json::string("\{clean}/-/oauth/authorize"),
    "token_endpoint": Json::string("\{clean}/-/oauth/token"),
    "userinfo_endpoint": Json::string("\{clean}/-/oauth/userinfo"),
    "jwks_uri": Json::string("\{clean}/-/oauth/jwks"),
    "response_types_supported": Json::array([Json::string("code")]),
    "subject_types_supported": Json::array([Json::string("public")]),
    "id_token_signing_alg_values_supported": Json::array([Json::string("EdDSA")]),
    "code_challenge_methods_supported": Json::array([Json::string("S256")]),
    "scopes_supported": Json::array([
      Json::string("openid"),
      Json::string("profile"),
      Json::string("teams:read"),
      Json::string("cas:read"),
      Json::string("cas:write"),
      Json::string("read"),
      Json::string("write"),
    ]),
  }
}

///|
fn base64url_encode(bytes : Bytes) -> String {
  let alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"
  let out = StringBuilder()
  let len = bytes.length()
  let mut i = 0
  while i < len {
    let b0 = bytes[i].to_int()
    let b1 = if i + 1 < len { bytes[i + 1].to_int() } else { 0 }
    let b2 = if i + 2 < len { bytes[i + 2].to_int() } else { 0 }
    let triple = (b0 << 16) | (b1 << 8) | b2
    out.write_char(alphabet[(triple >> 18) & 63].to_int().unsafe_to_char())
    out.write_char(alphabet[(triple >> 12) & 63].to_int().unsafe_to_char())
    if i + 1 < len {
      out.write_char(alphabet[(triple >> 6) & 63].to_int().unsafe_to_char())
    }
    if i + 2 < len {
      out.write_char(alphabet[triple & 63].to_int().unsafe_to_char())
    }
    i += 3
  }
  out.to_string()
}

///|
/// Sign a short-lived Human OIDC `id_token` (`iss = <origin>/-/oauth`,
/// `aud = client_id`, `sub = user:<id>`, `alg = EdDSA`).
pub async fn HumanOidcSigner::sign_id_token(
  self : HumanOidcSigner,
  origin : String,
  client_id : String,
  user_id : @domain.UserId,
  name_key : String,
  display_name : String,
  nonce? : String,
  include_profile~ : Bool = true,
  ttl_seconds~ : Int64 = 3600L,
) -> String {
  let now_sec = (@env.now() / 1000UL).reinterpret_as_int64()
  let header : Json = {
    "alg": "EdDSA",
    "typ": "JWT",
    "kid": Json::string(self.kid),
  }
  let claims : Map[String, Json] = {
    "iss": Json::string("\{origin.trim_end(chars="/")}/-/oauth"),
    "sub": Json::string("user:\{user_id.0}"),
    "aud": Json::string(client_id),
    "iat": Json::number(now_sec.to_double()),
    "exp": Json::number((now_sec + ttl_seconds).to_double()),
  }
  if include_profile {
    claims["preferred_username"] = Json::string(name_key)
    claims["name"] = Json::string(display_name)
  }
  if nonce is Some(n) && !n.is_empty() {
    claims["nonce"] = Json::string(n)
  }
  let encoded_header = base64url_encode(@utf8.encode(header.stringify()))
  let encoded_payload = base64url_encode(
    @utf8.encode(Json::object(claims).stringify()),
  )
  let signing_input = "\{encoded_header}.\{encoded_payload}"
  self.signing.acquire()
  defer self.signing.release()
  let sig = @async.with_timeout(10000, () => {
    @async.with_task_group(group => {
      let (stdin_pipe, writer) = @process.write_to_process()
      defer writer.close()
      let req_json : Json = {
        "private_pem": Json::string(self.private_pem),
        "input": Json::string(signing_input),
      }
      group.spawn_bg(() => {
        writer.write(req_json.stringify())
        writer.close()
      })
      let (code, output, _) = @process.collect_output(
        self.node,
        ["-e", human_oidc_sign_script],
        stdin=stdin_pipe,
        inherit_env=false,
      )
      guard code == 0 else {
        raise @domain.BadRequest(message="human OIDC signing failed")
      }
      guard @json.parse(output.text()) is { "signature": String(sig), .. } else {
        raise @domain.BadRequest(message="invalid human OIDC signature output")
      }
      sig
    })
  })
  "\{signing_input}.\{sig}"
}

///|
/// Verify a JWT against an arbitrary JWKS JSON object (used to verify Human
/// OIDC tokens and prove trust-domain isolation against Workflow OIDC JWKS).
pub async fn verify_jwt_with_jwks(
  jwt : String,
  jwks : Json,
  node~ : String = "node",
) -> Bool {
  @async.with_timeout(10000, () => {
    @async.with_task_group(group => {
      let (stdin_pipe, writer) = @process.write_to_process()
      defer writer.close()
      let req_json : Json = { "jwt": Json::string(jwt), "jwks": jwks }
      group.spawn_bg(() => {
        writer.write(req_json.stringify())
        writer.close()
      })
      let (code, output, _) = @process.collect_output(
        node,
        ["-e", human_oidc_verify_script],
        stdin=stdin_pipe,
        inherit_env=false,
      )
      guard code == 0 else { return false }
      @json.parse(output.text()) is { "valid": True, .. }
    })
  })
}
