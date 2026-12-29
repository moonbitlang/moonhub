///|
fn lookup_env(vars : Map[String, String]) -> (String) -> String? {
  name => vars.get(name)
}

///|
test "credential root environment precedence on Unix and Windows" {
  assert_eq(
    select_credential_root(
      false,
      lookup_env({ "XDG_CONFIG_HOME": "/etc/xdg/", "HOME": "/home/alice" }),
    ),
    ("/etc/xdg/", false),
  )
  assert_eq(
    select_credential_root(
      false,
      lookup_env({ "XDG_CONFIG_HOME": "", "HOME": "/home/alice/" }),
    ),
    ("/home/alice/", true),
  )
  for
    env in [
      ({} : Map[String, String]),
      { "HOME": "" },
      { "APPDATA": "/ignored/on/unix", "USERPROFILE": "/ignored/on/unix" },
    ] {
    try select_credential_root(false, lookup_env(env)) catch {
      Invalid(message) =>
        assert_eq(
          message, "HOME or XDG_CONFIG_HOME must name an absolute directory",
        )
      err => raise err
    } noraise {
      _ => fail("accepted missing Unix credential env")
    }
  }

  assert_eq(
    select_credential_root(
      true,
      lookup_env({
        "XDG_CONFIG_HOME": "C:/Users/alice/.config/",
        "APPDATA": "C:\\Users\\alice\\AppData\\Roaming",
      }),
    ),
    ("C:/Users/alice/.config/", false),
  )
  assert_eq(
    select_credential_root(
      true,
      lookup_env({
        "XDG_CONFIG_HOME": "",
        "APPDATA": "C:\\Users\\alice\\AppData\\Roaming\\",
        "USERPROFILE": "C:\\Users\\alice",
      }),
    ),
    ("C:\\Users\\alice\\AppData\\Roaming\\", false),
  )
  assert_eq(
    select_credential_root(
      true,
      lookup_env({
        "APPDATA": "",
        "USERPROFILE": "C:\\Users\\alice",
        "HOME": "D:\\home\\alice",
      }),
    ),
    ("C:\\Users\\alice", true),
  )
  assert_eq(
    select_credential_root(true, lookup_env({ "HOME": "D:/Users/alice/" })),
    ("D:/Users/alice/", true),
  )
  try select_credential_root(true, lookup_env({})) catch {
    Invalid(message) =>
      assert_eq(
        message, "XDG_CONFIG_HOME, APPDATA, USERPROFILE or HOME must name an absolute directory",
      )
    err => raise err
  } noraise {
    _ => fail("accepted missing Windows credential env")
  }
}

///|
test "credential paths resolve and validate via core/path on active platform" {
  if @async.platform is Windows {
    assert_eq(
      resolve_credential_paths(
        lookup_env({
          "XDG_CONFIG_HOME": "C:/Users/alice/.config/",
          "APPDATA": "C:\\Users\\alice\\AppData\\Roaming",
        }),
      ),
      (
        @path.Path("C:\\Users\\alice\\.config\\moonhub"),
        @path.Path("C:\\Users\\alice\\.config\\moonhub\\auth.json"),
      ),
    )
    assert_eq(
      resolve_credential_paths(
        lookup_env({
          "XDG_CONFIG_HOME": "",
          "APPDATA": "C:\\Users\\alice\\AppData\\Roaming\\",
          "USERPROFILE": "C:\\Users\\alice",
        }),
      ),
      (
        @path.Path("C:\\Users\\alice\\AppData\\Roaming\\moonhub"),
        @path.Path("C:\\Users\\alice\\AppData\\Roaming\\moonhub\\auth.json"),
      ),
    )
    assert_eq(
      resolve_credential_paths(
        lookup_env({
          "APPDATA": "",
          "USERPROFILE": "C:\\Users\\alice",
          "HOME": "D:\\home\\alice",
        }),
      ),
      (
        @path.Path("C:\\Users\\alice\\.config\\moonhub"),
        @path.Path("C:\\Users\\alice\\.config\\moonhub\\auth.json"),
      ),
    )
    assert_eq(
      resolve_credential_paths(lookup_env({ "HOME": "D:/Users/alice/" })),
      (
        @path.Path("D:\\Users\\alice\\.config\\moonhub"),
        @path.Path("D:\\Users\\alice\\.config\\moonhub\\auth.json"),
      ),
    )
    assert_eq(
      resolve_credential_paths(lookup_env({ "XDG_CONFIG_HOME": "C:\\" })),
      (@path.Path("C:\\moonhub"), @path.Path("C:\\moonhub\\auth.json")),
    )
    assert_eq(
      resolve_credential_paths(lookup_env({ "USERPROFILE": "C:/" })),
      (
        @path.Path("C:\\.config\\moonhub"),
        @path.Path("C:\\.config\\moonhub\\auth.json"),
      ),
    )
    assert_eq(
      resolve_credential_paths(
        lookup_env({ "XDG_CONFIG_HOME": "//server/share/config/" }),
      ),
      (
        @path.Path("\\\\server\\share\\config\\moonhub"),
        @path.Path("\\\\server\\share\\config\\moonhub\\auth.json"),
      ),
    )
    assert_eq(
      resolve_credential_paths(lookup_env({ "APPDATA": "\\\\server\\share\\" })),
      (
        @path.Path("\\\\server\\share\\moonhub"),
        @path.Path("\\\\server\\share\\moonhub\\auth.json"),
      ),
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
        { "XDG_CONFIG_HOME": "\\config" },
        { "XDG_CONFIG_HOME": "/config" },
        { "XDG_CONFIG_HOME": "1:\\config" },
        { "XDG_CONFIG_HOME": "\\\\" },
        { "XDG_CONFIG_HOME": "\\\\server" },
        { "XDG_CONFIG_HOME": "\\\\server\\" },
        { "XDG_CONFIG_HOME": "\\\\.\\pipe" },
        { "XDG_CONFIG_HOME": "\\\\?\\C:\\Users\\alice" },
      ] {
      try resolve_credential_paths(lookup_env(env)) catch {
        Invalid(message) =>
          assert_eq(
            message, "XDG_CONFIG_HOME, APPDATA, USERPROFILE or HOME must name an absolute directory",
          )
        err => raise err
      } noraise {
        _ => fail("accepted invalid Windows credential path")
      }
    }
  } else {
    assert_eq(
      resolve_credential_paths(
        lookup_env({ "XDG_CONFIG_HOME": "/etc/xdg/", "HOME": "/home/alice" }),
      ),
      (@path.Path("/etc/xdg/moonhub"), @path.Path("/etc/xdg/moonhub/auth.json")),
    )
    assert_eq(
      resolve_credential_paths(
        lookup_env({ "XDG_CONFIG_HOME": "", "HOME": "/home/alice/" }),
      ),
      (
        @path.Path("/home/alice/.config/moonhub"),
        @path.Path("/home/alice/.config/moonhub/auth.json"),
      ),
    )
    assert_eq(
      resolve_credential_paths(lookup_env({ "XDG_CONFIG_HOME": "/" })),
      (@path.Path("/moonhub"), @path.Path("/moonhub/auth.json")),
    )
    assert_eq(
      resolve_credential_paths(lookup_env({ "HOME": "/" })),
      (@path.Path("/.config/moonhub"), @path.Path("/.config/moonhub/auth.json")),
    )
    assert_eq(
      resolve_credential_paths(
        lookup_env({ "XDG_CONFIG_HOME": "/home/alice/link/../settings" }),
      ),
      (
        @path.Path("/home/alice/link/../settings/moonhub"),
        @path.Path("/home/alice/link/../settings/moonhub/auth.json"),
      ),
    )
    assert_eq(
      resolve_credential_paths(lookup_env({ "HOME": "/home/alice/link/.." })),
      (
        @path.Path("/home/alice/link/../.config/moonhub"),
        @path.Path("/home/alice/link/../.config/moonhub/auth.json"),
      ),
    )
    for
      env in [
        ({} : Map[String, String]),
        { "HOME": "" },
        { "XDG_CONFIG_HOME": "relative/config", "HOME": "/home/alice" },
        { "HOME": "relative/home" },
        { "XDG_CONFIG_HOME": "C:\\Users\\alice\\config" },
      ] {
      try resolve_credential_paths(lookup_env(env)) catch {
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
}
