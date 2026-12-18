///|
#derive(ToJson, FromJson)
pub(all) struct ReleaseAsset {
  id : ResourceId
  release_id : ResourceId
  name : String
  label : String
  size : Count
  media_type : String
  digest : String
  created_at : String
}

///|
#derive(ToJson, FromJson)
pub(all) struct Release {
  id : ResourceId
  tag : String
  commit_sha : CommitId
  title : String
  body : String
  draft : Bool
  prerelease : Bool
  revision : Version
  author : String
  created_at : String
  published_at : Nullable[String]
  web_url : String
  assets : Array[ReleaseAsset]
}
