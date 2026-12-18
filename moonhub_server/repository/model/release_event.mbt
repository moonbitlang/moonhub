///|
#derive(ToJson, FromJson)
pub(all) struct PublishedRelease {
  tag_name : String
  target_commitish : String
  draft : Bool
  prerelease : Bool
}

///|
#derive(ToJson, FromJson)
pub(all) struct ReleasePublication {
  action : String
  release : PublishedRelease
}
