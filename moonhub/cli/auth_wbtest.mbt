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
