///|
#derive(ToJson, FromJson, Eq)
pub(all) struct PullRefs {
  head : String
  merge : String
  target : String
  tree : String
}

///|
pub extend PullRefs with ToJson::{to_json}

///|
pub extend PullRefs with @json.FromJson::{from_json}
