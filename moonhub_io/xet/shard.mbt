///|
/// Location of one deduplicated chunk inside an immutable Xorb.
#derive(Eq, Debug)
pub(all) struct ChunkLocation {
  chunk_hash : String
  xorb_oid : String
  chunk_index : Int32
  byte_offset : Int32
  stored_len : Int32
  raw_len : Int32
  codec : ChunkCodec
}

///|
/// One chunk slice relative to a coalesced Xorb HTTP Range payload.
#derive(Eq, Debug)
pub(all) struct TermChunk {
  chunk_hash : String
  offset_in_range : Int32
  stored_len : Int32
  raw_len : Int32
  codec : ChunkCodec
}

///|
/// A contiguous range of chunks inside one Xorb fetched with a single HTTP Range request.
#derive(Eq, Debug)
pub(all) struct ReconstructionTerm {
  xorb_oid : String
  chunk_start : Int32
  chunk_end : Int32
  byte_offset : Int32
  byte_length : Int32
  raw_length : Int32
  chunks : Array[TermChunk]
}

///|
/// Coalesce an ordered list of chunk locations into minimal contiguous Xorb Range terms.
pub fn coalesce_reconstruction_terms(
  chunks : Array[ChunkLocation],
) -> Array[ReconstructionTerm] {
  let terms : Array[ReconstructionTerm] = []
  let mut i = 0
  let n = chunks.length()
  while i < n {
    let first = chunks[i]
    let xorb_oid = first.xorb_oid
    let start_offset = first.byte_offset
    let chunk_start = first.chunk_index
    let mut chunk_end = first.chunk_index + 1
    let mut byte_length = first.stored_len
    let mut raw_length = first.raw_len
    let group : Array[TermChunk] = [
      {
        chunk_hash: first.chunk_hash,
        offset_in_range: 0,
        stored_len: first.stored_len,
        raw_len: first.raw_len,
        codec: first.codec,
      },
    ]
    let mut j = i + 1
    while j < n {
      let next = chunks[j]
      if next.xorb_oid == xorb_oid &&
        next.byte_offset == start_offset + byte_length &&
        byte_length + next.stored_len <= max_xorb_raw_bytes {
        group.push({
          chunk_hash: next.chunk_hash,
          offset_in_range: byte_length,
          stored_len: next.stored_len,
          raw_len: next.raw_len,
          codec: next.codec,
        })
        byte_length += next.stored_len
        raw_length += next.raw_len
        if next.chunk_index + 1 > chunk_end {
          chunk_end = next.chunk_index + 1
        }
        j += 1
      } else {
        break
      }
    }
    terms.push({
      xorb_oid,
      chunk_start,
      chunk_end,
      byte_offset: start_offset,
      byte_length,
      raw_length,
      chunks: group,
    })
    i = j
  }
  terms
}

///|
/// Decode and verify every chunk inside a fetched Xorb byte range, invoking
/// `emit` in exact chunk order without holding the full file in memory.
pub fn decode_term_range(
  range_bytes : BytesView,
  term : ReconstructionTerm,
  emit : (Bytes) -> Unit raise,
) -> Unit raise {
  guard range_bytes.length() == term.byte_length else {
    raise InvalidXorb(
      "range length mismatch: expected \{term.byte_length}, got \{range_bytes.length()}",
    )
  }
  for ch in term.chunks {
    guard ch.offset_in_range >= 0 &&
      ch.offset_in_range + ch.stored_len <= range_bytes.length() else {
      raise InvalidXorb("chunk slice exceeds fetched range")
    }
    let slice = range_bytes[ch.offset_in_range:ch.offset_in_range +
      ch.stored_len]
    let raw = decode_verified_chunk(slice, ch.codec, ch.raw_len, ch.chunk_hash)
    emit(raw)
  }
}

///|
fn ReconstructionTerm::to_json_value(self : ReconstructionTerm) -> Json {
  let chunks_json = self.chunks.map(c => {
    (
      {
        "chunk_hash": c.chunk_hash,
        "offset_in_range": c.offset_in_range,
        "stored_len": c.stored_len,
        "raw_len": c.raw_len,
        "codec": c.codec.to_name(),
      } : Json)
  })
  {
    "xorb_oid": self.xorb_oid,
    "chunk_start": self.chunk_start,
    "chunk_end": self.chunk_end,
    "byte_offset": self.byte_offset,
    "byte_length": self.byte_length,
    "raw_length": self.raw_length,
    "chunks": Json::array(chunks_json),
  }
}

///|
fn parse_int_field(
  obj : Map[String, Json],
  key : String,
) -> Int32 raise XetCodecError {
  match obj.get(key) {
    Some(Number(n, ..)) if n >= 0.0 && n <= 2147483647.0 && n.floor() == n =>
      n.to_int()
    _ => raise InvalidXorb("invalid integer field \{key}")
  }
}

///|
fn ReconstructionTerm::from_json_value(
  value : Json,
) -> ReconstructionTerm raise XetCodecError {
  guard value is Object(obj) &&
    obj.get("xorb_oid") is Some(String(xorb_oid)) &&
    valid_sha256_hex(xorb_oid) &&
    obj.get("chunks") is Some(Array(raw_chunks)) else {
    raise InvalidXorb("invalid reconstruction term")
  }
  let chunk_start = parse_int_field(obj, "chunk_start")
  let chunk_end = parse_int_field(obj, "chunk_end")
  let byte_offset = parse_int_field(obj, "byte_offset")
  let byte_length = parse_int_field(obj, "byte_length")
  let raw_length = parse_int_field(obj, "raw_length")
  let chunks : Array[TermChunk] = []
  for item in raw_chunks {
    guard item is Object(c) &&
      c.get("chunk_hash") is Some(String(chunk_hash)) &&
      valid_sha256_hex(chunk_hash) &&
      c.get("codec") is Some(String(codec_name)) else {
      raise InvalidXorb("invalid term chunk entry")
    }
    chunks.push({
      chunk_hash,
      offset_in_range: parse_int_field(c, "offset_in_range"),
      stored_len: parse_int_field(c, "stored_len"),
      raw_len: parse_int_field(c, "raw_len"),
      codec: ChunkCodec::from_name(codec_name),
    })
  }
  {
    xorb_oid,
    chunk_start,
    chunk_end,
    byte_offset,
    byte_length,
    raw_length,
    chunks,
  }
}

///|
pub impl @json.ToJson for ReconstructionTerm with fn to_json(self) {
  self.to_json_value()
}

///|
pub impl @json.FromJson for ReconstructionTerm with fn from_json(value, path) {
  ReconstructionTerm::from_json_value(value) catch {
    InvalidHash(msg)
    | CorruptLz4(msg)
    | InvalidXorb(msg)
    | ChunkDigestMismatch(msg)
    | SizeLimitExceeded(msg) => raise @json.JsonDecodeError((path, msg))
  }
}
