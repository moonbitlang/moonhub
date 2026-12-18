///|
test "standalone and managed guests enforce distinct administrator and OS policies" {
  let guest : Map[String, Json] = {
    "version": 1,
    "runtime": 1,
    "assignment_version": 20,
    "capabilities": ToJson::to_json(@protocol.capabilities(containers=false)),
    "os": "macos",
    "arch": "arm64",
    "clean": true,
  }
  MacGuestHealth::validate(Json::object(guest), managed=false)
  guest["administrator"] = false
  MacGuestHealth::validate(Json::object(guest), managed=false)
  for managed in [true, false] {
    guest["administrator"] = ToJson::to_json(managed)
    guest["product_version"] = "15.4"
    MacGuestHealth::validate(Json::object(guest), managed~)
    try MacGuestHealth::validate(Json::object(guest), managed=!managed) catch {
      InvalidConfiguration(_) => ()
      e => raise e
    } noraise {
      _ => fail("accepted the wrong administrator flag")
    }
    for
      (key, value) in (
        {
          "clean": false,
          "assignment_version": 19,
          "capabilities": ["scripts"],
          "arch": "x64",
          "administrator": "true",
          "os": "linux",
        } : Map[String, Json]) {
      let bad = guest.copy()
      bad[key] = value
      try MacGuestHealth::validate(Json::object(bad), managed~) catch {
        InvalidConfiguration(_) => ()
        e => raise e
      } noraise {
        _ => fail("invalid " + key)
      }
    }
    guest["product_version"] = "14.6"
    try MacGuestHealth::validate(Json::object(guest), managed~) catch {
      InvalidConfiguration(_) => assert_true(managed)
      e => raise e
    } noraise {
      _ => assert_false(managed)
    }
  }
}
