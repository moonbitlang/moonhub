///|
#derive(Eq, Debug)
pub(all) enum Patch[T] {
  Unchanged
  Clear
  Set(T)
}

///|
pub fn[T : @json.FromJson] Patch::read(
  fields : Map[String, Json],
  key : String,
) -> Patch[T] raise @json.JsonDecodeError {
  match fields.get(key) {
    None => Unchanged
    Some(Null) => Clear
    Some(value) => Set(@json.from_json(value))
  }
}

///|
pub fn[T : ToJson] Patch::write(
  self : Patch[T],
  fields : Map[String, Json],
  key : String,
) -> Unit {
  match self {
    Unchanged => fields.remove(key)
    Clear => fields[key] = Json::null()
    Set(value) => fields[key] = ToJson::to_json(value)
  }
}

///|
pub fn[T] Patch::apply(self : Patch[T], current : T?) -> T? {
  match self {
    Unchanged => current
    Clear => None
    Set(value) => Some(value)
  }
}

///|
test "partial updates distinguish omission, null and a replacement" {
  let keep : Patch[Int32] = Unchanged
  let clear : Patch[Int32] = Clear
  assert_eq(keep.apply(Some(1)), Some(1))
  assert_eq(keep.apply(None), None)
  assert_eq(clear.apply(Some(1)), None)
  assert_eq(clear.apply(None), None)
  assert_eq(Patch::Set(2).apply(Some(1)), Some(2))
  assert_eq(Patch::Set(2).apply(None), Some(2))
}
