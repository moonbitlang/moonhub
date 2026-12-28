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
test "only credential writers accept inherited permissions" {
  let flag = "--accept-inherited-permissions"
  for
    argv in [
      ["auth", "status"],
      ["auth", "logout"],
      ["auth", "setup"],
      ["api", "GET", "/user"],
    ] {
    assert_true(command().parse_outcome(argv=[..argv, flag]) is Failed(_))
  }
  for
    argv in [
      ["auth", "login"],
      [
        "auth", "token", "create", "-R", "owner/demo", "--name", "review", "--permission",
        "read", "--minutes", "60", "--output", "review.token",
      ],
    ] {
    let mut options = command().parse(argv=[..argv, flag])
    while options.subcommand is Some((_, child)) {
      options = child
    }
    require_inherited_permissions(options)
  }
}
