///|
test "runner and v1 job environments share the same JSON contract" {
  let definition : @environment.Definition = {
    name: "linux",
    selector: "debian-12",
    architecture: "x64",
    image: "debian@sha256:" + "0".repeat(64),
    labels: ["linux", "x64"],
  }
  let shared : @v1.JobEnvironment = definition
  let runner : @environment.Definition = shared
  assert_eq(shared.effective_labels(), ["debian-12", "x64", "linux"])
  assert_true(runner.matches_system("ID=debian\nVERSION_ID=12", "amd64"))
  let wire = ToJson::to_json(definition)
  let api : @v1.JobEnvironment = @json.from_json(wire)
  assert_eq(ToJson::to_json(api), wire)
  let restored : @environment.Definition = @json.from_json(ToJson::to_json(api))
  assert_true(restored == definition)
}
