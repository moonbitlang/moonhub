///|
test "standalone and managed guests enforce distinct administrator and OS policies" {
  let guest : Map[String, Json] = {
    "version": 2,
    "runtime": 1,
    "assignment_version": 20,
    "capabilities": ToJson::to_json(@protocol.capabilities(containers=false)),
    "os": "macos",
    "arch": "arm64",
    "clean": true,
  }
  ignore(MacGuestHealth::validate(Json::object(guest), managed=false))
  for version in [1, 3] {
    let fields = guest.copy()
    fields["version"] = ToJson::to_json(version)
    try
      ignore(MacGuestHealth::validate(Json::object(fields), managed=false))
    catch {
      InvalidConfiguration(message) => assert_true(message.contains("rebuild"))
      e => raise e
    } noraise {
      _ => fail("accepted incompatible guest")
    }
  }
  guest["administrator"] = false
  ignore(MacGuestHealth::validate(Json::object(guest), managed=false))
  for managed in [true, false] {
    guest["administrator"] = ToJson::to_json(managed)
    guest["product_version"] = "15.4"
    ignore(MacGuestHealth::validate(Json::object(guest), managed~))
    try
      ignore(MacGuestHealth::validate(Json::object(guest), managed=!managed))
    catch {
      InvalidConfiguration(_) => ()
      e => raise e
    } noraise {
      _ => fail("accepted the wrong administrator flag")
    }
    for
      (key, value) in (
        {
          "clean": false,
          "capabilities": "unknown",
          "arch": "x64",
          "administrator": "true",
          "os": "linux",
        } : Map[String, Json]) {
      let bad = guest.copy()
      bad[key] = value
      try ignore(MacGuestHealth::validate(Json::object(bad), managed~)) catch {
        InvalidConfiguration(_) => ()
        e => raise e
      } noraise {
        _ => fail("invalid " + key)
      }
    }
    guest["product_version"] = "14.6"
    try ignore(MacGuestHealth::validate(Json::object(guest), managed~)) catch {
      InvalidConfiguration(_) => assert_true(managed)
      e => raise e
    } noraise {
      _ => assert_false(managed)
    }
  }
}

///|
test "image and guest negotiation only advertises supported worker capabilities" {
  let offered = ["scripts", "containers", "oidc", "unknown"]
  assert_eq(negotiated_capabilities(20, offered, containers=false), [
    "scripts", "oidc",
  ])
  assert_eq(negotiated_capabilities(20, offered, containers=true), [
    "scripts", "oidc", "containers",
  ])
  let partial : Json = {
    "version": 2,
    "runtime": 1,
    "assignment_version": 20,
    "capabilities": ["scripts", "checkout"],
    "os": "macos",
    "arch": "arm64",
    "clean": true,
  }
  assert_eq(MacGuestHealth::validate(partial, managed=false), [
    "scripts", "checkout",
  ])
  let legacy : Json = {
    "version": 2,
    "runtime": 1,
    "os": "macos",
    "arch": "arm64",
    "clean": true,
  }
  assert_true(MacGuestHealth::validate(legacy, managed=false).is_empty())
}
