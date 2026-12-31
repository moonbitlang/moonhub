///|
pub let default_min_chunk_size : Int32 = 8192

///|
pub let default_avg_chunk_size : Int32 = 65536

///|
pub let default_max_chunk_size : Int32 = 131072

///|
/// Normalized FastCDC masks for avg = 64 KiB (2^16):
/// - `mask_s`: 17 bits set (normalizes cuts before avg size to reduce tiny chunks)
/// - `mask_l`: 15 bits set (accelerates cuts after avg size to reduce max-size hits)
let default_mask_s : UInt64 = 0x0000d90303530000UL

///|
let default_mask_l : UInt64 = 0x0000d90003530000UL

///|
/// Deterministic 256-entry 64-bit Gear table generated once via SplitMix64.
fn build_gear_table() -> FixedArray[UInt64] {
  let table = FixedArray::make(256, 0UL)
  let mut state = 0x5845545f46434443UL
  for i = 0; i < 256; i = i + 1 {
    state = state + 0x9e3779b97f4a7c15UL
    let mut z = state
    z = (z ^ (z >> 30)) * 0xbf58476d1ce4e5b9UL
    z = (z ^ (z >> 27)) * 0x94d049bb133111ebUL
    table[i] = z ^ (z >> 31)
  }
  table
}

///|
let gear_table : FixedArray[UInt64] = build_gear_table()

///|
#derive(Eq, Debug)
pub(all) struct ChunkSpan {
  offset : Int32
  length : Int32
  hash : String
}

///|
fn find_next_cut(
  data : BytesView,
  start : Int32,
  min_size : Int32,
  avg_size : Int32,
  max_size : Int32,
) -> Int32 {
  let remaining = data.length() - start
  if remaining <= min_size {
    return remaining
  }
  let limit = if remaining < max_size { remaining } else { max_size }
  let normal_size = if avg_size < limit { avg_size } else { limit }
  let mut fp = 0UL
  let mut i = min_size
  while i < normal_size {
    fp = (fp << 1) + gear_table[data[start + i].to_int()]
    if (fp & default_mask_s) == 0UL {
      return i + 1
    }
    i += 1
  }
  while i < limit {
    fp = (fp << 1) + gear_table[data[start + i].to_int()]
    if (fp & default_mask_l) == 0UL {
      return i + 1
    }
    i += 1
  }
  limit
}

///|
/// Chunk a byte buffer using Gearhash FastCDC (min 8 KiB, avg 64 KiB, max 128 KiB).
pub fn fastcdc_chunk_bytes(
  data : BytesView,
  min_size~ : Int32 = default_min_chunk_size,
  avg_size~ : Int32 = default_avg_chunk_size,
  max_size~ : Int32 = default_max_chunk_size,
) -> Array[ChunkSpan] {
  let chunks : Array[ChunkSpan] = []
  let mut offset = 0
  let len = data.length()
  while offset < len {
    let chunk_len = find_next_cut(data, offset, min_size, avg_size, max_size)
    let slice = data[offset:offset + chunk_len]
    chunks.push({ offset, length: chunk_len, hash: sha256_hex(slice), })
    offset += chunk_len
  }
  chunks
}

///|
/// Bounded-memory streaming Gearhash FastCDC chunker. Buffers at most
/// `max_chunk_size` bytes while emitting deterministic chunks identical to
/// `fastcdc_chunk_bytes`.
pub struct FastCdcStream {
  min_size : Int32
  avg_size : Int32
  max_size : Int32
  buf : @buffer.Buffer
  mut total_offset : Int64
}

///|
pub fn FastCdcStream::new(
  min_size~ : Int32 = default_min_chunk_size,
  avg_size~ : Int32 = default_avg_chunk_size,
  max_size~ : Int32 = default_max_chunk_size,
) -> FastCdcStream {
  {
    min_size,
    avg_size,
    max_size,
    buf: Buffer(capacity=max_size * 2),
    total_offset: 0L,
  }
}

///|
pub fn FastCdcStream::push(
  self : FastCdcStream,
  data : BytesView,
  on_chunk : (Int64, Bytes, String) -> Unit raise,
) -> Unit raise {
  if data.length() == 0 {
    return
  }
  self.buf.write_bytesview(data)
  if self.buf.length() < self.max_size {
    return
  }
  let all = self.buf.to_bytes()
  let mut offset = 0
  while all.length() - offset >= self.max_size {
    let cut = find_next_cut(
      all[:],
      offset,
      self.min_size,
      self.avg_size,
      self.max_size,
    )
    let chunk = all[offset:offset + cut].to_owned()
    let hash = sha256_hex(chunk[:])
    on_chunk(self.total_offset, chunk, hash)
    self.total_offset += cut.to_int64()
    offset += cut
  }
  self.buf.reset()
  if offset < all.length() {
    self.buf.write_bytesview(all[offset:])
  }
}

///|
pub fn FastCdcStream::finish(
  self : FastCdcStream,
  on_chunk : (Int64, Bytes, String) -> Unit raise,
) -> Unit raise {
  let all = self.buf.to_bytes()
  self.buf.reset()
  let mut offset = 0
  while offset < all.length() {
    let cut = find_next_cut(
      all[:],
      offset,
      self.min_size,
      self.avg_size,
      self.max_size,
    )
    let chunk = all[offset:offset + cut].to_owned()
    let hash = sha256_hex(chunk[:])
    on_chunk(self.total_offset, chunk, hash)
    self.total_offset += cut.to_int64()
    offset += cut
  }
}
