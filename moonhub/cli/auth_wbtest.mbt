///|
fn lookup_env(vars : Map[String, String]) -> (String) -> String? {
  name => vars.get(name)
}

///|
test "credential paths resolve Unix XDG_CONFIG_HOME and HOME" {
  assert_eq(
    resolve_credential_paths(
      false,
      lookup_env({ "XDG_CONFIG_HOME": "/etc/xdg/", "HOME": "/home/alice" }),
    ),
    ("/etc/xdg/moonhub", "/etc/xdg/moonhub/auth.json"),
  )
  assert_eq(
    resolve_credential_paths(
      false,
      lookup_env({ "XDG_CONFIG_HOME": "", "HOME": "/home/alice/" }),
    ),
    ("/home/alice/.config/moonhub", "/home/alice/.config/moonhub/auth.json"),
  )
  assert_eq(
    resolve_credential_paths(false, lookup_env({ "XDG_CONFIG_HOME": "/" })),
    ("/moonhub", "/moonhub/auth.json"),
  )
  assert_eq(
    resolve_credential_paths(false, lookup_env({ "HOME": "/" })),
    ("/.config/moonhub", "/.config/moonhub/auth.json"),
  )
  for
    env in [
      ({} : Map[String, String]),
      { "HOME": "" },
      { "XDG_CONFIG_HOME": "relative/config", "HOME": "/home/alice" },
      { "HOME": "relative/home" },
      { "XDG_CONFIG_HOME": "C:\\Users\\alice\\config" },
    ] {
    try resolve_credential_paths(false, lookup_env(env)) catch {
      Invalid(message) =>
        assert_eq(
          message, "HOME or XDG_CONFIG_HOME must name an absolute directory",
        )
      err => raise err
    } noraise {
      _ => fail("accepted invalid Unix credential path")
    }
  }
}

///|
test "credential paths resolve Windows XDG_CONFIG_HOME, APPDATA, USERPROFILE and HOME" {
  assert_eq(
    resolve_credential_paths(
      true,
      lookup_env({
        "XDG_CONFIG_HOME": "C:/Users/alice/.config/",
        "APPDATA": "C:\\Users\\alice\\AppData\\Roaming",
      }),
    ),
    (
      "C:\\Users\\alice\\.config\\moonhub", "C:\\Users\\alice\\.config\\moonhub\\auth.json",
    ),
  )
  assert_eq(
    resolve_credential_paths(
      true,
      lookup_env({
        "XDG_CONFIG_HOME": "",
        "APPDATA": "C:\\Users\\alice\\AppData\\Roaming\\",
        "USERPROFILE": "C:\\Users\\alice",
      }),
    ),
    (
      "C:\\Users\\alice\\AppData\\Roaming\\moonhub", "C:\\Users\\alice\\AppData\\Roaming\\moonhub\\auth.json",
    ),
  )
  assert_eq(
    resolve_credential_paths(
      true,
      lookup_env({
        "APPDATA": "",
        "USERPROFILE": "C:\\Users\\alice",
        "HOME": "D:\\home\\alice",
      }),
    ),
    (
      "C:\\Users\\alice\\.config\\moonhub", "C:\\Users\\alice\\.config\\moonhub\\auth.json",
    ),
  )
  assert_eq(
    resolve_credential_paths(true, lookup_env({ "HOME": "D:/Users/alice/" })),
    (
      "D:\\Users\\alice\\.config\\moonhub", "D:\\Users\\alice\\.config\\moonhub\\auth.json",
    ),
  )
  assert_eq(
    resolve_credential_paths(true, lookup_env({ "XDG_CONFIG_HOME": "C:\\" })),
    ("C:\\moonhub", "C:\\moonhub\\auth.json"),
  )
  assert_eq(
    resolve_credential_paths(true, lookup_env({ "USERPROFILE": "C:/" })),
    ("C:\\.config\\moonhub", "C:\\.config\\moonhub\\auth.json"),
  )
  assert_eq(
    resolve_credential_paths(
      true,
      lookup_env({ "XDG_CONFIG_HOME": "//server/share/config/" }),
    ),
    (
      "\\\\server\\share\\config\\moonhub", "\\\\server\\share\\config\\moonhub\\auth.json",
    ),
  )
  assert_eq(
    resolve_credential_paths(
      true,
      lookup_env({ "APPDATA": "\\\\server\\share\\" }),
    ),
    ("\\\\server\\share\\moonhub", "\\\\server\\share\\moonhub\\auth.json"),
  )
  for
    env in [
      ({} : Map[String, String]),
      {
        "XDG_CONFIG_HOME": "relative",
        "APPDATA": "C:\\Users\\alice\\AppData\\Roaming",
      },
      { "APPDATA": "C:relative", "USERPROFILE": "C:\\Users\\alice" },
      { "USERPROFILE": "C:" },
      { "HOME": "/Users/alice" },
      { "HOME": "\\Users\\alice" },
      { "XDG_CONFIG_HOME": "1:\\config" },
      { "XDG_CONFIG_HOME": "\\\\" },
      { "XDG_CONFIG_HOME": "\\\\server" },
      { "XDG_CONFIG_HOME": "\\\\server\\" },
      { "XDG_CONFIG_HOME": "\\\\.\\pipe" },
      { "XDG_CONFIG_HOME": "\\\\?\\C:\\Users\\alice" },
      { "XDG_CONFIG_HOME": "\\/server/share" },
    ] {
    try resolve_credential_paths(true, lookup_env(env)) catch {
      Invalid(message) =>
        assert_eq(
          message, "XDG_CONFIG_HOME, APPDATA, USERPROFILE or HOME must name an absolute directory",
        )
      err => raise err
    } noraise {
      _ => fail("accepted invalid Windows credential path")
    }
  }
}
