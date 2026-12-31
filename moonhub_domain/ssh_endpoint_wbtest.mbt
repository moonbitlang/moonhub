///|
test "SSH endpoint parser and clone preview share canonical validation" {
  assert_eq(preview_ssh_clone_url("", "22"), "Not configured")
  assert_eq(
    preview_ssh_clone_url(" Git.Example.COM ", " 2222 "),
    "ssh://git@git.example.com:2222/team/repository.git",
  )
  assert_eq(
    preview_ssh_clone_url("127.0.0.1", "22"),
    "ssh://git@127.0.0.1:22/team/repository.git",
  )
  assert_eq(
    preview_ssh_clone_url("2001:0db8::1", "2222"),
    "ssh://git@[2001:db8::1]:2222/team/repository.git",
  )
  assert_eq(
    preview_ssh_clone_url("[::1]", "22"),
    "ssh://git@[::1]:22/team/repository.git",
  )
  assert_eq(
    preview_ssh_clone_url("::ffff:192.0.2.128", "22"),
    "ssh://git@[::ffff:192.0.2.128]:22/team/repository.git",
  )
  for
    pair in [
      ("0.0.0.0", "22"),
      ("::", "22"),
      ("[::]", "22"),
      ("256.256.256.256", "22"),
      ("01.2.3.4", "22"),
      ("foo!bar", "22"),
      ("fe80::1%en0", "22"),
      ("git.example.com", "0"),
      ("git.example.com", "65536"),
      ("git.example.com", "abc"),
      ("bad host", "22"),
    ] {
    assert_eq(
      preview_ssh_clone_url(pair.0, pair.1),
      "Invalid SSH endpoint",
      msg="\{pair.0}:\{pair.1}",
    )
  }
}
