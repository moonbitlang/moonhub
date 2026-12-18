///|
#derive(ToJson, FromJson)
pub(all) struct DiffAnchor {
  commit_sha : String
  base_sha : String
  head_sha : String
  old_path : String
  new_path : String
  side : String
  start_line : Int64
  end_line : Int64
  context : String
}

///|
pub extend DiffAnchor with ToJson::{to_json}

///|
pub extend DiffAnchor with @json.FromJson::{from_json}
