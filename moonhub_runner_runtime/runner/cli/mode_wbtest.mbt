///|
test "all combinations of runner execution mode flags" {
  let flags = ["--unsafe-local", "--linux-vm", "--windows-vm", "--macos-vm"]
  for mask in 0..<16 {
    let argv = []
    for i, flag in flags {
      if (mask & (1 << i)) != 0 {
        argv.push(flag)
      }
    }
    let selected = Ok(execution_mode(command().parse(argv=argv[:]))) catch {
      e => Err(e)
    }
    match mask {
      0 if @platform.macos() => assert_true(selected is Ok(MacOSLocalVM))
      0 => assert_true(selected is Err(@runner.InvalidConfiguration(_)))
      1 => assert_true(selected is Ok(UnsafeLocal))
      2 => assert_true(selected is Ok(LinuxVM))
      4 => assert_true(selected is Ok(WindowsVM))
      8 => assert_true(selected is Ok(MacOSVM))
      _ => assert_true(selected is Err(@runner.InvalidConfiguration(_)))
    }
  }
}

///|
test "local action paths require an explicit unsafe local execution" {
  for mode in ["--linux-vm", "--windows-vm", "--macos-vm"] {
    assert_true(
      command().parse_outcome(argv=[mode, "--local-actions", "/tmp/actions"])
      is Failed(_),
    )
  }
  assert_true(
    command().parse_outcome(argv=[
      "--unsafe-local", "--local-actions", "/tmp/actions",
    ])
    is Parsed(_),
  )
}
