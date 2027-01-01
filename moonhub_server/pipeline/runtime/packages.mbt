///|
pub using @queries {type PackageVersion}

///|
pub using @queries {type PackageVersionPage}

///|
pub(all) struct PackagePublishRequest {
  package_type : String
  name : String
  version : String
  content_base64 : String
  metadata_json : String
}

///|
let max_package_inline_bytes : Int32 = 1048576

///|
let max_package_metadata_bytes : Int32 = 16384

///|
fn valid_package_segment(segment : String) -> Bool {
  !segment.is_empty() &&
  segment != "." &&
  segment != ".." &&
  !segment.has_prefix("-") &&
  segment
  .iter()
  .all(ch => {
    ch.is_ascii_alphabetic() ||
    ch.is_ascii_digit() ||
    ch == '-' ||
    ch == '_' ||
    ch == '.'
  })
}

///|
fn validate_package_scope_and_name(
  repo : @domain.RepoId,
  raw_name : String,
) -> String raise {
  let name = raw_name.trim().to_owned()
  guard !name.is_empty() && name.length() <= 128 else {
    raise @domain.BadRequest(message="invalid package name")
  }
  let owner_key = repo.owner.to_lower()
  match name.split_once("/") {
    Some((raw_scope, pkg)) => {
      let scope_name = match raw_scope.strip_prefix("@") {
        Some(stripped) => stripped.to_owned()
        None => raw_scope.to_owned()
      }
      guard valid_package_segment(scope_name) &&
        valid_package_segment(pkg.to_owned()) else {
        raise @domain.BadRequest(message="invalid scoped package name")
      }
      guard scope_name.to_lower() == owner_key else {
        raise @domain.Forbidden(
          message="package scope does not match repository owner",
        )
      }
      name
    }
    None => {
      guard valid_package_segment(name) else {
        raise @domain.BadRequest(message="invalid package name")
      }
      name
    }
  }
}

///|
fn validate_package_version(raw_version : String) -> String raise {
  let version = raw_version.trim().to_owned()
  guard !version.is_empty() &&
    version.length() <= 128 &&
    !version.has_prefix(".") &&
    !version.has_suffix(".") &&
    !version.contains("..") &&
    version
    .iter()
    .all(ch => {
      ch.is_ascii_alphabetic() ||
      ch.is_ascii_digit() ||
      ch == '.' ||
      ch == '-' ||
      ch == '_' ||
      ch == '+'
    }) else {
    raise @domain.BadRequest(message="invalid package version")
  }
  version
}

///|
pub async fn Coordinator::publish_package_version(
  self : Coordinator,
  token : String,
  repo : @domain.RepoId,
  request : PackagePublishRequest,
) -> PackageVersion {
  check_token(token)
  let digest = @identity.hash_token(token)
  let package_type = request.package_type.trim().to_owned().to_lower()
  guard ["moonbit", "npm", "generic", "container"].contains(package_type) else {
    raise @domain.BadRequest(
      message="package type must be moonbit, npm, generic, or container",
    )
  }
  let name = validate_package_scope_and_name(repo, request.name)
  let version = validate_package_version(request.version)
  let encoded = request.content_base64.trim().to_owned()
  guard !encoded.is_empty() else {
    raise @domain.BadRequest(message="package content_base64 is required")
  }
  let decoded = @base64.decode(encoded) catch {
    _ => raise @domain.BadRequest(message="invalid package content_base64")
  }
  guard decoded.length() > 0 && decoded.length() <= max_package_inline_bytes else {
    raise @domain.BadRequest(
      message="package content must be between 1 byte and 1 MiB",
    )
  }
  let metadata_raw = if request.metadata_json.trim().is_empty() {
    "{}"
  } else {
    request.metadata_json.trim().to_owned()
  }
  guard metadata_raw.length() <= max_package_metadata_bytes else {
    raise @domain.BadRequest(message="package metadata exceeds 16 KiB")
  }
  let parsed_meta = @json.parse(metadata_raw) catch {
    _ => raise @domain.BadRequest(message="package metadata must be valid JSON")
  }
  guard parsed_meta is Object(_) else {
    raise @domain.BadRequest(message="package metadata must be a JSON object")
  }
  let sha256 = @crypto.bytes_to_hex_string(@crypto.sha256(decoded))
  let size_bytes = decoded.length().to_int64()
  let (_, initial) = self.job_api_access_hash(digest, repo, PackagesWrite)
  self.pool.with_transaction(tx => {
    @queries.lock_attempt(tx, initial.id)
    let attempt = self.authorize_job_api(
      tx.reader(),
      digest,
      repo,
      PackagesWrite,
    )
    guard attempt.id == initial.id &&
      attempt.repository_id == initial.repository_id else {
      raise @domain.Unauthorized(message="job API credential changed")
    }
    guard report_text(tx, attempt.id, name, extra=[token]) == name &&
      report_text(tx, attempt.id, version, extra=[token]) == version else {
      raise @domain.BadRequest(
        message="package name and version cannot contain a secret",
      )
    }
    let count : Int64 = @queries.package_version_count_for_attempt(
      tx,
      attempt.id,
    )
    guard count < 50L else {
      raise @domain.BadRequest(message="job package publish limit exceeded")
    }
    let masked_metadata = report_text(tx, attempt.id, metadata_raw, extra=[
      token,
    ])
    let safe_metadata = match
      (Some(@json.parse(masked_metadata)) catch { _ => None }) {
      Some(Object(_)) => masked_metadata
      _ => "{}"
    }
    let run_number = @queries.run_number_for_id(tx, attempt.run_id)
    guard @queries.insert_package_version(
        tx,
        attempt.repository_id,
        package_type,
        name,
        version,
        sha256,
        size_bytes,
        encoded,
        safe_metadata,
        attempt.requested_by_user_id,
        attempt.run_id,
        run_number,
        attempt.job_key,
        attempt.id,
        attempt.commit_sha,
      )
      is Some(published) else {
      raise @domain.StaleVersion(message="package version already exists")
    }
    published
  })
}

///|
pub async fn list_package_versions(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
  page~ : Int64 = 1L,
  per_page~ : Int64 = 30L,
) -> PackageVersionPage {
  guard page >= 1L &&
    page <= @domain.max_page &&
    per_page >= 1L &&
    per_page <= 100L else {
    raise @domain.BadRequest(message="invalid pagination parameters")
  }
  let scope = @repository.repository_scope(pool, actor, repo)
  @queries.list_package_versions(pool, scope.id, page~, per_page~)
}

///|
pub async fn get_package_version(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
  package_type : String,
  name : String,
  version : String,
) -> PackageVersion {
  let scope = @repository.repository_scope(pool, actor, repo)
  guard @queries.find_package_version(
      pool,
      scope.id,
      package_type.to_lower(),
      name,
      version,
    )
    is Some(found) else {
    raise @domain.NotFound(message="package version not found")
  }
  found
}
