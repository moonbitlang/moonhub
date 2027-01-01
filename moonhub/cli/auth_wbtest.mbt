///|
test "Windows credential roots require an explicit drive or UNC host and share" {
  for
    path in [
      "C:\\", "d:/用户/Local", "Z:\\Some Folder/config", "\\\\host\\share", "//host/share/config",
      "\\\\host/share\\folder",
    ] {
    assert_true(windows_config_absolute(path), msg=path)
  }
  for
    path in [
      "", "config", "C:", "C:folder", "1:\\dir", "/dir", "\\dir", "//host", "\\\\host\\",
      "///share", "//host//config", "//host/../config", "\\\\?\\C:\\dir", "\\\\.\\pipe\\name",
    ] {
    assert_false(windows_config_absolute(path), msg=path)
  }
}

///|
fn assert_invalid(f : () -> Unit raise CliError, msg : String) -> Unit raise {
  try f() catch {
    Invalid(_) => ()
    err => raise err
  } noraise {
    _ => fail("expected Invalid: \{msg}")
  }
}

///|
test "device code CLI options and verification URI validation" {
  assert_eq(parse_cli_device_scopes(None), "read write")
  assert_eq(parse_cli_device_scopes(Some("write,read")), "read write")
  assert_eq(parse_cli_device_scopes(Some("ssh merge read")), "read merge ssh")
  for bad in ["", "   ", "read,,write", "read read", "git:write", "openid"] {
    assert_invalid(() => ignore(parse_cli_device_scopes(Some(bad))), bad)
  }
  assert_eq(
    (parse_cli_expires_days(None), parse_cli_expires_days(Some("90"))),
    (30, 90),
  )
  for bad in ["0", "91", "-5", "abc"] {
    assert_invalid(() => ignore(parse_cli_expires_days(Some(bad))), bad)
  }
  assert_eq(
    sanitize_cli_device_name("  dev\u{001b}[31m-box\n "),
    "dev [31m-box",
  )
  assert_eq(sanitize_cli_device_name("   "), "moonhub-cli")
  assert_eq(
    validate_device_verification_uri(
      "https://moonhub.example", "https://moonhub.example/-/device",
    ),
    "https://moonhub.example/-/device",
  )
  for
    phish in [
      "https://evil.example/-/device", "https://moonhub.example.evil.example/-/device",
      "http://moonhub.example/-/device", "https://moonhub.example/-/device\n",
    ] {
    try
      ignore(validate_device_verification_uri("https://moonhub.example", phish))
    catch {
      InvalidResponse => ()
      err => raise err
    } noraise {
      _ => fail("accepted phish URI: \{phish}")
    }
  }
  let parsed = command().parse(argv=[
    "auth", "login", "--server", "https://moonhub.example", "--scopes", "read,write,merge",
    "--expires-days", "14", "--device-name", "workstation",
  ])
  let action = parsed.subcommand.unwrap().1.subcommand.unwrap().1
  assert_eq(
    (
      option(action, "scopes"),
      option(action, "expires-days"),
      option(action, "device-name"),
    ),
    (Some("read,write,merge"), Some("14"), Some("workstation")),
  )
  assert_eq(parse_required_permissions(None), [])
  assert_eq(
    parse_required_permissions(Some("merge, ssh, merge read git:write")),
    ["merge", "ssh", "read", "git:write"],
  )
  for bad in ["", "   ", "admin", "read,unknown"] {
    assert_invalid(() => ignore(parse_required_permissions(Some(bad))), bad)
  }
  let status_parsed = command().parse(argv=[
    "auth", "status", "--require", "merge,ssh",
  ])
  let status_action = status_parsed.subcommand.unwrap().1.subcommand.unwrap().1
  assert_eq(option(status_action, "require"), Some("merge,ssh"))
}

///|
async test "device code polling respects slow_down, access_denied and expired_token" {
  let token = "mh_" + "a".repeat(64)
  let sleeps : Array[Int32] = []
  let mut step = 0
  let issued = poll_device_authorization(
    () => {
      step += 1
      match step {
        1 =>
          (
            400,
            Json::object({ "error": Json::string("authorization_pending") }),
          )
        2 => (400, Json::object({ "error": Json::string("slow_down") }))
        _ => (200, Json::object({ "access_token": Json::string(token) }))
      }
    },
    ms => sleeps.push(ms),
    5,
    600,
  )
  assert_eq((issued, sleeps), (token, [5000, 5000, 10000]))
  for code in ["access_denied", "expired_token"] {
    try
      ignore(
        poll_device_authorization(
          () => (400, Json::object({ "error": Json::string(code) })),
          _ => (),
          5,
          600,
        ),
      )
    catch {
      Rejected(400, got, _) if got == code => ()
      err => raise err
    } noraise {
      _ => fail("expected \{code}")
    }
  }
}
