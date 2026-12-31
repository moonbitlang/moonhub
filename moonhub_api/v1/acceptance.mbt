///|
pub let acceptance_report_max_bytes : Int32 = 262144

///|
pub let acceptance_envelope_max_bytes : Int32 = 270336

///|
pub let acceptance_attempt_max_reports : Int32 = 16

///|
pub let acceptance_attempt_max_bytes : Int64 = 1048576L

///|
pub let acceptance_max_checks : Int32 = 100

///|
pub let acceptance_max_evidence_per_check : Int32 = 4

///|
#derive(Eq, Debug)
pub suberror AcceptanceError {
  InvalidAcceptanceReport(String)
  AcceptanceReportTooLarge(String)
}

///|
#derive(ToJson, FromJson, Eq, Debug)
pub(all) struct AcceptanceEvidenceInput {
  artifact_id : String
  label : String
}

///|
#derive(Eq, Debug)
pub(all) enum AcceptanceCheckSpec {
  Metric(
    id~ : String,
    unit~ : String,
    value~ : Double,
    baseline~ : Double?,
    basis~ : String,
    op~ : String,
    target~ : Double,
    evidence~ : Array[AcceptanceEvidenceInput],
  )
  Assertion(
    id~ : String,
    actual~ : Bool,
    expected~ : Bool,
    evidence~ : Array[AcceptanceEvidenceInput],
  )
  Unavailable(
    id~ : String,
    reason~ : String,
    evidence~ : Array[AcceptanceEvidenceInput],
  )
}

///|
#derive(Eq, Debug)
pub(all) struct AcceptanceReportDocument {
  version : Int32
  suite : String
  profile : String
  candidate_sha : String
  baseline_sha : String?
  checks : Array[AcceptanceCheckSpec]
}

///|
#derive(ToJson, FromJson, Eq, Debug)
pub(all) struct AcceptanceEvidenceStatus {
  artifact_id : String
  label : String
  available : Bool
  download_path : String?
}

///|
#derive(ToJson, FromJson, Eq, Debug)
pub(all) struct AcceptanceCheckResult {
  id : String
  kind : String
  status : String
  unit : String?
  value : Double?
  baseline : Double?
  measured : Double?
  basis : String?
  op : String?
  target : Double?
  actual : Bool?
  expected : Bool?
  reason : String?
  evidence : Array[AcceptanceEvidenceStatus]
}

///|
#derive(ToJson, FromJson, Eq, Debug)
pub(all) struct AcceptanceReportItem {
  attempt_id : AttemptId
  reused_from_attempt_id : AttemptId?
  job_id : ResourceId
  job_key : String
  job_name : String
  job_status : String
  job_conclusion : String
  step_id : String
  version : Int32
  suite : String
  profile : String
  candidate_sha : String
  baseline_sha : String?
  summary_status : String
  created_at : String
  checks : Array[AcceptanceCheckResult]
}

///|
#derive(ToJson, FromJson, Eq, Debug)
pub(all) struct RunAcceptanceReports {
  run_number : RunNumber
  commit_sha : String
  reports : Array[AcceptanceReportItem]
}

///|
/// Validate RFC 0004 identifier pattern: `^[a-z][a-z0-9._-]{0,63}$`.
pub fn valid_acceptance_id(value : String) -> Bool {
  let len = value.length()
  if len < 1 || len > 64 {
    return false
  }
  let mut idx = 0
  for ch in value {
    let ok = if idx == 0 {
      ch >= 'a' && ch <= 'z'
    } else {
      (ch >= 'a' && ch <= 'z') ||
      (ch >= '0' && ch <= '9') ||
      ch == '.' ||
      ch == '_' ||
      ch == '-'
    }
    if !ok {
      return false
    }
    idx += 1
  }
  idx == len
}

///|
/// Validate RFC 0004 SHA pattern: `^[0-9a-f]{40}$`.
pub fn valid_acceptance_sha(value : String) -> Bool {
  if value.length() != 40 {
    return false
  }
  value.iter().all(ch => (ch >= '0' && ch <= '9') || (ch >= 'a' && ch <= 'f'))
}

///|
/// Validate RFC 0004 artifact_id pattern: `^[1-9][0-9]{0,18}$` within positive Int64.
pub fn parse_acceptance_artifact_id(value : String) -> Int64? {
  let len = value.length()
  if len < 1 || len > 19 {
    return None
  }
  let mut idx = 0
  let mut acc = 0L
  for ch in value {
    let ok = if idx == 0 {
      ch >= '1' && ch <= '9'
    } else {
      ch >= '0' && ch <= '9'
    }
    if !ok {
      return None
    }
    let digit = (ch.to_int() - '0'.to_int()).to_int64()
    if acc > (9223372036854775807L - digit) / 10L {
      return None
    }
    acc = acc * 10L + digit
    idx += 1
  }
  if acc > 0L {
    Some(acc)
  } else {
    None
  }
}

///|
fn valid_acceptance_plain_text(
  value : String,
  min_len : Int32,
  max_len : Int32,
) -> Bool {
  let mut count = 0
  for ch in value {
    let code = ch.to_int()
    if code < 32 || code == 127 {
      return false
    }
    count += 1
  }
  count >= min_len && count <= max_len && !value.trim().is_empty()
}

///|
fn valid_acceptance_number(value : Double) -> Bool {
  if value.is_nan() || value.is_inf() {
    return false
  }
  if value == 0.0 {
    return true
  }
  let abs = value.abs()
  abs >= 1.0e-12 && abs <= 1.0e15
}

///|
fn valid_acceptance_integer(value : Double) -> Bool {
  valid_acceptance_number(value) &&
  value.floor() == value &&
  value.abs() <= 9007199254740991.0
}

///|
priv struct JsonDupScanner {
  chars : Array[Char]
  mut pos : Int32
}

///|
fn JsonDupScanner::skip_ws(self : JsonDupScanner) -> Unit {
  while self.pos < self.chars.length() {
    match self.chars[self.pos] {
      ' ' | '\t' | '\n' | '\r' => self.pos += 1
      _ => break
    }
  }
}

///|
fn hex_nibble(ch : Char) -> Int32? {
  if ch >= '0' && ch <= '9' {
    Some(ch.to_int() - '0'.to_int())
  } else if ch >= 'a' && ch <= 'f' {
    Some(ch.to_int() - 'a'.to_int() + 10)
  } else if ch >= 'A' && ch <= 'F' {
    Some(ch.to_int() - 'A'.to_int() + 10)
  } else {
    None
  }
}

///|
fn JsonDupScanner::read_u16_hex(
  self : JsonDupScanner,
) -> Int32 raise AcceptanceError {
  if self.pos + 4 > self.chars.length() {
    raise InvalidAcceptanceReport("incomplete unicode escape in JSON string")
  }
  let mut acc = 0
  for _ in 0..<4 {
    match hex_nibble(self.chars[self.pos]) {
      Some(n) => {
        acc = (acc << 4) | n
        self.pos += 1
      }
      None => raise InvalidAcceptanceReport("invalid unicode escape in JSON")
    }
  }
  acc
}

///|
fn JsonDupScanner::scan_string(
  self : JsonDupScanner,
) -> String raise AcceptanceError {
  guard self.pos < self.chars.length() && self.chars[self.pos] == '"' else {
    raise InvalidAcceptanceReport("expected JSON string")
  }
  self.pos += 1
  let buf = StringBuilder()
  while self.pos < self.chars.length() {
    let ch = self.chars[self.pos]
    self.pos += 1
    if ch == '"' {
      return buf.to_string()
    }
    if ch == '\\' {
      guard self.pos < self.chars.length() else {
        raise InvalidAcceptanceReport("unterminated JSON escape")
      }
      let esc = self.chars[self.pos]
      self.pos += 1
      match esc {
        '"' => buf.write_char('"')
        '\\' => buf.write_char('\\')
        '/' => buf.write_char('/')
        'b' => buf.write_char('\b')
        'f' => buf.write_char('\u{000C}')
        'n' => buf.write_char('\n')
        'r' => buf.write_char('\r')
        't' => buf.write_char('\t')
        'u' => {
          let code = self.read_u16_hex()
          if code >= 0xD800 && code <= 0xDBFF {
            guard self.pos + 2 <= self.chars.length() &&
              self.chars[self.pos] == '\\' &&
              self.chars[self.pos + 1] == 'u' else {
              raise InvalidAcceptanceReport("unpaired high surrogate in JSON")
            }
            self.pos += 2
            let low = self.read_u16_hex()
            guard low >= 0xDC00 && low <= 0xDFFF else {
              raise InvalidAcceptanceReport("invalid low surrogate in JSON")
            }
            let cp = 0x10000 + ((code - 0xD800) << 10) + (low - 0xDC00)
            match Int32::to_char(cp) {
              Some(decoded) => buf.write_char(decoded)
              None =>
                raise InvalidAcceptanceReport("invalid unicode scalar in JSON")
            }
          } else {
            match Int32::to_char(code) {
              Some(decoded) => buf.write_char(decoded)
              None =>
                raise InvalidAcceptanceReport("invalid unicode escape in JSON")
            }
          }
        }
        _ => raise InvalidAcceptanceReport("invalid JSON string escape")
      }
    } else if ch.to_int() < 0x20 {
      raise InvalidAcceptanceReport("unescaped control character in JSON")
    } else {
      buf.write_char(ch)
    }
  }
  raise InvalidAcceptanceReport("unterminated JSON string")
}

///|
fn JsonDupScanner::scan_value(
  self : JsonDupScanner,
  depth : Int32,
) -> Unit raise AcceptanceError {
  guard depth <= 32 else {
    raise InvalidAcceptanceReport("JSON nesting exceeds maximum depth")
  }
  self.skip_ws()
  guard self.pos < self.chars.length() else {
    raise InvalidAcceptanceReport("unexpected end of JSON input")
  }
  match self.chars[self.pos] {
    '{' => {
      self.pos += 1
      self.skip_ws()
      if self.pos < self.chars.length() && self.chars[self.pos] == '}' {
        self.pos += 1
        return
      }
      let seen : Map[String, Bool] = Map([])
      for ;; {
        self.skip_ws()
        let key = self.scan_string()
        if seen.contains(key) {
          raise InvalidAcceptanceReport("duplicate JSON key: " + key)
        }
        seen[key] = true
        self.skip_ws()
        guard self.pos < self.chars.length() && self.chars[self.pos] == ':' else {
          raise InvalidAcceptanceReport("expected ':' after JSON object key")
        }
        self.pos += 1
        self.scan_value(depth + 1)
        self.skip_ws()
        guard self.pos < self.chars.length() else {
          raise InvalidAcceptanceReport("unterminated JSON object")
        }
        match self.chars[self.pos] {
          ',' => self.pos += 1
          '}' => {
            self.pos += 1
            return
          }
          _ =>
            raise InvalidAcceptanceReport("expected ',' or '}' in JSON object")
        }
      }
    }
    '[' => {
      self.pos += 1
      self.skip_ws()
      if self.pos < self.chars.length() && self.chars[self.pos] == ']' {
        self.pos += 1
        return
      }
      for ;; {
        self.scan_value(depth + 1)
        self.skip_ws()
        guard self.pos < self.chars.length() else {
          raise InvalidAcceptanceReport("unterminated JSON array")
        }
        match self.chars[self.pos] {
          ',' => self.pos += 1
          ']' => {
            self.pos += 1
            return
          }
          _ =>
            raise InvalidAcceptanceReport("expected ',' or ']' in JSON array")
        }
      }
    }
    '"' => ignore(self.scan_string())
    't' => self.expect_literal("true")
    'f' => self.expect_literal("false")
    'n' => self.expect_literal("null")
    ch if ch == '-' || (ch >= '0' && ch <= '9') => self.scan_number()
    _ => raise InvalidAcceptanceReport("unexpected JSON token")
  }
}

///|
fn JsonDupScanner::expect_literal(
  self : JsonDupScanner,
  literal : String,
) -> Unit raise AcceptanceError {
  for ch in literal {
    guard self.pos < self.chars.length() && self.chars[self.pos] == ch else {
      raise InvalidAcceptanceReport("invalid JSON literal")
    }
    self.pos += 1
  }
}

///|
fn JsonDupScanner::scan_number(
  self : JsonDupScanner,
) -> Unit raise AcceptanceError {
  if self.pos < self.chars.length() && self.chars[self.pos] == '-' {
    self.pos += 1
  }
  guard self.pos < self.chars.length() else {
    raise InvalidAcceptanceReport("invalid JSON number")
  }
  if self.chars[self.pos] == '0' {
    self.pos += 1
  } else if self.chars[self.pos] >= '1' && self.chars[self.pos] <= '9' {
    self.pos += 1
    while self.pos < self.chars.length() &&
          self.chars[self.pos] >= '0' &&
          self.chars[self.pos] <= '9' {
      self.pos += 1
    }
  } else {
    raise InvalidAcceptanceReport("invalid JSON number")
  }
  if self.pos < self.chars.length() && self.chars[self.pos] == '.' {
    self.pos += 1
    let mut digits = 0
    while self.pos < self.chars.length() &&
          self.chars[self.pos] >= '0' &&
          self.chars[self.pos] <= '9' {
      self.pos += 1
      digits += 1
    }
    guard digits > 0 else {
      raise InvalidAcceptanceReport("invalid fractional JSON number")
    }
  }
  if self.pos < self.chars.length() &&
    (self.chars[self.pos] == 'e' || self.chars[self.pos] == 'E') {
    self.pos += 1
    if self.pos < self.chars.length() &&
      (self.chars[self.pos] == '+' || self.chars[self.pos] == '-') {
      self.pos += 1
    }
    let mut digits = 0
    while self.pos < self.chars.length() &&
          self.chars[self.pos] >= '0' &&
          self.chars[self.pos] <= '9' {
      self.pos += 1
      digits += 1
    }
    guard digits > 0 else {
      raise InvalidAcceptanceReport("invalid JSON exponent")
    }
  }
}

///|
/// Reject any JSON document that contains duplicate object keys at any depth.
pub fn reject_duplicate_json_keys(text : String) -> Unit raise AcceptanceError {
  let scanner : JsonDupScanner = { chars: text.iter().collect(), pos: 0, }
  scanner.scan_value(0)
  scanner.skip_ws()
  guard scanner.pos == scanner.chars.length() else {
    raise InvalidAcceptanceReport("trailing characters after JSON document")
  }
}

///|
fn check_allowed_keys(
  fields : Map[String, Json],
  allowed : Array[String],
  context : String,
) -> Unit raise AcceptanceError {
  for key, _ in fields {
    guard allowed.contains(key) else {
      raise InvalidAcceptanceReport("unknown field '\{key}' in \{context}")
    }
  }
}

///|
fn require_string_field(
  fields : Map[String, Json],
  key : String,
  context : String,
) -> String raise AcceptanceError {
  match fields.get(key) {
    Some(String(v)) => v
    _ =>
      raise InvalidAcceptanceReport(
        "field '\{key}' must be a string in \{context}",
      )
  }
}

///|
fn require_bool_field(
  fields : Map[String, Json],
  key : String,
  context : String,
) -> Bool raise AcceptanceError {
  match fields.get(key) {
    Some(True) => true
    Some(False) => false
    _ =>
      raise InvalidAcceptanceReport(
        "field '\{key}' must be a boolean in \{context}",
      )
  }
}

///|
fn require_number_field(
  fields : Map[String, Json],
  key : String,
  context : String,
) -> Double raise AcceptanceError {
  match fields.get(key) {
    Some(Number(v, ..)) => {
      guard valid_acceptance_number(v) else {
        raise InvalidAcceptanceReport(
          "field '\{key}' must be a finite number in range (0 or [1e-12, 1e15]) in \{context}",
        )
      }
      v
    }
    _ =>
      raise InvalidAcceptanceReport(
        "field '\{key}' must be a number in \{context}",
      )
  }
}

///|
fn parse_evidence_field(
  fields : Map[String, Json],
  check_id : String,
) -> Array[AcceptanceEvidenceInput] raise AcceptanceError {
  match fields.get("evidence") {
    None => []
    Some(Array(items)) => {
      guard items.length() <= acceptance_max_evidence_per_check else {
        raise InvalidAcceptanceReport(
          "check '\{check_id}' exceeds maximum of 4 evidence items",
        )
      }
      let out : Array[AcceptanceEvidenceInput] = []
      for item in items {
        guard item is Object(obj) else {
          raise InvalidAcceptanceReport(
            "evidence entry in check '\{check_id}' must be an object",
          )
        }
        check_allowed_keys(
          obj,
          ["artifact_id", "label"],
          "evidence in check '\{check_id}'",
        )
        let artifact_id = require_string_field(
          obj,
          "artifact_id",
          "evidence in check '\{check_id}'",
        )
        guard parse_acceptance_artifact_id(artifact_id) is Some(_) else {
          raise InvalidAcceptanceReport(
            "invalid artifact_id '\{artifact_id}' in check '\{check_id}'",
          )
        }
        let label = require_string_field(
          obj,
          "label",
          "evidence in check '\{check_id}'",
        )
        guard valid_acceptance_plain_text(label, 1, 100) else {
          raise InvalidAcceptanceReport(
            "evidence label must be 1..100 plain-text characters in check '\{check_id}'",
          )
        }
        out.push({ artifact_id, label, })
      }
      out
    }
    Some(_) =>
      raise InvalidAcceptanceReport(
        "field 'evidence' must be an array in check '\{check_id}'",
      )
  }
}

///|
/// Validate a parsed `Json` value against the RFC 0004 v1 schema and
/// cross-field constraints (excluding duplicate-key scanning, which operates on
/// raw JSON text via `reject_duplicate_json_keys` or `parse_and_validate_acceptance_report_json`).
pub fn validate_acceptance_report_json(
  json : Json,
) -> AcceptanceReportDocument raise AcceptanceError {
  guard json is Object(fields) else {
    raise InvalidAcceptanceReport("acceptance report must be a JSON object")
  }
  check_allowed_keys(
    fields,
    ["version", "suite", "profile", "candidate_sha", "baseline_sha", "checks"],
    "acceptance report",
  )
  match fields.get("version") {
    Some(Number(n, repr=raw)) => {
      let exact_int = n == 1.0 &&
        (match raw {
          None => true
          Some(text) =>
            !text.contains(".") && !text.contains("e") && !text.contains("E")
        })
      guard exact_int else {
        raise InvalidAcceptanceReport(
          "acceptance report version must be integer 1",
        )
      }
    }
    _ =>
      raise InvalidAcceptanceReport(
        "acceptance report version must be integer 1",
      )
  }
  let suite = require_string_field(fields, "suite", "acceptance report")
  guard valid_acceptance_id(suite) else {
    raise InvalidAcceptanceReport("invalid suite identifier")
  }
  let profile = require_string_field(fields, "profile", "acceptance report")
  guard valid_acceptance_id(profile) else {
    raise InvalidAcceptanceReport("invalid profile identifier")
  }
  let candidate_sha = require_string_field(
    fields, "candidate_sha", "acceptance report",
  )
  guard valid_acceptance_sha(candidate_sha) else {
    raise InvalidAcceptanceReport(
      "candidate_sha must be a 40-char lowercase hex SHA",
    )
  }
  let baseline_sha : String? = match fields.get("baseline_sha") {
    None => None
    Some(String(sha)) => {
      guard valid_acceptance_sha(sha) else {
        raise InvalidAcceptanceReport(
          "baseline_sha must be a 40-char lowercase hex SHA",
        )
      }
      Some(sha)
    }
    Some(_) =>
      raise InvalidAcceptanceReport("baseline_sha must be a 40-char hex string")
  }
  let raw_checks = match fields.get("checks") {
    Some(Array(items)) => items
    _ => raise InvalidAcceptanceReport("checks must be a non-empty array")
  }
  guard !raw_checks.is_empty() && raw_checks.length() <= acceptance_max_checks else {
    raise InvalidAcceptanceReport(
      "checks must contain between 1 and 100 entries",
    )
  }
  let seen_ids : Map[String, Bool] = Map([])
  let checks : Array[AcceptanceCheckSpec] = []
  let mut any_baseline = false
  for entry in raw_checks {
    guard entry is Object(obj) else {
      raise InvalidAcceptanceReport("each check must be a JSON object")
    }
    let id = require_string_field(obj, "id", "check")
    guard valid_acceptance_id(id) else {
      raise InvalidAcceptanceReport("invalid check id '\{id}'")
    }
    guard !seen_ids.contains(id) else {
      raise InvalidAcceptanceReport("duplicate check id '\{id}'")
    }
    seen_ids[id] = true
    let kind = require_string_field(obj, "kind", "check '\{id}'")
    let evidence = parse_evidence_field(obj, id)
    match kind {
      "metric" => {
        check_allowed_keys(
          obj,
          [
            "id", "kind", "value", "unit", "baseline", "basis", "op", "target", "evidence",
          ],
          "metric check '\{id}'",
        )
        let unit = require_string_field(obj, "unit", "metric check '\{id}'")
        guard valid_acceptance_id(unit) else {
          raise InvalidAcceptanceReport(
            "invalid unit '\{unit}' in check '\{id}'",
          )
        }
        let value = require_number_field(obj, "value", "metric check '\{id}'")
        let target = require_number_field(obj, "target", "metric check '\{id}'")
        let basis = require_string_field(obj, "basis", "metric check '\{id}'")
        guard basis == "value" || basis == "delta" else {
          raise InvalidAcceptanceReport(
            "basis must be 'value' or 'delta' in check '\{id}'",
          )
        }
        let op = require_string_field(obj, "op", "metric check '\{id}'")
        guard op == "lte" || op == "gte" || op == "eq" else {
          raise InvalidAcceptanceReport(
            "op must be 'lte', 'gte', or 'eq' in check '\{id}'",
          )
        }
        let baseline : Double? = if obj.contains("baseline") {
          any_baseline = true
          Some(require_number_field(obj, "baseline", "metric check '\{id}'"))
        } else {
          None
        }
        if basis == "delta" && baseline is None {
          raise InvalidAcceptanceReport(
            "metric check '\{id}' with basis='delta' requires baseline",
          )
        }
        if op == "eq" {
          guard valid_acceptance_integer(value) &&
            valid_acceptance_integer(target) &&
            (match baseline {
              Some(b) if basis == "delta" => valid_acceptance_integer(b)
              _ => true
            }) else {
            raise InvalidAcceptanceReport(
              "metric check '\{id}' with op='eq' requires integer counts",
            )
          }
        }
        checks.push(
          Metric(id~, unit~, value~, baseline~, basis~, op~, target~, evidence~),
        )
      }
      "assertion" => {
        check_allowed_keys(
          obj,
          ["id", "kind", "actual", "expected", "evidence"],
          "assertion check '\{id}'",
        )
        let actual = require_bool_field(
          obj,
          "actual",
          "assertion check '\{id}'",
        )
        let expected = require_bool_field(
          obj,
          "expected",
          "assertion check '\{id}'",
        )
        checks.push(Assertion(id~, actual~, expected~, evidence~))
      }
      "unavailable" => {
        check_allowed_keys(
          obj,
          ["id", "kind", "reason", "evidence"],
          "unavailable check '\{id}'",
        )
        let reason = require_string_field(
          obj,
          "reason",
          "unavailable check '\{id}'",
        )
        guard valid_acceptance_plain_text(reason, 1, 256) else {
          raise InvalidAcceptanceReport(
            "unavailable reason must be 1..256 plain-text characters in check '\{id}'",
          )
        }
        checks.push(Unavailable(id~, reason~, evidence~))
      }
      _ =>
        raise InvalidAcceptanceReport(
          "unsupported check kind '\{kind}' in check '\{id}'",
        )
    }
  }
  if any_baseline && baseline_sha is None {
    raise InvalidAcceptanceReport(
      "baseline_sha is required when any check provides baseline",
    )
  }
  { version: 1, suite, profile, candidate_sha, baseline_sha, checks, }
}

///|
/// Parse and strictly validate raw RFC 0004 v1 JSON text (enforcing UTF-8 byte
/// limit, duplicate-key rejection, schema rules, and cross-field constraints).
pub fn parse_and_validate_acceptance_report_json(
  raw : String,
) -> AcceptanceReportDocument raise AcceptanceError {
  guard @utf8.encode(raw).length() <= acceptance_report_max_bytes else {
    raise AcceptanceReportTooLarge("acceptance report exceeds 256 KiB limit")
  }
  reject_duplicate_json_keys(raw)
  let json = @json.parse(raw, preserve_number_repr=true) catch {
    _ => raise InvalidAcceptanceReport("invalid JSON syntax")
  }
  validate_acceptance_report_json(json)
}

///|
/// Evaluate a validated acceptance report deterministically.
/// Returns `(summary_status, evaluated_checks)` where `summary_status` is one
/// of `"pass"`, `"fail"`, or `"incomplete"`.
pub fn evaluate_acceptance_report(
  doc : AcceptanceReportDocument,
  resolve_evidence~ : (String) -> (Bool, String?) = _ => (true, None),
) -> (String, Array[AcceptanceCheckResult]) {
  let mut any_fail = false
  let mut any_unavailable = false
  let results : Array[AcceptanceCheckResult] = []
  for check in doc.checks {
    match check {
      Metric(id~, unit~, value~, baseline~, basis~, op~, target~, evidence~) => {
        let measured = if basis == "delta" {
          value - baseline.unwrap()
        } else {
          value
        }
        let passed = if measured.is_nan() || measured.is_inf() {
          false
        } else {
          match op {
            "lte" => measured <= target
            "gte" => measured >= target
            "eq" => measured == target
            _ => false
          }
        }
        let status = if passed { "pass" } else { "fail" }
        if !passed {
          any_fail = true
        }
        results.push({
          id,
          kind: "metric",
          status,
          unit: Some(unit),
          value: Some(value),
          baseline,
          measured: Some(measured),
          basis: Some(basis),
          op: Some(op),
          target: Some(target),
          actual: None,
          expected: None,
          reason: None,
          evidence: evidence.map(item => {
            let (available, download_path) = resolve_evidence(item.artifact_id)
            {
              artifact_id: item.artifact_id,
              label: item.label,
              available,
              download_path,
            }
          }),
        })
      }
      Assertion(id~, actual~, expected~, evidence~) => {
        let passed = actual == expected
        let status = if passed { "pass" } else { "fail" }
        if !passed {
          any_fail = true
        }
        results.push({
          id,
          kind: "assertion",
          status,
          unit: None,
          value: None,
          baseline: None,
          measured: None,
          basis: None,
          op: None,
          target: None,
          actual: Some(actual),
          expected: Some(expected),
          reason: None,
          evidence: evidence.map(item => {
            let (available, download_path) = resolve_evidence(item.artifact_id)
            {
              artifact_id: item.artifact_id,
              label: item.label,
              available,
              download_path,
            }
          }),
        })
      }
      Unavailable(id~, reason~, evidence~) => {
        any_unavailable = true
        results.push({
          id,
          kind: "unavailable",
          status: "unavailable",
          unit: None,
          value: None,
          baseline: None,
          measured: None,
          basis: None,
          op: None,
          target: None,
          actual: None,
          expected: None,
          reason: Some(reason),
          evidence: evidence.map(item => {
            let (available, download_path) = resolve_evidence(item.artifact_id)
            {
              artifact_id: item.artifact_id,
              label: item.label,
              available,
              download_path,
            }
          }),
        })
      }
    }
  }
  let summary = if any_fail {
    "fail"
  } else if any_unavailable {
    "incomplete"
  } else {
    "pass"
  }
  (summary, results)
}

///|
/// Return every plain-text field in the acceptance report for server-side
/// secret leak inspection before persistence.
pub fn AcceptanceReportDocument::plain_strings(
  self : AcceptanceReportDocument,
) -> Array[String] {
  let out : Array[String] = [self.suite, self.profile]
  for check in self.checks {
    match check {
      Metric(id~, unit~, evidence~, ..) => {
        out.push(id)
        out.push(unit)
        for ev in evidence {
          out.push(ev.label)
        }
      }
      Assertion(id~, evidence~, ..) => {
        out.push(id)
        for ev in evidence {
          out.push(ev.label)
        }
      }
      Unavailable(id~, reason~, evidence~) => {
        out.push(id)
        out.push(reason)
        for ev in evidence {
          out.push(ev.label)
        }
      }
    }
  }
  out
}

///|
/// Return deduplicated positive Int64 artifact IDs referenced across all checks.
pub fn AcceptanceReportDocument::artifact_ids(
  self : AcceptanceReportDocument,
) -> Array[Int64] {
  let seen : Map[Int64, Bool] = Map([])
  let out : Array[Int64] = []
  let collect = (evidence : Array[AcceptanceEvidenceInput]) => {
    for ev in evidence {
      if parse_acceptance_artifact_id(ev.artifact_id) is Some(id) &&
        !seen.contains(id) {
        seen[id] = true
        out.push(id)
      }
    }
  }
  for check in self.checks {
    match check {
      Metric(evidence~, ..)
      | Assertion(evidence~, ..)
      | Unavailable(evidence~, ..) => collect(evidence)
    }
  }
  out
}
