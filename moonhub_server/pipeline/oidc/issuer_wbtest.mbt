///|
async test "OIDC configuration rejects non-RSA weak keys insecure issuers and private previous keys" {
  @test_support.with_repository_test_data((_, root) => {
    let path = root + "/oidc.json"
    @test_support.create_oidc_config(path, "http://issuer.example")
    try ignore(OidcIssuer::load(path)) catch {
      @domain.BadRequest(_) => ()
      err => raise err
    } noraise {
      _ => fail("accepted HTTP issuer")
    }
    @test_support.create_oidc_config(path, "https://issuer.example")
    let issuer = OidcIssuer::load(path)
    assert_true(
      issuer.discovery()
      is {
        "issuer": String("https://issuer.example"),
        "jwks_uri": String("https://issuer.example/-/oidc/jwks"),
        ..
      },
    )
    for kind in ["rsa", "ec"] {
      let code = @process.run(
          "node",
          [
            "-e", "const c=require('node:crypto'),fs=require('node:fs');const type=process.argv[2];const {privateKey}=c.generateKeyPairSync(type,type==='rsa'?{modulusLength:1024}:{namedCurve:'prime256v1'});fs.writeFileSync(process.argv[1],JSON.stringify({issuer:'https://issuer.example',private_key:privateKey.export({type:'pkcs8',format:'pem'})}),{mode:0o600});",
            path, kind,
          ],
          inherit_env=false,
        ).exit_code
      assert_eq(code, 0)
      try ignore(OidcIssuer::load(path)) catch {
        @domain.BadRequest(_) => ()
        err => raise err
      } noraise {
        _ => fail("accepted weak or non-RSA key")
      }
    }
    @test_support.create_oidc_config(path, "https://issuer.example")
    let original = @fs.read_text(path)
    for
      field in [
        "issuer", "private_key", "audiences", "previous_keys", "allow_http", "input",
      ] {
      let json = @json.parse(original)
      guard json is Object(fields) else { fail("invalid config") }
      fields[field] = match field {
        "allow_http" => true
        "input" => "forged"
        "issuer" => "https://issuer.example/"
        "private_key" => "broken private key"
        "audiences" => ["", "sts.amazonaws.com"]
        _ => [{ "kty": "RSA", "n": "abc", "e": "AQAB", "d": "private" }]
      }
      @fs.write_text(path, json.stringify())
      try ignore(OidcIssuer::load(path)) catch {
        @domain.BadRequest(_) => ()
        err => raise err
      } noraise {
        _ => fail("accepted invalid " + field)
      }
    }
  })
}

///|
async test "OIDC key rotation publishes old public keys while signing with the new key" {
  @test_support.with_repository_test_data((_, root) => {
    let old_path = root + "/old-key.json"
    let new_path = root + "/new-key.json"
    @test_support.create_oidc_config(old_path, "https://issuer.example")
    @test_support.create_oidc_config(new_path, "https://issuer.example")
    let old = OidcIssuer::load(old_path)
    let config = @json.parse(@fs.read_text(new_path))
    guard config is Object(fields) else { fail("invalid config") }
    fields["previous_keys"] = ToJson::to_json(old.keys)
    @fs.write_text(new_path, config.stringify())
    let current = OidcIssuer::load(new_path)
    assert_true(current.kid != old.kid)
    assert_true(
      current.keys.length() == 2 &&
      current.keys.any(key => key.kid == Some(old.kid)),
    )
    let claims : OidcClaims = {
      iss: current.issuer,
      sub: "job",
      aud: "aud",
      iat: 10,
      nbf: 10,
      exp: 20,
      jti: "j",
      repository: "alice/demo",
      repository_id: "1",
      reference: "refs/heads/main",
      sha: "abc",
      run_id: "2",
      run_attempt: "1",
      job_id: "3",
      event_name: "push",
      workflow_ref: "workflow",
    }
    let token = current.sign(claims)
    assert_eq(
      token.split(".").collect()[1].to_owned(),
      base64url(
        @utf8.encode(
          (
            #|{"iss":"https://issuer.example","sub":"job","aud":"aud","iat":10,"nbf":10,"exp":20,"jti":"j","repository":"alice/demo","repository_id":"1","ref":"refs/heads/main","sha":"abc","run_id":"2","run_attempt":"1","job_id":"3","event_name":"push","workflow_ref":"workflow"}
          ),
        ),
      ),
    )
    let header = token.split(".").next().unwrap()
    assert_eq(
      header,
      base64url(
        @utf8.encode(
          ({ "alg": "RS256", "typ": "JWT", "kid": current.kid } : Json).stringify(),
        ),
      ),
    )
    assert_true(!current.jwks().stringify().contains("PRIVATE KEY"))
  })
}
