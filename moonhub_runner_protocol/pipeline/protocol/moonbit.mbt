///|
#derive(Eq, Debug)
pub struct MoonBitVersion(String)

///|
// Versions are used both as installer arguments and in download paths.
pub fn MoonBitVersion::parse(version : String) -> MoonBitVersion? {
  guard ["latest", "nightly", "pre-release"].contains(version) ||
    (
      version.length() <= 128 &&
      version.get_char(0) is Some(first) &&
      first.is_ascii_digit() &&
      !version.contains("..") &&
      version
      .iter()
      .all(ch => {
        ch.is_ascii_alphabetic() ||
        ch.is_ascii_digit() ||
        ch == '.' ||
        ch == '+' ||
        ch == '-'
      }) &&
      version.get_char(version.length() - 1) is Some(last) &&
      (last.is_ascii_alphabetic() || last.is_ascii_digit())
    ) else {
    return None
  }
  Some(MoonBitVersion(version))
}

///|
pub impl ToJson for MoonBitVersion with fn to_json(self) {
  Json::string(self.0)
}

///|
pub impl @json.FromJson for MoonBitVersion with fn from_json(json, path) {
  guard json is String(value) && MoonBitVersion::parse(value) is Some(version) else {
    raise path.error("invalid MoonBit version")
  }
  version
}
