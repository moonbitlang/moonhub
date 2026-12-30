///|
#derive(ToJson, FromJson)
pub(all) struct DiffFile {
  id : String
  status : String
  old_path : String
  new_path : String
  old_mode : String
  new_mode : String
  old_blob : String
  new_blob : String
  path_error : String?
  additions : Int32?
  deletions : Int32?
  stats_status : String?
}

///|
pub extend DiffFile with ToJson::{to_json}

///|
pub extend DiffFile with @json.FromJson::{from_json}

///|
/// Raw Git counts for the entire comparison, independent of pagination.
#derive(ToJson, FromJson, Eq)
pub(all) struct DiffSummary {
  total_files : Int32
  additions : Int64?
  deletions : Int64?
  binary_files : Int32
}

///|
pub extend DiffSummary with ToJson::{to_json}

///|
pub extend DiffSummary with @json.FromJson::{from_json}

///|
#derive(ToJson, FromJson)
pub(all) struct DiffManifest {
  protocol : String
  engine : String
  comparison_id : String
  base_sha : String
  head_sha : String
  page : Int32
  has_more : Bool
  total_files : Int32?
  summary : DiffSummary?
  files : Array[DiffFile]
}

///|
pub extend DiffManifest with ToJson::{to_json}

///|
pub extend DiffManifest with @json.FromJson::{from_json}

///|
pub(all) struct FileDiff {
  protocol : String
  engine : String
  comparison_id : String
  document_id : String
  file : DiffFile
  options : Options
  document : Document?
  error : String?
  retryable : Bool?
}

///|
// Derived optional fields accept omitted keys, but these two keys are always
// present on the wire with an explicit null for the unavailable value.
pub impl @json.FromJson for FileDiff with fn from_json(json, path) {
  guard json
    is {
      "protocol": String(protocol),
      "engine": String(engine),
      "comparison_id": String(comparison_id),
      "document_id": String(document_id),
      "file": file,
      "options": options,
      "document": document,
      "error": error,
      ..
    } else {
    raise path.error("invalid file diff")
  }
  {
    protocol,
    engine,
    comparison_id,
    document_id,
    file: @json.FromJson::from_json(file, path.add_key("file")),
    options: @json.FromJson::from_json(options, path.add_key("options")),
    document: if document is Null {
      None
    } else {
      Some(@json.FromJson::from_json(document, path.add_key("document")))
    },
    retryable: if json is { "retryable": value, .. } {
      Some(@json.FromJson::from_json(value, path.add_key("retryable")))
    } else {
      None
    },
    error: if error is Null {
      None
    } else {
      Some(@json.FromJson::from_json(error, path.add_key("error")))
    },
  }
}

///|
// Explicit null distinguishes unavailable source from a missing response field.
pub impl ToJson for FileDiff with fn to_json(self) {
  let fields : Map[String, Json] = {
    "protocol": self.protocol,
    "engine": self.engine,
    "comparison_id": self.comparison_id,
    "document_id": self.document_id,
    "file": self.file.to_json(),
    "options": self.options.to_json(),
    "document": self.document.map(doc => doc.to_json()).unwrap_or(Json::null()),
    "error": self.error.map(message => Json(message)).unwrap_or(Json::null()),
  }
  if self.retryable is Some(value) {
    fields["retryable"] = Json(value)
  }
  Json::object(fields)
}

///|
pub extend FileDiff with ToJson::{to_json}

///|
pub extend FileDiff with @json.FromJson::{from_json}
