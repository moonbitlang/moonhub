///|
#derive(ToJson, FromJson)
pub struct DiffFile {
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
pub struct DiffSummary {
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
pub struct DiffManifest {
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
#derive(FromJson)
pub struct FileDiff {
  protocol : String
  engine : String
  comparison_id : String
  document_id : String
  file : DiffFile
  options : @diff_protocol.Options
  document : @diff_protocol.Document?
  error : String?
}

///|
// Explicit null distinguishes unavailable source from a missing response field.
pub impl ToJson for FileDiff with fn to_json(self) {
  {
    "protocol": self.protocol,
    "engine": self.engine,
    "comparison_id": self.comparison_id,
    "document_id": self.document_id,
    "file": self.file.to_json(),
    "options": self.options.to_json(),
    "document": self.document.map(doc => doc.to_json()).unwrap_or(Json::null()),
    "error": self.error.map(message => Json(message)).unwrap_or(Json::null()),
  }
}

///|
pub extend FileDiff with ToJson::{to_json}

///|
pub extend FileDiff with @json.FromJson::{from_json}

///|
fn diff_identity(value : Json) -> String {
  @crypto.bytes_to_hex_string(@crypto.sha256(@utf8.encode(value.stringify())))
}

///|
pub fn diff_options(
  mode~ : String = "lexical",
  ignore_comments~ : String = "true",
  ignore_tests~ : String = "true",
  context_lines~ : Int32 = 3,
) -> @diff_protocol.Options raise {
  guard context_lines >= 0 &&
    context_lines <= @diff_protocol.line_limit &&
    ["lexical", "ast", "line"].contains(mode) &&
    ["true", "false"].contains(ignore_comments) &&
    ["true", "false"].contains(ignore_tests) else {
    raise @domain.BadRequest(message="invalid structured diff options")
  }
  @diff_protocol.Options::new(
    mode~,
    ignore_comments=ignore_comments == "true",
    ignore_tests=ignore_tests == "true",
    context_lines~,
  )
}

///|
async fn diff_blob(
  git_dir : String,
  blob : String,
  mode : String,
  object_mode : GitObjectMode,
) -> String? {
  if mode == "000000" {
    return None
  }
  guard mode != "160000" else { raise DiffFailure("submodule") }
  let source = diff_text(
    bounded_process(
      "git",
      git_args(git_dir, ["cat-file", "blob", blob], object_mode~),
      "",
      @diff_protocol.source_limit,
    ),
  )
  guard !source.contains("\u{0000}") else { raise DiffFailure("binary file") }
  Some(source)
}

///|
pub async fn DiffExecutor::file(
  self : DiffExecutor,
  git_dir : String,
  manifest : DiffManifest,
  file_id : String,
  options : @diff_protocol.Options,
  object_mode~ : GitObjectMode = RespectReplacements,
) -> FileDiff {
  guard manifest.comparison_id ==
    diff_comparison_id(
      git_dir,
      manifest.base_sha,
      manifest.head_sha,
      object_mode,
    ) else {
    raise @domain.BadRequest(
      message="diff comparison does not match Git object mode",
    )
  }
  guard manifest.files.iter().find_first(f => f.id == file_id) is Some(file) else {
    raise @domain.NotFound(message="file is not on this comparison page")
  }
  let options = if options.mode == "line" ||
    !(file.old_path.has_suffix(".mbt") || file.new_path.has_suffix(".mbt")) {
    @diff_protocol.Options::new(
      mode="line",
      ignore_comments=false,
      ignore_tests=false,
      context_lines=options.context_lines.unwrap_or(3),
    )
  } else {
    options
  }
  let document_id = diff_identity([
    @diff_protocol.protocol_version,
    @diff_protocol.engine_version,
    manifest.comparison_id,
    file.id,
    options.to_json(),
  ])
  let (document, error) = if file.path_error is Some(message) {
    (None, Some(message))
  } else {
    try {
      let document = self.execute(document_id, () => {
        let old_source = diff_blob(
          git_dir,
          file.old_blob,
          file.old_mode,
          object_mode,
        )
        let new_source = diff_blob(
          git_dir,
          file.new_blob,
          file.new_mode,
          object_mode,
        )
        {
          protocol: @diff_protocol.protocol_version,
          old_path: file.old_path,
          new_path: file.new_path,
          old_source,
          new_source,
          options,
        }
      })
      (Some(document), None)
    } catch {
      DiffFailure(message) => (None, Some(message))
      _ => (None, Some("diff failed; retry or select line mode"))
    }
  }
  {
    protocol: @diff_protocol.protocol_version,
    engine: @diff_protocol.engine_version,
    comparison_id: manifest.comparison_id,
    document_id,
    file,
    options,
    document,
    error,
  }
}

///|
// Caller must authorize both before and after this operation, including cache hits.
pub async fn DiffExecutor::structured(
  self : DiffExecutor,
  git_dir : String,
  base_sha : String,
  head_sha : String,
  options : @diff_protocol.Options,
  page~ : Int32 = 1,
  file_id~ : String = "",
  object_mode~ : GitObjectMode = RespectReplacements,
) -> Json {
  let manifest = self.manifest(git_dir, base_sha, head_sha, page~, object_mode~)
  if file_id.is_empty() {
    Json(manifest)
  } else {
    Json(self.file(git_dir, manifest, file_id, options, object_mode~))
  }
}

///|
pub async fn commit_comparison(
  git_dir : String,
  commit : String,
  object_mode~ : GitObjectMode = RespectReplacements,
) -> (String, String) {
  guard valid_commit_sha(commit) else {
    raise @domain.BadRequest(message="full commit SHA required")
  }
  let parent = match object_mode {
    RawObjects => raw_commit_parent(git_dir, commit)
    RespectReplacements => {
      let parents = merge_git(git_dir, [
          "rev-list", "--parents", "--no-walk", commit, "--",
        ])
        .trim()
        .to_owned()
        .split(" ")
        .map(s => s.to_owned())
        .collect()
      guard parents.get(0) == Some(commit) else {
        raise @domain.NotFound(message="commit not found")
      }
      parents.get(1)
    }
  }
  (comparison_base(commit, parent), commit)
}

///|
// The empty tree is the hash of "tree 0\0" in the repository's object format.
fn comparison_base(commit : String, parent : String?) -> String {
  if parent is Some(sha) {
    sha
  } else if commit.length() == 64 {
    "6ef19b41225c5369f1c104d45d8d85efa9b057b53b14b4b9b939dd74decc5321"
  } else {
    "4b825dc642cb6eb9a060e54bf8d69288fbee4904"
  }
}

///|
async fn raw_commit_parent(git_dir : String, commit : String) -> String? {
  // The batch header identifies the exact object and type. Read only enough
  // for the tree and first parent, even if the commit message is large.
  let raw = @async.with_timeout(5000, () => {
    bounded_process(
      "git",
      git_args(git_dir, ["cat-file", "--batch"], object_mode=RawObjects),
      commit + "\n",
      512,
      keep_prefix=true,
    )
  })
  guard @utf8.decode_lossy(raw).split("\n").collect() is [header, _, first, ..] &&
    header.has_prefix(commit + " commit ") else {
    raise @domain.NotFound(message="commit not found")
  }
  if first.has_prefix("parent ") {
    let parent = first[7:].to_owned()
    guard valid_commit_sha(parent) else {
      raise DiffFailure("invalid Git commit parent")
    }
    Some(parent)
  } else {
    None
  }
}
