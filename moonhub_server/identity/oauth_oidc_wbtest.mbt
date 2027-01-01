///|
async test "HumanOidcSigner::load persists stable kid across reloads and supports previous_keys rotation" {
  let dir = @fs.tmpdir(prefix="moonhub-human-oidc-test-")
  defer (@fs.rmdir(dir, recursive=true) catch { _ => () })
  let cfg1 = dir + "/human-oidc-1.json"
  let cfg2 = dir + "/human-oidc-2.json"
  let gen_script =
    #|const crypto = require('node:crypto');
    #|const fs = require('node:fs');
    #|const k1 = crypto.generateKeyPairSync('ed25519');
    #|const k2 = crypto.generateKeyPairSync('ed25519');
    #|fs.writeFileSync(process.argv[1], JSON.stringify({
    #|  private_key: k1.privateKey.export({ format: 'pem', type: 'pkcs8' })
    #|}), { mode: 0o600 });
    #|fs.writeFileSync(process.argv[2], JSON.stringify({
    #|  private_key: k2.privateKey.export({ format: 'pem', type: 'pkcs8' }),
    #|  previous_keys: [k1.publicKey.export({ format: 'pem', type: 'spki' })]
    #|}), { mode: 0o600 });
  let code = @process.run(
    "node",
    ["-e", gen_script, cfg1, cfg2],
    inherit_env=false,
  )
  assert_eq(code, 0)
  let s1a = HumanOidcSigner::load(cfg1)
  let s1b = HumanOidcSigner::load(cfg1)
  assert_eq(s1a.kid, s1b.kid)
  assert_eq(s1a.jwks_json().stringify(), s1b.jwks_json().stringify())
  let token1 = s1a.sign_id_token(
    "https://hub.example.com",
    "moonchat",
    @domain.UserId::new(7L),
    "alice",
    "Alice",
    nonce="n1",
  )
  assert_true(verify_jwt_with_jwks(token1, s1b.jwks_json()))
  // Rotate to key 2 while keeping key 1 in previous_keys.
  let s2 = HumanOidcSigner::load(cfg2)
  assert_not_eq(s2.kid, s1a.kid)
  guard s2.jwks_json() is { "keys": Array(keys), .. } else {
    fail("expected JWKS keys array")
  }
  assert_eq(keys.length(), 2)
  let token2 = s2.sign_id_token(
    "https://hub.example.com",
    "moonchat",
    @domain.UserId::new(7L),
    "alice",
    "Alice",
    nonce="n2",
  )
  assert_true(verify_jwt_with_jwks(token1, s2.jwks_json()))
  assert_true(verify_jwt_with_jwks(token2, s2.jwks_json()))
}

///|
async test "HumanOidcSigner::load fails closed on non-Ed25519 keys and unknown fields" {
  let dir = @fs.tmpdir(prefix="moonhub-human-oidc-bad-")
  defer (@fs.rmdir(dir, recursive=true) catch { _ => () })
  let rsa_cfg = dir + "/rsa.json"
  let extra_cfg = dir + "/extra.json"
  let gen_bad =
    #|const crypto = require('node:crypto');
    #|const fs = require('node:fs');
    #|const rsa = crypto.generateKeyPairSync('rsa', { modulusLength: 2048 });
    #|const ed = crypto.generateKeyPairSync('ed25519');
    #|fs.writeFileSync(process.argv[1], JSON.stringify({
    #|  private_key: rsa.privateKey.export({ format: 'pem', type: 'pkcs8' })
    #|}), { mode: 0o600 });
    #|fs.writeFileSync(process.argv[2], JSON.stringify({
    #|  private_key: ed.privateKey.export({ format: 'pem', type: 'pkcs8' }),
    #|  issuer: 'https://unexpected.example.com'
    #|}), { mode: 0o600 });
  assert_eq(
    @process.run("node", ["-e", gen_bad, rsa_cfg, extra_cfg], inherit_env=false),
    0,
  )
  for bad in [rsa_cfg, extra_cfg] {
    try ignore(HumanOidcSigner::load(bad)) catch {
      @domain.BadRequest(_) => ()
      err => raise err
    } noraise {
      _ => fail("expected BadRequest for invalid human OIDC config: " + bad)
    }
  }
}
