///|
test "mirror host confirmation stays bound to one fingerprint, challenge and version" {
  let expected = "SHA256:expected"
  let scan : Json = {
    "version": "1",
    "host_check": { "challenge": "once", "fingerprints": [expected] },
  }
  assert_true(
    mirror_confirmation(scan, "1", expected)
    is { "version": String("1"), "challenge": String("once"), .. },
  )
  for
    invalid in [
      scan,
      { "version": "2", "host_check": null },
      {
        "version": "2",
        "host_check": { "challenge": "", "fingerprints": [expected] },
      },
    ] {
    try mirror_confirmation(invalid, "2", expected) catch {
      InvalidResponse => ()
      err => raise err
    } noraise {
      _ => fail("accepted a stale or incomplete host scan")
    }
  }
}
