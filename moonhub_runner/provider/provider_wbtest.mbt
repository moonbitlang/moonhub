///|
test "VM execution modes require an explicit platform" {
  try
    ignore(
      ExecutionMode::from_flags(
        linux_vm=false,
        windows_vm=false,
        macos_vm=false,
      ),
    )
  catch {
    InvalidConfiguration(_) => ()
    err => raise err
  } noraise {
    _ => fail("accepted an empty execution mode")
  }
}
