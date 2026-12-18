///|
priv struct PullEdit {
  title : String
  body : String
}

///|
priv struct ReleaseQuery {
  repository : @domain.RepoId
  tag_name : String?
}

///|
fn ReleaseQuery::decode(variables : Map[String, Json]) -> ReleaseQuery raise {
  {
    repository: {
      owner: @common.field(variables, "owner"),
      name: @common.field(variables, "name"),
    },
    tag_name: match variables.get("tagName") {
      Some(String(tag)) => Some(tag)
      _ => None
    },
  }
}

///|
priv struct ReleaseCreate {
  tag_name : String
  target_commitish : String
  name : String
  body : String
  draft : Bool
  prerelease : Bool
  make_latest : Bool
}

///|
// GitHub clients use string flags. Only the exact string "false" opts out
// on creation, while editing requires the exact string "true" to opt in.
fn ReleaseCreate::decode(body : Map[String, Json]) -> ReleaseCreate raise {
  let tag_name = @common.field(body, "tag_name")
  {
    tag_name,
    target_commitish: @common.field(body, "target_commitish", fallback="HEAD"),
    name: @common.field(body, "name", fallback=tag_name),
    body: @common.field(body, "body", fallback=""),
    draft: @common.bool_field(body, "draft", false),
    prerelease: @common.bool_field(body, "prerelease", false),
    make_latest: body.get("make_latest") != Some(Json::string("false")),
  }
}

///|
priv struct ReleaseEdit {
  name : String?
  body : String?
  target_commitish : String?
  draft : Bool?
  prerelease : Bool?
  make_latest : Bool
}

///|
// The route checks immutable tag_name against the stored release first.
fn ReleaseEdit::decode(body : Map[String, Json]) -> ReleaseEdit raise {
  let string_value : (String) -> String? raise = key => {
    match body.get(key) {
      None => None
      Some(String(s)) => Some(s)
      _ => raise @domain.BadRequest(message="string required")
    }
  }
  let bool_value : (String) -> Bool? raise = key => {
    match body.get(key) {
      None => None
      Some(True) => Some(true)
      Some(False) => Some(false)
      _ => raise @domain.BadRequest(message="boolean required")
    }
  }
  {
    name: string_value("name"),
    body: string_value("body"),
    target_commitish: string_value("target_commitish"),
    draft: bool_value("draft"),
    prerelease: bool_value("prerelease"),
    make_latest: body.get("make_latest") == Some(Json::string("true")),
  }
}
