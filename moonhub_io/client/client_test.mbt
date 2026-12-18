///|
test "authority and transport policy" {
  @client.validate_origin("https://example.com:443", false)
  @client.validate_origin("http://localhost", true)
  @client.validate_origin("https://[::1]", false)
  @client.validate_origin("https://[2001:db8::1]:65535", false)
  for
    server in [
      "https://host\\path", "https://:443", "https://[]", "https://[invalid]", "https://[::1]junk",
      "https://host:", "https://host:0", "https://host:65536", "https://host:port",
      "https://host:123:456", "https://[::1]:-1", "https://", "https://example.org/",
      "http://localhost", "https://token@example.com", "https://a b", "https://host#fragment",
      "https://host?query",
    ] {
    try @client.validate_origin(server, false) catch {
      _ => ()
    } noraise {
      _ => fail(server)
    }
  }
}

///|
async test "bounded reads accept the limit and reject overflow" {
  for limit in [0, 2, 3] {
    let input = @io.MemoryReader(writer => writer.write(b"abc"))
    defer input.close()
    let value = @client.read_limited(input, limit)
    assert_eq(value, if limit == 3 { Some(b"abc") } else { None })
  }
}
