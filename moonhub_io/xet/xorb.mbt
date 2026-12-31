///|
/// Maximum uncompressed payload inside one immutable Xorb container (64 MiB).
pub let max_xorb_raw_bytes : Int32 = 67108864

///|
/// Maximum chunks in one Xorb container.
pub let max_xorb_chunks : Int32 = 8192

///|
let xorb_magic : Bytes = b"MXB1"

///|
let xorb_entry_bytes : Int32 = 45

///|
#derive(Eq, Debug)
pub(all) enum ChunkCodec {
  Raw
  Lz4
}

///|
pub fn ChunkCodec::to_code(self : ChunkCodec) -> Byte {
  match self {
    Raw => b'\x00'
    Lz4 => b'\x01'
  }
}

///|
pub fn ChunkCodec::from_code(code : Byte) -> ChunkCodec raise XetCodecError {
  match code {
    b'\x00' => Raw
    b'\x01' => Lz4
    _ => raise InvalidXorb("unknown chunk codec byte")
  }
}

///|
pub fn ChunkCodec::to_name(self : ChunkCodec) -> String {
  match self {
    Raw => "raw"
    Lz4 => "lz4"
  }
}

///|
pub fn ChunkCodec::from_name(name : String) -> ChunkCodec raise XetCodecError {
  match name {
    "raw" => Raw
    "lz4" => Lz4
    _ => raise InvalidXorb("unknown chunk codec name: \{name}")
  }
}

///|
#derive(Eq, Debug)
pub(all) struct XorbChunkEntry {
  chunk_hash : String
  chunk_index : Int32
  codec : ChunkCodec
  byte_offset : Int32
  stored_len : Int32
  raw_len : Int32
}

///|
#derive(Eq, Debug)
pub(all) struct BuiltXorb {
  xorb_oid : String
  data : Bytes
  raw_bytes : Int32
  entries : Array[XorbChunkEntry]
}

///|
priv struct PendingChunk {
  hash_bytes : Bytes
  hash_hex : String
  codec : ChunkCodec
  stored : Bytes
  raw_len : Int32
}

///|
/// Accumulates chunks (compressed individually with LZ4 when beneficial) into
/// an immutable `MXB1` Xorb container with a byte-offset header for HTTP Range reads.
struct XorbBuilder {
  max_raw_bytes : Int32
  chunks : Array[PendingChunk]
  seen : Map[String, Int32]
  mut total_raw_bytes : Int32
  mut total_stored_bytes : Int32
}

///|
pub fn XorbBuilder::new(
  max_raw_bytes~ : Int32 = max_xorb_raw_bytes,
) -> XorbBuilder {
  {
    max_raw_bytes,
    chunks: [],
    seen: Map([]),
    total_raw_bytes: 0,
    total_stored_bytes: 0,
  }
}

///|
pub fn XorbBuilder::is_empty(self : XorbBuilder) -> Bool {
  self.chunks.is_empty()
}

///|
pub fn XorbBuilder::raw_bytes(self : XorbBuilder) -> Int32 {
  self.total_raw_bytes
}

///|
pub fn XorbBuilder::can_fit(self : XorbBuilder, raw_len : Int32) -> Bool {
  self.chunks.length() < max_xorb_chunks &&
  (
    self.chunks.is_empty() ||
    self.total_raw_bytes + raw_len <= self.max_raw_bytes
  )
}

///|
pub fn XorbBuilder::contains(self : XorbBuilder, chunk_hash : String) -> Bool {
  self.seen.contains(chunk_hash)
}

///|
/// Add a chunk to the pending Xorb (deduplicating identical chunks within the
/// same Xorb). Returns the chunk index inside this Xorb.
pub fn XorbBuilder::add_chunk(
  self : XorbBuilder,
  raw : BytesView,
  hash_hex? : String,
) -> Int32 raise XetCodecError {
  let raw_len = raw.length()
  guard raw_len > 0 && raw_len <= default_max_chunk_size * 4 else {
    raise SizeLimitExceeded("chunk length out of bounds")
  }
  let (h_bytes, h_hex) = match hash_hex {
    Some(h) => (hex_to_bytes32(h), h)
    None => {
      let b = sha256_bytes(raw)
      (b, bytes_to_hex(b[:]))
    }
  }
  if self.seen.get(h_hex) is Some(idx) {
    return idx
  }
  guard self.can_fit(raw_len) else {
    raise SizeLimitExceeded("Xorb raw size or chunk limit exceeded")
  }
  let compressed = lz4_compress(raw)
  let (codec, stored) = if compressed.length() + 4 < raw_len {
    (Lz4, compressed)
  } else {
    (Raw, raw.to_owned())
  }
  let idx = self.chunks.length()
  self.seen[h_hex] = idx
  self.chunks.push({
    hash_bytes: h_bytes,
    hash_hex: h_hex,
    codec,
    stored,
    raw_len,
  })
  self.total_raw_bytes += raw_len
  self.total_stored_bytes += stored.length()
  idx
}

///|
fn write_u32_le(buf : @buffer.Buffer, v : Int32) -> Unit {
  let u = v.reinterpret_as_uint()
  buf.write_byte((u & 0xffU).to_byte())
  buf.write_byte(((u >> 8) & 0xffU).to_byte())
  buf.write_byte(((u >> 16) & 0xffU).to_byte())
  buf.write_byte(((u >> 24) & 0xffU).to_byte())
}

///|
pub fn XorbBuilder::build(self : XorbBuilder) -> BuiltXorb raise XetCodecError {
  let count = self.chunks.length()
  guard count > 0 else { raise InvalidXorb("cannot build empty Xorb") }
  let header_len = 8 + count * xorb_entry_bytes
  let buf = Buffer(capacity=header_len + self.total_stored_bytes)
  buf.write_bytesview(xorb_magic)
  write_u32_le(buf, count)
  let entries : Array[XorbChunkEntry] = []
  let mut data_offset = header_len
  for i = 0; i < count; i = i + 1 {
    let ch = self.chunks[i]
    let stored_len = ch.stored.length()
    buf.write_bytesview(ch.hash_bytes)
    buf.write_byte(ch.codec.to_code())
    write_u32_le(buf, data_offset)
    write_u32_le(buf, stored_len)
    write_u32_le(buf, ch.raw_len)
    entries.push({
      chunk_hash: ch.hash_hex,
      chunk_index: i,
      codec: ch.codec,
      byte_offset: data_offset,
      stored_len,
      raw_len: ch.raw_len,
    })
    data_offset += stored_len
  }
  for ch in self.chunks {
    buf.write_bytesview(ch.stored)
  }
  let data = buf.to_bytes()
  let xorb_oid = sha256_hex(data[:])
  { xorb_oid, data, raw_bytes: self.total_raw_bytes, entries, }
}

///|
/// Parse and validate an `MXB1` Xorb binary header.
pub fn parse_xorb_header(
  data : BytesView,
) -> Array[XorbChunkEntry] raise XetCodecError {
  guard data.length() >= 8 else {
    raise InvalidXorb("Xorb shorter than header")
  }
  guard data[0] == b'M' && data[1] == b'X' && data[2] == b'B' && data[3] == b'1' else {
    raise InvalidXorb("invalid Xorb magic")
  }
  let count_u = read_u32_le(data, 4)
  guard count_u > 0U && count_u <= max_xorb_chunks.reinterpret_as_uint() else {
    raise InvalidXorb("invalid Xorb chunk count")
  }
  let count = count_u.reinterpret_as_int()
  let header_len = 8 + count * xorb_entry_bytes
  guard data.length() >= header_len else {
    raise InvalidXorb("truncated Xorb index table")
  }
  let entries : Array[XorbChunkEntry] = []
  let mut expected_offset = header_len
  let mut total_raw = 0
  for i = 0; i < count; i = i + 1 {
    let base = 8 + i * xorb_entry_bytes
    let chunk_hash = bytes_to_hex(data[base:base + 32])
    let codec = ChunkCodec::from_code(data[base + 32])
    let byte_offset = read_u32_le(data, base + 33).reinterpret_as_int()
    let stored_len = read_u32_le(data, base + 37).reinterpret_as_int()
    let raw_len = read_u32_le(data, base + 41).reinterpret_as_int()
    guard byte_offset == expected_offset &&
      stored_len > 0 &&
      raw_len > 0 &&
      raw_len <= default_max_chunk_size * 4 &&
      byte_offset + stored_len <= data.length() else {
      raise InvalidXorb("invalid chunk range in Xorb header")
    }
    total_raw += raw_len
    guard total_raw <= max_xorb_raw_bytes else {
      raise SizeLimitExceeded("Xorb exceeds 64 MiB uncompressed limit")
    }
    entries.push({
      chunk_hash,
      chunk_index: i,
      codec,
      byte_offset,
      stored_len,
      raw_len,
    })
    expected_offset += stored_len
  }
  guard expected_offset == data.length() else {
    raise InvalidXorb("trailing bytes after Xorb payload")
  }
  entries
}

///|
/// Decode one chunk payload and verify its SHA-256 matches `expected_hash`.
pub fn decode_verified_chunk(
  stored : BytesView,
  codec : ChunkCodec,
  raw_len : Int32,
  expected_hash : String,
) -> Bytes raise XetCodecError {
  let raw = match codec {
    Raw => {
      guard stored.length() == raw_len else {
        raise InvalidXorb("raw chunk length mismatch")
      }
      stored.to_owned()
    }
    Lz4 => lz4_decompress(stored, raw_len)
  }
  let actual = sha256_hex(raw[:])
  guard actual == expected_hash else {
    raise ChunkDigestMismatch("expected \{expected_hash}, got \{actual}")
  }
  raw
}

///|
/// Fully verify a complete Xorb payload: checks overall `xorb_oid`, header
/// structure, and decompresses & SHA-256 verifies every chunk inside.
pub fn verify_xorb(
  expected_xorb_oid : String,
  data : BytesView,
) -> Array[XorbChunkEntry] raise XetCodecError {
  guard valid_sha256_hex(expected_xorb_oid) else {
    raise InvalidHash("invalid xorb_oid")
  }
  let actual_oid = sha256_hex(data)
  guard actual_oid == expected_xorb_oid else {
    raise ChunkDigestMismatch(
      "xorb_oid mismatch: expected \{expected_xorb_oid}, got \{actual_oid}",
    )
  }
  let entries = parse_xorb_header(data)
  for entry in entries {
    let slice = data[entry.byte_offset:entry.byte_offset + entry.stored_len]
    ignore(
      decode_verified_chunk(slice, entry.codec, entry.raw_len, entry.chunk_hash),
    )
  }
  entries
}
