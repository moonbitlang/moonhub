///|
pub fn branch_rule_json(rule : @collaboration.BranchRule) -> Json {
  let fields : Map[String, Json] = {
    "branch": rule.branch,
    "required_approvals": rule.required_approvals.to_string(),
    "allow_self_approval": rule.allow_self_approval,
    "required_checks": rule.checks,
  }
  if rule.merge_queue is Some(queue) {
    fields["merge_queue"] = {
      "merge_method": queue.merge_method,
      "build_concurrency": queue.build_concurrency.to_string(),
      "timeout_minutes": queue.timeout_minutes.to_string(),
      "minimum_batch": queue.minimum_batch.to_string(),
      "maximum_batch": queue.maximum_batch.to_string(),
      "batch_wait_minutes": queue.batch_wait_minutes.to_string(),
      "only_passing": queue.only_passing,
    }
  }
  Json(fields)
}

///|
pub fn branch_rule_requirements(
  fields : Map[String, Json],
) -> (Int64, Bool, Array[String], @collaboration.MergeQueuePolicy?) raise {
  let approvals = match fields.get("required_approvals") {
    Some(String("0")) => 0L
    Some(String("1")) => 1L
    _ =>
      raise @domain.BadRequest(
        message="required_approvals must be the string 0 or 1",
      )
  }
  guard fields.get("allow_self_approval") is Some(True | False as self_approval) else {
    raise @domain.BadRequest(message="allow_self_approval must be a boolean")
  }
  guard fields.get("required_checks") is Some(Array(values)) else {
    raise @domain.BadRequest(
      message="required_checks must be an array of strings",
    )
  }
  let checks = values.map(value => {
    guard value is String(selector) else {
      raise @domain.BadRequest(
        message="required_checks must be an array of strings",
      )
    }
    selector
  })
  let queue = match fields.get("merge_queue") {
    None | Some(Null) | Some(False) => None
    Some(True) => Some(@collaboration.default_merge_queue_policy())
    Some(Object(options)) => {
      guard options
        .keys()
        .all(key => {
          [
            "merge_method", "build_concurrency", "timeout_minutes", "minimum_batch",
            "maximum_batch", "batch_wait_minutes", "only_passing",
          ].contains(key)
        }) else {
        raise @domain.BadRequest(message="invalid merge queue option")
      }
      let defaults = @collaboration.default_merge_queue_policy()
      let merge_method = match options.get("merge_method") {
        Some(String(value)) => value
        None => defaults.merge_method
        _ => raise @domain.BadRequest(message="merge_method must be a string")
      }
      let only_passing = match options.get("only_passing") {
        Some(True) => true
        Some(False) => false
        None => defaults.only_passing
        _ => raise @domain.BadRequest(message="only_passing must be a boolean")
      }
      Some({
        merge_method,
        only_passing,
        build_concurrency: queue_number(
          options,
          "build_concurrency",
          defaults.build_concurrency,
        ),
        timeout_minutes: queue_number(
          options,
          "timeout_minutes",
          defaults.timeout_minutes,
        ),
        minimum_batch: queue_number(
          options,
          "minimum_batch",
          defaults.minimum_batch,
        ),
        maximum_batch: queue_number(
          options,
          "maximum_batch",
          defaults.maximum_batch,
        ),
        batch_wait_minutes: queue_number(
          options,
          "batch_wait_minutes",
          defaults.batch_wait_minutes,
        ),
      })
    }
    _ =>
      raise @domain.BadRequest(
        message="merge_queue must be a boolean or an options object",
      )
  }
  (approvals, self_approval is True, checks, queue)
}

///|
fn queue_number(
  options : Map[String, Json],
  key : String,
  fallback : Int64,
) -> Int64 raise {
  match options.get(key) {
    None => fallback
    Some(String(value)) => {
      let number = @string.parse_int64(value) catch {
        _ =>
          raise @domain.BadRequest(message=key + " must be a positive integer")
      }
      guard number > 0L else {
        raise @domain.BadRequest(message=key + " must be a positive integer")
      }
      number
    }
    Some(Number(number, ..)) if number >= 1.0 &&
      number <= 1440.0 &&
      number == number.to_int64().to_double() => number.to_int64()
    _ => raise @domain.BadRequest(message=key + " must be a positive integer")
  }
}

///|
pub fn merge_queue_json(
  branch : String,
  items : Array[@collaboration.MergeQueueItem],
) -> Json {
  {
    "branch": branch,
    "items": items.map(item => {
      let json : Json = {
        "id": item.id.to_string(),
        "number": item.number.to_string(),
        "title": item.title,
        "state": item.state,
        "candidate_sha": item.candidate_sha,
        "run_numbers": item.run_numbers.map(number => number.to_string()),
      }
      json
    }),
  }
}
