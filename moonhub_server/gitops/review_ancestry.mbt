///|
// One cache per request. Both endpoints must name raw commit objects before
// enumerating any saved contexts.
pub struct ReviewAncestry {
  dir : String
  known : Map[(String, String), Bool]
}

///|
pub async fn review_ancestry(
  dir : String,
  base : String,
  head : String,
) -> ReviewAncestry? {
  let types = merge_git(
    dir,
    [
      "--no-replace-objects", "cat-file", "--batch-check=%(objectname) %(objecttype)",
    ],
    input="\{base}\n\{head}\n",
  )
  if types != "\{base} commit\n\{head} commit\n" {
    return None
  }
  Some({ dir, known: Map([]), })
}

///|
// With exactly one negative revision, --ancestry-path lists the descendants
// of that endpoint reachable from any tip. A truncated list proves positives
// only. Resolve remaining pairs exactly, propagating Git errors.
async fn ReviewAncestry::probe(
  self : ReviewAncestry,
  endpoint : String,
  tips : Array[String],
) -> Unit {
  let pending = Set::from_array(
    tips.filter(tip => !self.known.contains((endpoint, tip))),
  )
  if pending.contains(endpoint) {
    pending.remove(endpoint)
    self.known[(endpoint, endpoint)] = true
  }
  if pending.is_empty() {
    return
  }
  let output = merge_git(
    self.dir,
    [
      "--no-replace-objects",
      "rev-list",
      "--ancestry-path",
      "--max-count=4097",
      "^" + endpoint,
      ..pending.to_array(),
      "--",
    ],
  )
  let lines = split_lines(output)
  for tip in lines {
    if pending.contains(tip) {
      pending.remove(tip)
      self.known[(endpoint, tip)] = true
    }
  }
  for tip in pending {
    self.known[(endpoint, tip)] = lines.length() >= 4097 &&
      is_ancestor(self.dir, endpoint, tip)
  }
}

///|
pub async fn ReviewAncestry::find_range(
  self : ReviewAncestry,
  base : String,
  head : String,
  page : Array[Revision],
) -> Revision? {
  fn matches(sha : String, r : Revision) -> Bool {
    self.known[(sha, r.source_sha)] &&
    !self.known[(sha, r.base_sha)] &&
    !self.known[(sha, r.target_sha)]
  }
  let candidates = page.filter(r => r.source_sha != head)
  self.probe(
    head,
    candidates.map(r => [r.source_sha, r.base_sha, r.target_sha]).flatten(),
  )
  let possible = page.filter(r => r.source_sha == head || matches(head, r))
  self.probe(
    base,
    possible
    .filter(r => r.base_sha != base)
    .map(r => [r.source_sha, r.base_sha, r.target_sha])
    .flatten(),
  )
  possible.iter().find_first(r => r.base_sha == base || matches(base, r))
}
