///|
test "run fields distinguish absent, empty, invalid and precise values" {
  for
    raw in [
      (
        #|{"branch":"main","workflow":"build"}
      ),
      (
        #|{"branch":"main","workflow":"build","inputs":{},"jobs":[]}
      ),
      (
        #|{"branch":"main","workflow":"build","inputs":{"flag":true,"decimal":0.1234567890123456789,"count":9007199254740993,"text":"x"},"jobs":["build"],"runner_group":"linux"}
      ),
    ] {
    assert_eq(
      ToJson::to_json(
        @dispatch.CreateRunRequest::decode(
          @json.parse(raw, preserve_number_repr=true),
        ),
      ).stringify(),
      raw,
    )
  }
  for field in ["inputs", "jobs", "runner_group", "extra"] {
    let fields : Map[String, Json] = { "branch": "main", "workflow": "build" }
    fields[field] = Json::null()
    assert_true(
      (Some(@dispatch.CreateRunRequest::decode(Json(fields))) catch {
        _ => None
      })
      is None,
    )
  }
  for
    value in [
      Json::null(),
      Json::array([]),
      Json::empty_object(),
      Json::number(1.0 / 0.0),
    ] {
    assert_true(
      (Some(@dispatch.DispatchInputs::decode({ "key": value })) catch {
        _ => None
      })
      is None,
    )
  }
}

///|
test "dispatch limits and defensive copies" {
  let fields : Map[String, Json] = Map([])
  for i in 0..<25 {
    fields[i.to_string()] = Json(true)
  }
  let inputs = @dispatch.DispatchInputs::decode(Json(fields))
  fields["extra"] = Json(false)
  inputs.to_map()["other"] = Json(false)
  assert_eq(inputs.to_map().length(), 25)
  assert_true(
    (Some(@dispatch.DispatchInputs::decode(Json(fields))) catch { _ => None })
    is None,
  )
  let jobs = Array::make(16, Json("build"))
  let selected = @dispatch.SelectedJobs::decode(Json(jobs))
  selected.to_array()[0] = "other"
  assert_eq(selected.to_array()[0], "build")
  jobs.push(Json("extra"))
  assert_true(
    (Some(@dispatch.SelectedJobs::decode(Json(jobs))) catch { _ => None })
    is None,
  )
  assert_true(
    (Some(@dispatch.SelectedJobs::decode([false])) catch { _ => None }) is None,
  )
  let text = "界".repeat(21842) + "x"
  ignore(@dispatch.DispatchInputs::decode({ "x": text }))
  assert_true(
    (Some(@dispatch.DispatchInputs::decode({ "x": text + "x" })) catch {
      _ => None
    })
    is None,
  )
}
