///|
test "RFC 0004 examples validate and evaluate to fail, pass, and incomplete" {
  let office_fail =
    #|{
    #|  "version": 1,
    #|  "suite": "office.export",
    #|  "profile": "linux-x64.fixtures-v3.fonts-v2",
    #|  "candidate_sha": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
    #|  "baseline_sha": "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
    #|  "checks": [
    #|    {
    #|      "id": "formula.editable",
    #|      "kind": "assertion",
    #|      "actual": true,
    #|      "expected": true
    #|    },
    #|    {
    #|      "id": "page3.changed-pixels",
    #|      "kind": "metric",
    #|      "unit": "pixels",
    #|      "value": 124,
    #|      "baseline": 80,
    #|      "basis": "delta",
    #|      "op": "lte",
    #|      "target": 20,
    #|      "evidence": [
    #|        { "artifact_id": "731", "label": "第 3 页基线、候选与差异图" }
    #|      ]
    #|    }
    #|  ]
    #|}
  let doc = @acceptance.parse_and_validate_acceptance_report_json(office_fail)
  let (summary, results) = @acceptance.evaluate_acceptance_report(doc)
  assert_eq(summary, "fail")
  assert_eq(results[0].status, "pass")
  assert_eq(results[1].status, "fail")
  assert_eq(results[1].measured, Some(44.0))
  assert_eq(doc.artifact_ids(), [731L])

  // Change candidate value 124 -> 100 => delta is exactly 20 <= 20 => pass!
  let office_pass = office_fail.replace(old="124", new="100")
  let pass_doc = @acceptance.parse_and_validate_acceptance_report_json(
    office_pass,
  )
  let (pass_summary, pass_results) = @acceptance.evaluate_acceptance_report(
    pass_doc,
  )
  assert_eq(pass_summary, "pass")
  assert_eq(pass_results[1].status, "pass")
  assert_eq(pass_results[1].measured, Some(20.0))

  // Proof example: unavailable check yields incomplete.
  let proof_incomplete =
    #|{
    #|  "version": 1,
    #|  "suite": "proof.core",
    #|  "profile": "linux-x64.prover-v2",
    #|  "candidate_sha": "cccccccccccccccccccccccccccccccccccccccc",
    #|  "checks": [
    #|    {
    #|      "id": "unproved",
    #|      "kind": "metric",
    #|      "unit": "count",
    #|      "value": 0,
    #|      "basis": "value",
    #|      "op": "eq",
    #|      "target": 0
    #|    },
    #|    {
    #|      "id": "axiom.audit",
    #|      "kind": "unavailable",
    #|      "reason": "依赖分析超时，未生成公理清单"
    #|    }
    #|  ]
    #|}
  let proof_doc = @acceptance.parse_and_validate_acceptance_report_json(
    proof_incomplete,
  )
  let (proof_summary, proof_results) = @acceptance.evaluate_acceptance_report(
    proof_doc,
  )
  assert_eq(proof_summary, "incomplete")
  assert_eq(proof_results[0].status, "pass")
  assert_eq(proof_results[1].status, "unavailable")

  // Fail + unavailable => still fail!
  let fail_and_unavailable = proof_incomplete.replace(
    old="\"value\": 0",
    new="\"value\": 1",
  )
  let (mixed_summary, _) = @acceptance.evaluate_acceptance_report(
    @acceptance.parse_and_validate_acceptance_report_json(fail_and_unavailable),
  )
  assert_eq(mixed_summary, "fail")
}

///|
fn assert_invalid_acceptance(raw : String) -> Unit raise {
  try ignore(@acceptance.parse_and_validate_acceptance_report_json(raw)) catch {
    @acceptance.InvalidAcceptanceReport(_) => ()
    @acceptance.AcceptanceReportTooLarge(_) =>
      fail("expected InvalidAcceptanceReport")
  } noraise {
    _ => fail("expected rejection for: " + raw)
  }
}

///|
test "RFC 0004 rejects counterexamples, duplicate keys, unknown fields, and bad numbers" {
  let sha = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
  // Unknown version
  assert_invalid_acceptance(
    "{\"version\":2,\"suite\":\"s\",\"profile\":\"p\",\"candidate_sha\":\"\{sha}\",\"checks\":[{\"id\":\"a\",\"kind\":\"assertion\",\"actual\":true,\"expected\":true}]}",
  )
  // Float version 1.0
  assert_invalid_acceptance(
    "{\"version\":1.0,\"suite\":\"s\",\"profile\":\"p\",\"candidate_sha\":\"\{sha}\",\"checks\":[{\"id\":\"a\",\"kind\":\"assertion\",\"actual\":true,\"expected\":true}]}",
  )
  // Unknown top-level field
  assert_invalid_acceptance(
    "{\"version\":1,\"extra\":1,\"suite\":\"s\",\"profile\":\"p\",\"candidate_sha\":\"\{sha}\",\"checks\":[{\"id\":\"a\",\"kind\":\"assertion\",\"actual\":true,\"expected\":true}]}",
  )
  // Duplicate JSON key
  assert_invalid_acceptance(
    "{\"version\":1,\"suite\":\"s\",\"suite\":\"s\",\"profile\":\"p\",\"candidate_sha\":\"\{sha}\",\"checks\":[{\"id\":\"a\",\"kind\":\"assertion\",\"actual\":true,\"expected\":true}]}",
  )
  // Empty checks
  assert_invalid_acceptance(
    "{\"version\":1,\"suite\":\"s\",\"profile\":\"p\",\"candidate_sha\":\"\{sha}\",\"checks\":[]}",
  )
  // Duplicate check id
  assert_invalid_acceptance(
    "{\"version\":1,\"suite\":\"s\",\"profile\":\"p\",\"candidate_sha\":\"\{sha}\",\"checks\":[{\"id\":\"dup\",\"kind\":\"assertion\",\"actual\":true,\"expected\":true},{\"id\":\"dup\",\"kind\":\"assertion\",\"actual\":true,\"expected\":true}]}",
  )
  // Delta without baseline
  assert_invalid_acceptance(
    "{\"version\":1,\"suite\":\"s\",\"profile\":\"p\",\"candidate_sha\":\"\{sha}\",\"checks\":[{\"id\":\"m\",\"kind\":\"metric\",\"unit\":\"ms\",\"value\":10,\"basis\":\"delta\",\"op\":\"lte\",\"target\":5}]}",
  )
  // Baseline without baseline_sha
  assert_invalid_acceptance(
    "{\"version\":1,\"suite\":\"s\",\"profile\":\"p\",\"candidate_sha\":\"\{sha}\",\"checks\":[{\"id\":\"m\",\"kind\":\"metric\",\"unit\":\"ms\",\"value\":10,\"baseline\":5,\"basis\":\"delta\",\"op\":\"lte\",\"target\":5}]}",
  )
  // Non-integer eq
  assert_invalid_acceptance(
    "{\"version\":1,\"suite\":\"s\",\"profile\":\"p\",\"candidate_sha\":\"\{sha}\",\"checks\":[{\"id\":\"m\",\"kind\":\"metric\",\"unit\":\"ms\",\"value\":1.5,\"basis\":\"value\",\"op\":\"eq\",\"target\":1.5}]}",
  )
  // Number out of bounds (< 1e-12 or > 1e15)
  assert_invalid_acceptance(
    "{\"version\":1,\"suite\":\"s\",\"profile\":\"p\",\"candidate_sha\":\"\{sha}\",\"checks\":[{\"id\":\"m\",\"kind\":\"metric\",\"unit\":\"ms\",\"value\":1e-15,\"basis\":\"value\",\"op\":\"lte\",\"target\":1}]}",
  )
  assert_invalid_acceptance(
    "{\"version\":1,\"suite\":\"s\",\"profile\":\"p\",\"candidate_sha\":\"\{sha}\",\"checks\":[{\"id\":\"m\",\"kind\":\"metric\",\"unit\":\"ms\",\"value\":1e16,\"basis\":\"value\",\"op\":\"lte\",\"target\":1}]}",
  )
  // Invalid artifact_id (leading zero / URL)
  assert_invalid_acceptance(
    "{\"version\":1,\"suite\":\"s\",\"profile\":\"p\",\"candidate_sha\":\"\{sha}\",\"checks\":[{\"id\":\"a\",\"kind\":\"assertion\",\"actual\":true,\"expected\":true,\"evidence\":[{\"artifact_id\":\"012\",\"label\":\"bad\"}]}]}",
  )
  assert_invalid_acceptance(
    "{\"version\":1,\"suite\":\"s\",\"profile\":\"p\",\"candidate_sha\":\"\{sha}\",\"checks\":[{\"id\":\"a\",\"kind\":\"assertion\",\"actual\":true,\"expected\":true,\"evidence\":[{\"artifact_id\":\"https://evil.example\",\"label\":\"bad\"}]}]}",
  )
  // > 4 evidence items
  let five_ev = "[{\"artifact_id\":\"1\",\"label\":\"a\"},{\"artifact_id\":\"2\",\"label\":\"b\"},{\"artifact_id\":\"3\",\"label\":\"c\"},{\"artifact_id\":\"4\",\"label\":\"d\"},{\"artifact_id\":\"5\",\"label\":\"e\"}]"
  assert_invalid_acceptance(
    "{\"version\":1,\"suite\":\"s\",\"profile\":\"p\",\"candidate_sha\":\"\{sha}\",\"checks\":[{\"id\":\"a\",\"kind\":\"assertion\",\"actual\":true,\"expected\":true,\"evidence\":\{five_ev}}]}",
  )
  // Oversized > 256 KiB -> AcceptanceReportTooLarge
  let pad = "a".repeat(262200)
  try
    ignore(
      @acceptance.parse_and_validate_acceptance_report_json(
        "{\"version\":1,\"x\":\"\{pad}\"}",
      ),
    )
  catch {
    @acceptance.AcceptanceReportTooLarge(_) => ()
    @acceptance.InvalidAcceptanceReport(_) =>
      fail("expected AcceptanceReportTooLarge")
  } noraise {
    _ => fail("expected oversized rejection")
  }
}
