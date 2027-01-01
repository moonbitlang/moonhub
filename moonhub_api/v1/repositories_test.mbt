///|
test "v1 create accepts optional lowercase visibility" {
  for value in ["public", "private"] {
    let json : Json = { "owner": "org", "name": "demo", "visibility": value }
    let request : @v1.CreateRepositoryRequest = @json.from_json(json)
    assert_true(ToJson::to_json(request) == json)
  }
  for
    invalid in (
      [
        { "owner": "org", "name": "demo", "visibility": null },
        { "owner": "org", "name": "demo", "visibility": "Public" },
        { "owner": "org", "visibility": "public" },
        { "name": "demo", "visibility": "private" },
      ] : Array[Json]) {
    let decoded : @v1.CreateRepositoryRequest? = Some(@json.from_json(invalid)) catch {
      _ => None
    }
    assert_true(decoded is None)
  }
}

///|
test "v1 visibility update requires lowercase public or private" {
  for value in ["public", "private"] {
    let json : Json = { "visibility": value }
    let request : @v1.SetRepositoryVisibilityRequest = @v1.decode_request(json)
    assert_eq(ToJson::to_json(request), json)
  }
  for
    invalid in (
      [
        {},
        { "visibility": null },
        { "visibility": "Public" },
        { "visibility": "internal" },
        { "visibility": true },
        { "visibility": "public", "extra": true },
      ] : Array[Json]) {
    try {
      let _ : @v1.SetRepositoryVisibilityRequest = @v1.decode_request(invalid)
      fail("accepted invalid visibility: " + invalid.stringify())
    } catch {
      _ => ()
    }
  }
}

///|
test "v1 repository responses require all seven keys including nullable values" {
  let fixture : Json = {
    "owner": "org",
    "name": "demo",
    "full_name": "org/demo",
    "visibility": "private",
    "state": "pending",
    "default_branch": null,
    "clone_url": null,
  }
  guard fixture is Object(fields) else { fail("expected object") }
  for state in ["pending", "running", "ready", "failed", "transferring"] {
    fields["state"] = Json::string(state)
    let response : @v1.RepositoryResponse = @json.from_json(fixture)
    assert_true(ToJson::to_json(response) == fixture)
  }
  for key in fields.keys() {
    let copy = fields.copy()
    copy.remove(key)
    let missing : @v1.RepositoryResponse? = Some(
      @json.from_json(Json::object(copy)),
    ) catch {
      _ => None
    }
    assert_true(missing is None)
    copy[key] = if key == "state" || key == "visibility" {
      Json::string("unknown")
    } else {
      Json::number(1)
    }
    let invalid : @v1.RepositoryResponse? = Some(
      @json.from_json(Json::object(copy)),
    ) catch {
      _ => None
    }
    assert_true(invalid is None)
  }
  let with_https : Json = {
    "owner": "org",
    "name": "demo",
    "full_name": "org/demo",
    "visibility": "private",
    "state": "ready",
    "default_branch": "main",
    "clone_url": null,
    "https_clone_url": "https://git.example/org/demo.git",
  }
  let decoded : @v1.RepositoryResponse = @json.from_json(with_https)
  assert_eq(decoded.https_clone_url, Some("https://git.example/org/demo.git"))
  assert_true(ToJson::to_json(decoded) == with_https)
}
