///|
/// Positional encodings are persisted as hashes. Keep their order stable.
priv enum DiffIdentity {
  File(String, String, String, String, String, String)
  RawFile(String, String, String, String, String, String)
  Comparison(String, String, String, GitObjectMode)
  ManifestKey(String)
  DocumentKey(String, String, @diff_protocol.Options)
  GitDocumentKey(String, String, @diff_protocol.Options)
}

///|
impl ToJson for DiffIdentity with fn to_json(self) {
  match self {
    File(old, new, om, nm, ob, nb) => [old, new, om, nm, ob, nb]
    RawFile(old, new, om, nm, ob, nb) =>
      ["raw-path-bytes", old, new, om, nm, ob, nb]
    Comparison(dir, base, head, RespectReplacements) => [dir, base, head]
    Comparison(dir, base, head, RawObjects) => [dir, base, head, "raw-objects"]
    ManifestKey(comparison) => [@diff_protocol.protocol_version, comparison]
    GitDocumentKey(comparison, file, options) =>
      [
        @diff_protocol.protocol_version,
        git_engine,
        comparison,
        file,
        options.to_json(),
      ]
    DocumentKey(comparison, file, options) =>
      [
        @diff_protocol.protocol_version,
        @diff_protocol.engine_version,
        comparison,
        file,
        options.to_json(),
      ]
  }
}

///|
pub type DiffFile = @diff_protocol.DiffFile

///|
pub type DiffSummary = @diff_protocol.DiffSummary

///|
pub type DiffManifest = @diff_protocol.DiffManifest

///|
pub type FileDiff = @diff_protocol.FileDiff

///|
fn diff_identity(value : DiffIdentity) -> String {
  @crypto.bytes_to_hex_string(
    @crypto.sha256(@utf8.encode(ToJson::to_json(value).stringify())),
  )
}

///|
pub fn diff_options(
  mode~ : String = "lexical",
  ignore_comments~ : String = "true",
  ignore_tests~ : String = "true",
  context_lines~ : Int32 = @diff_protocol.context_lines,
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
  let context_lines = options.context_lines.unwrap_or(
    @diff_protocol.context_lines,
  )
  guard context_lines >= 0 && context_lines <= @diff_protocol.line_limit else {
    raise @domain.BadRequest(message="invalid context lines")
  }
  let line_options = @diff_protocol.Options::new(
    mode="line",
    ignore_comments=false,
    ignore_tests=false,
    context_lines~,
  )
  let options = if options.mode == "line" ||
    !(file.old_path.has_suffix(".mbt") || file.new_path.has_suffix(".mbt")) {
    line_options
  } else {
    options
  }
  let document_id = diff_identity(
    DocumentKey(manifest.comparison_id, file.id, options),
  )
  let git_id = diff_identity(
    GitDocumentKey(manifest.comparison_id, file.id, line_options),
  )
  let git_key = "git-file:" + git_id
  let key = "file:" + document_id
  let trace = DiffTrace::{
    git_key,
    engine: @diff_protocol.engine_version,
    stage: "queue",
    fallback: None,
    patch_bytes: None,
    reused: false,
  }
  let (document, error, retryable) = if file.path_error is Some(message) {
    (None, Some(message), Some(false))
  } else {
    try {
      let candidate = if self.cache.contains(git_key) ||
        self.inflight.contains(git_key) {
        git_key
      } else {
        key
      }
      let value = self.compute_cached(
        candidate,
        "file",
        () => {
          self.load_file(
            key, git_dir, file, object_mode, options, line_options, trace,
          )
        },
        trace~,
      )
      guard value is Document(serialized) else {
        raise DiffFailure("invalid diff cache entry")
      }
      let document : @diff_protocol.Document = @json.from_json(
        @json.parse(serialized),
      )
      (Some(document), None, None)
    } catch {
      DiffFailure(
        "result limit exceeded"
        | "output limit exceeded"
        | TOO_MANY_CHANGES,
      ) => (None, Some(TOO_MANY_CHANGES), Some(false))
      DiffFailure(message) =>
        (
          None,
          Some(message),
          Some(
            !(message
            is (TOO_LARGE | "binary file" | "non-UTF-8 content" | "submodule")),
          ),
        )
      _ => (None, Some("diff failed; retry or select line mode"), Some(true))
    }
  }
  let git = document is Some({ engine, .. }) && engine == git_engine
  {
    protocol: @diff_protocol.protocol_version,
    engine: if git {
      git_engine
    } else {
      @diff_protocol.engine_version
    },
    comparison_id: manifest.comparison_id,
    document_id: if git {
      git_id
    } else {
      document_id
    },
    file,
    options: if git {
      line_options
    } else {
      options
    },
    document,
    error,
    retryable,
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

///|
pub fn diff_selection(
  document_id : String?,
  file_id : String?,
  hunk_id : String?,
  page : Int64?,
  mode~ : String?,
  ignore_comments~ : String?,
  ignore_tests~ : String?,
  context_lines~ : Int64?,
) -> DiffSelection? raise {
  if document_id is None &&
    file_id is None &&
    hunk_id is None &&
    page is None &&
    mode is None &&
    ignore_comments is None &&
    ignore_tests is None &&
    context_lines is None {
    return None
  }
  guard document_id is Some(document_id) &&
    file_id is Some(file_id) &&
    hunk_id is Some(hunk_id) &&
    document_id.length() == 64 &&
    file_id.length() == 64 &&
    !hunk_id.is_empty() &&
    hunk_id.length() <= 64 else {
    raise @domain.BadRequest(message="invalid structured comment identity")
  }
  let page = page.unwrap_or(1L)
  guard page > 0L && page <= 100000L else {
    raise @domain.BadRequest(message="invalid diff page")
  }
  let lines = context_lines.unwrap_or(@diff_protocol.context_lines.to_int64())
  guard lines >= 0L && lines <= @diff_protocol.line_limit.to_int64() else {
    raise @domain.BadRequest(message="invalid context lines")
  }
  Some({
    document_id,
    file_id,
    hunk_id,
    page: page.to_int(),
    options: diff_options(
      mode=mode.unwrap_or("lexical"),
      ignore_comments=ignore_comments.unwrap_or("true"),
      ignore_tests=ignore_tests.unwrap_or("true"),
      context_lines=lines.to_int(),
    ),
  })
}
