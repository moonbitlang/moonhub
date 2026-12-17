///|
test "mirror host confirmation stays bound to one fingerprint, challenge and version" {
  let expected = "SHA256:expected"
  let scan : Json = {
    "id": "1",
    "url": "url",
    "branch": null,
    "active": true,
    "force_push": false,
    "prune": false,
    "public_key": "key",
    "fingerprints": [],
    "status": "ready",
    "attempts": "0",
    "error": "",
    "last_success_at": null,
    "next_attempt_at": "",
    "private_key": "hidden",
    "version": "1",
    "host_check": { "challenge": "once", "fingerprints": [expected] },
  }
  let mirror : @v1.Mirror = decode_response(scan)
  assert_eq(OutputPolicy::PublicKey(mirror).prepare(), { "public_key": "key" })
  assert_true(
    mirror_confirmation(mirror, "1", expected)
    is { "version": String("1"), "challenge": String("once"), .. },
  )
  let no_scan : @v1.Mirror = { ..mirror, host_check: @v1.Nullable(None), }
  let no_challenge : @v1.Mirror = {
    ..mirror,
    host_check: @v1.Nullable(Some({ challenge: "", fingerprints: [expected], })),
  }
  for (invalid, version) in [(mirror, "2"), (no_scan, "1"), (no_challenge, "1")] {
    try mirror_confirmation(invalid, version, expected) catch {
      InvalidResponse => ()
      err => raise err
    } noraise {
      _ => fail("accepted a stale or incomplete host scan")
    }
  }
}
