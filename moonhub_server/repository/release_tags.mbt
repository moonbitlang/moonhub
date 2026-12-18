///|
priv enum RefPhase {
  Prepared
  Committed
  Aborted
}

///|
fn ref_phase(key : String, phase : String) -> RefPhase? raise {
  guard key.length() == 32 &&
    key.iter().all(ch => ch.is_ascii_digit() || (ch >= 'a' && ch <= 'f')) else {
    raise @domain.BadRequest(message="invalid push transaction")
  }
  match phase {
    "preparing" => None
    "prepared" => Some(Prepared)
    "committed" => Some(Committed)
    "aborted" => Some(Aborted)
    _ => raise @domain.BadRequest(message="invalid reference transaction phase")
  }
}

///|
fn RefPhase::intent_state(self : RefPhase) -> String {
  match self {
    Prepared => "prepared"
    Committed => "ready"
    Aborted => "aborted"
  }
}

///|
priv struct BranchName(String)

///|
priv struct TagName(String)

///|
priv struct GitObjectId(String)

///|
priv enum GitRef {
  Branch(BranchName)
  Tag(TagName)
}

///|
priv enum RefChange {
  Create(GitObjectId)
  Update(GitObjectId, GitObjectId)
  Delete(GitObjectId)
}

///|
priv struct RefUpdate {
  reference : GitRef
  change : RefChange
}

///|
fn GitRef::full_name(self : GitRef) -> String {
  match self {
    Branch(name) => "refs/heads/" + name.0
    Tag(name) => "refs/tags/" + name.0
  }
}

///|
fn RefChange::object_ids(self : RefChange) -> (String, String) {
  match self {
    Create(next) => ("0".repeat(next.0.length()), next.0)
    Update(old, next) => (old.0, next.0)
    Delete(old) => (old.0, "0".repeat(old.0.length()))
  }
}

///|
fn parse_ref_change(old : String, next : String) -> Result[RefChange?, Unit] {
  guard @gitops.valid_commit_sha(old) &&
    @gitops.valid_commit_sha(next) &&
    old.length() == next.length() else {
    return Err(())
  }
  if old == next {
    Ok(None)
  } else if old.iter().all(ch => ch == '0') {
    Ok(Some(Create(GitObjectId(next))))
  } else if next.iter().all(ch => ch == '0') {
    Ok(Some(Delete(GitObjectId(old))))
  } else {
    Ok(Some(Update(GitObjectId(old), GitObjectId(next))))
  }
}

///|
// Publication seals a tag for every managed writer, including deploy keys.
// Preserve tag authorization precedence over malformed lines in the batch.
async fn parse_ref_updates(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  phase : RefPhase,
  updates : String,
) -> Array[RefUpdate] {
  let batch = []
  let mut invalid = false
  let mut invalid_noop = false
  for line in @domain.split_lines(updates) {
    let fields = line.split(" ").map(p => p.to_owned()).collect()
    guard fields is [old, next, name] else {
      invalid = true
      continue
    }
    let reference : GitRef = if name.strip_prefix("refs/heads/") is Some(branch) {
      guard !branch.is_empty() else {
        invalid = true
        continue
      }
      Branch(BranchName(branch.to_owned()))
    } else if name.strip_prefix("refs/tags/") is Some(tag) {
      guard !tag.is_empty() else {
        invalid = true
        continue
      }
      Tag(TagName(tag.to_owned()))
    } else {
      continue
    }
    if phase is Prepared && old != next && reference is Tag(tag) {
      guard tx.query_opt(
          "SELECT id FROM repository_release WHERE repository_id=? AND tag=? AND draft=0 AND deleted=0",
          params=[repository_id, tag.0],
        )
        is None else {
        raise @domain.Forbidden(message="published release tags are immutable")
      }
    }
    match parse_ref_change(old, next) {
      Err(_) => if old == next { invalid_noop = true } else { invalid = true }
      Ok(None) => ()
      Ok(Some(change)) => batch.push({ reference, change, })
    }
  }
  if invalid {
    raise @domain.BadRequest(message="invalid ref update")
  }
  if invalid_noop {
    raise @domain.BadRequest(message="invalid ref object IDs")
  }
  batch
}

///|
test "ref changes round trip both Git object formats" {
  for width in [40, 64] {
    let zero = "0".repeat(width)
    let a = "a".repeat(width)
    let b = "b".repeat(width)
    assert_true(parse_ref_change(zero, a) is Ok(Some(Create(_))))
    assert_true(parse_ref_change(a, b) is Ok(Some(Update(_, _))))
    assert_true(parse_ref_change(a, zero) is Ok(Some(Delete(_))))
    for (old, next) in [(zero, a), (a, b), (b, zero)] {
      guard parse_ref_change(old, next) is Ok(Some(change)) else {
        fail("missing update")
      }
      let (before, after) = change.object_ids()
      assert_eq(before, old)
      assert_eq(after, next)
    }
    assert_true(parse_ref_change(a, a) is Ok(None))
    assert_true(parse_ref_change(zero, zero) is Ok(None))
    assert_true(parse_ref_change(a, "x".repeat(width)) is Err(_))
  }
  assert_true(parse_ref_change("a".repeat(40), "b".repeat(64)) is Err(_))
}
