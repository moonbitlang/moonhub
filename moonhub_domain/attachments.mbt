///|
pub const MAX_IMAGE_BYTES : Int32 = 5_242_880

///|
pub const MAX_ATTACHMENT_BYTES : Int32 = 26_214_400

///|
pub const MAX_MARKDOWN_SOURCE_BYTES : Int32 = 16_777_216

///|
pub fn is_supported_image(media_type : String) -> Bool {
  match media_type {
    "image/png" | "image/jpeg" | "image/gif" | "image/webp" => true
    _ => false
  }
}

///|
pub fn attachment_byte_limit(media_type : String) -> Int32 {
  if is_supported_image(media_type) {
    MAX_IMAGE_BYTES
  } else {
    MAX_ATTACHMENT_BYTES
  }
}

///|
pub fn valid_attachment_size(media_type : String, size : Int64) -> Bool {
  size > 0L && size <= attachment_byte_limit(media_type).to_int64()
}
