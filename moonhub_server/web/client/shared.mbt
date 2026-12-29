///|
#export_name("isSupportedImage")
pub fn is_supported_image(media_type : String) -> Bool {
  @domain.is_supported_image(media_type)
}

///|
#export_name("attachmentByteLimit")
pub fn attachment_byte_limit(media_type : String) -> Int32 {
  @domain.attachment_byte_limit(media_type)
}

///|
#export_name("diffProtocolVersion")
pub fn diff_protocol_version() -> String {
  @diff_protocol.protocol_version
}

///|
#export_name("defaultContextLines")
pub fn default_context_lines() -> Int32 {
  @diff_protocol.context_lines
}

///|
#export_name("maxContextLines")
pub fn max_context_lines() -> Int32 {
  @diff_protocol.line_limit
}

///|
#export_name("maxInlineLines")
pub fn max_inline_lines() -> Int32 {
  @diff_protocol.MAX_INLINE_LINES
}

///|
/// File.size is a JS number and can exceed Int32 before validation.
#export_name("validAttachmentSize")
pub fn valid_attachment_size(media_type : String, size : Double) -> Bool {
  size > 0.0 &&
  size <= @domain.MAX_ATTACHMENT_BYTES.to_double() &&
  @domain.valid_attachment_size(media_type, size.to_int64())
}

///|
#export_name("validRepoPath")
pub fn valid_repo_path(path : String) -> Bool {
  @domain.valid_repo_path(path)
}
