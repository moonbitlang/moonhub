///|
pub let reorder_notice : String = "Top-level declarations are reordered; fragment diffs remain paired by declaration identity."

///|
/// Return indices into the original identity table. Keep invisible matches as
/// anchors until ordering is complete. Invalid tables retain storage order.
pub fn semantic_display_order(
  kinds : Array[String],
  old_order : Array[Int32],
  new_order : Array[Int32],
) -> Array[Int32] {
  let count = kinds.length()
  let original = Array::makei(count, i => i)
  let positions = Array::make(count, -1)
  let seen = Array::make(count, false)
  for position, id in new_order {
    guard id >= 0 &&
      id < count &&
      positions[id] == -1 &&
      kinds[id] is ("matched" | "inserted") else {
      return original
    }
    positions[id] = position
  }
  // Each slot holds deletions immediately before that new-side position.
  let slots : Array[Array[Int32]] = Array::makei(new_order.length() + 1, _ => [])
  let leading = []
  let mut slot = 0
  for id in old_order {
    guard id >= 0 && id < count && !seen[id] else { return original }
    seen[id] = true
    match kinds[id] {
      "matched" => {
        let position = positions[id]
        guard position >= 0 else { return original }
        if slot == 0 {
          slots[position].append(leading)
        }
        slot = position + 1
      }
      "deleted" =>
        if slot == 0 {
          leading.push(id)
        } else {
          slots[slot].push(id)
        }
      _ => return original
    }
  }
  if slot == 0 {
    slots[0].append(leading)
  }
  for id, kind in kinds {
    if !seen[id] && !(kind == "inserted" && positions[id] >= 0) {
      return original
    }
  }
  let result = []
  for i, id in new_order {
    result.append(slots[i])
    result.push(id)
  }
  result.append(slots[new_order.length()])
  result
}

///|
pub fn Document::display_sections(self : Document) -> Array[Section] {
  let sections = if self.kind == "top_level" {
    semantic_display_order(
      self.sections.map(s => s.kind),
      self.old_order,
      self.new_order,
    ).map(i => self.sections[i])
  } else {
    self.sections
  }
  sections.filter(s => !s.hunks.is_empty() || !s.fallbacks.is_empty())
}
