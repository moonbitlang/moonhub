///|
priv struct StdinBuffer {
  buf : Array[Byte]
  mut pos : Int32
}

///|
fn StdinBuffer::new() -> StdinBuffer {
  { buf: [], pos: 0, }
}

///|
async fn StdinBuffer::fill(self : StdinBuffer) -> Bool {
  if self.pos >= self.buf.length() {
    self.buf.clear()
    self.pos = 0
  } else if self.pos > 4096 {
    let remaining = self.buf[self.pos:].to_owned()
    self.buf.clear()
    self.buf.append(remaining)
    self.pos = 0
  }
  match @stdio.stdin.read_some(max_len=8192) {
    Some(chunk) => {
      self.buf.append(chunk.to_array())
      true
    }
    None => false
  }
}

///|
async fn StdinBuffer::read_header_line(self : StdinBuffer) -> String? {
  let line : Array[Byte] = []
  for ;; {
    while self.pos < self.buf.length() {
      let byte = self.buf[self.pos]
      self.pos += 1
      if byte == b'\n' {
        return Some(@utf8.decode(Bytes::from_array(line)))
      }
      guard line.length() < 32 else { fail("header line too long") }
      line.push(byte)
    }
    if !self.fill() {
      if line.is_empty() {
        return None
      }
      fail("truncated header line")
    }
  }
}

///|
async fn StdinBuffer::read_exact(self : StdinBuffer, length : Int32) -> Bytes {
  let out : Array[Byte] = []
  while out.length() < length {
    if self.pos < self.buf.length() {
      let available = self.buf.length() - self.pos
      let need = length - out.length()
      let take = if available < need { available } else { need }
      out.append(self.buf[self.pos:self.pos + take].to_owned())
      self.pos += take
    } else if !self.fill() {
      fail("unexpected EOF in request frame")
    }
  }
  Bytes::from_array(out)
}

///|
fn compute_payload(bytes : Bytes) -> Bytes {
  let response = try {
    let request : @protocol.Request = @json.from_json(
      @json.parse(@utf8.decode(bytes)),
    )
    @compute.compute(request)
  } catch {
    _ =>
      @protocol.Response::{
        protocol: @protocol.protocol_version,
        document: None,
        error: Some("invalid worker request"),
      }
  }
  let output = @utf8.encode(Json(response).stringify())
  if output.length() <= @protocol.result_limit {
    output
  } else {
    @utf8.encode(
      Json(@protocol.Response::{
        protocol: @protocol.protocol_version,
        document: None,
        error: Some("result limit exceeded"),
      }).stringify(),
    )
  }
}

///|
async fn serve_loop() -> Unit {
  let reader = StdinBuffer::new()
  for ;; {
    guard reader.read_header_line() is Some(header) else { return }
    let trimmed = header.trim()
    let length = @string.parse_int(trimmed) catch {
      _ => fail("invalid frame length")
    }
    guard length > 0 && length <= @protocol.request_limit else {
      fail("input limit exceeded")
    }
    let payload = reader.read_exact(length)
    let output = compute_payload(payload)
    let frame_header = @utf8.encode("\{output.length()}\n")
    @stdio.stdout.write(frame_header)
    @stdio.stdout.write(output)
  }
}

///|
async fn main {
  if @env.args().get(1) == Some("--serve") {
    serve_loop()
    return
  }
  let bytes : Array[Byte] = []
  while @stdio.stdin.read_some(max_len=8192) is Some(chunk) {
    guard bytes.length() + chunk.length() <= @protocol.request_limit else {
      @stdio.stdout.write(
        Json(@protocol.Response::{
          protocol: @protocol.protocol_version,
          document: None,
          error: Some("invalid worker request"),
        }).stringify(),
      )
      return
    }
    bytes.append(chunk.to_array())
  }
  @stdio.stdout.write(compute_payload(Bytes::from_array(bytes)))
}
