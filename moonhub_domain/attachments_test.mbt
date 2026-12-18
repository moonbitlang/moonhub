///|
test "only supported image types use the lower upload limit" {
  for
    media in [
      "image/png", "image/jpeg", "image/gif", "image/webp", "image/svg+xml", "",
      "text/plain",
    ] {
    let image = media != "image/svg+xml" && media.has_prefix("image/")
    assert_eq(@moonhub_domain.is_supported_image(media), image)
    let limit = if image { 5242880L } else { 26214400L }
    assert_false(@moonhub_domain.valid_attachment_size(media, 0L))
    assert_true(@moonhub_domain.valid_attachment_size(media, 1L))
    assert_true(@moonhub_domain.valid_attachment_size(media, limit))
    assert_false(@moonhub_domain.valid_attachment_size(media, limit + 1L))
  }
  assert_eq(@moonhub_domain.MAX_MARKDOWN_SOURCE_BYTES, 16777216)
}
