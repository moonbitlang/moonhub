///|
pub fn optional_id(value : Int64?) -> @v1.Nullable[@v1.ResourceId] raise {
  Nullable(value.map(@v1.ResourceId::new))
}

///|
pub fn nonempty(value : String) -> String? {
  if value.is_empty() {
    None
  } else {
    Some(value)
  }
}

///|
pub fn timestamp(value : String) -> String {
  if value.length() == 19 && value[10] == ' ' {
    value.replace_all(old=" ", new="T") + "Z"
  } else {
    value
  }
}

///|
pub fn[A, B] page(
  rows : Array[A],
  convert : (A) -> B raise,
) -> @v1.PageResponse[B] raise {
  {
    items: rows[:Int32::min(50, rows.length())].map(convert),
    has_more: rows.length() > 50,
  }
}
