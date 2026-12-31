///|
pub suberror XetCodecError {
  InvalidHash(String)
  CorruptLz4(String)
  InvalidXorb(String)
  ChunkDigestMismatch(String)
  SizeLimitExceeded(String)
}

///|
fn read_u32_le(data : BytesView, pos : Int32) -> UInt32 {
  data[pos].to_uint() |
  (data[pos + 1].to_uint() << 8) |
  (data[pos + 2].to_uint() << 16) |
  (data[pos + 3].to_uint() << 24)
}

///|
fn lz4_hash4(v : UInt32) -> Int32 {
  ((v * 2654435761U) >> 20).reinterpret_as_int()
}

///|
fn write_extra_len(out : @buffer.Buffer, len : Int32) -> Unit {
  let mut rem = len
  while rem >= 255 {
    out.write_byte(b'\xff')
    rem -= 255
  }
  out.write_byte(rem.to_byte())
}

///|
/// Compress a block using standard LZ4 block format (no frame header).
pub fn lz4_compress(src : BytesView) -> Bytes {
  let n = src.length()
  let out = Buffer(capacity=n + n / 255 + 16)
  if n == 0 {
    return b""
  }
  if n < 13 {
    let token = if n < 15 { n << 4 } else { 15 << 4 }
    out.write_byte(token.to_byte())
    if n >= 15 {
      write_extra_len(out, n - 15)
    }
    out.write_bytesview(src)
    return out.to_bytes()
  }
  let table = FixedArray::make(4096, -1)
  let mflimit = n - 12
  let matchlimit = n - 5
  let mut anchor = 0
  let mut pos = 0
  while pos <= mflimit {
    let h = lz4_hash4(read_u32_le(src, pos))
    let cand = table[h]
    table[h] = pos
    if cand >= 0 &&
      pos - cand <= 65535 &&
      src[cand] == src[pos] &&
      src[cand + 1] == src[pos + 1] &&
      src[cand + 2] == src[pos + 2] &&
      src[cand + 3] == src[pos + 3] {
      let lit_len = pos - anchor
      let mut match_len = 4
      while pos + match_len < matchlimit &&
            src[cand + match_len] == src[pos + match_len] {
        match_len += 1
      }
      let ml_code = match_len - 4
      let lit_nib = if lit_len >= 15 { 15 } else { lit_len }
      let ml_nib = if ml_code >= 15 { 15 } else { ml_code }
      out.write_byte(((lit_nib << 4) | ml_nib).to_byte())
      if lit_len >= 15 {
        write_extra_len(out, lit_len - 15)
      }
      if lit_len > 0 {
        out.write_bytesview(src[anchor:pos])
      }
      let offset = pos - cand
      out.write_byte((offset & 0xff).to_byte())
      out.write_byte(((offset >> 8) & 0xff).to_byte())
      if ml_code >= 15 {
        write_extra_len(out, ml_code - 15)
      }
      pos += match_len
      anchor = pos
    } else {
      pos += 1
    }
  }
  let last_lits = n - anchor
  let lit_nib = if last_lits >= 15 { 15 } else { last_lits }
  out.write_byte((lit_nib << 4).to_byte())
  if last_lits >= 15 {
    write_extra_len(out, last_lits - 15)
  }
  if last_lits > 0 {
    out.write_bytesview(src[anchor:n])
  }
  out.to_bytes()
}

///|
/// Decompress a standard LZ4 block into an exact expected raw byte length,
/// strictly validating all bounds against corrupt or malicious input.
pub fn lz4_decompress(
  src : BytesView,
  expected_raw_len : Int32,
) -> Bytes raise XetCodecError {
  guard expected_raw_len >= 0 && expected_raw_len <= 16777216 else {
    raise CorruptLz4("invalid expected raw length")
  }
  if expected_raw_len == 0 {
    guard src.length() == 0 else {
      raise CorruptLz4("unexpected bytes for empty LZ4 block")
    }
    return b""
  }
  let dst = FixedArray::make(expected_raw_len, b'\x00')
  let src_len = src.length()
  let mut sp = 0
  let mut dp = 0
  while sp < src_len {
    let token = src[sp].to_int()
    sp += 1
    let mut lit_len = token >> 4
    if lit_len == 15 {
      while true {
        guard sp < src_len else { raise CorruptLz4("truncated literal length") }
        let b = src[sp].to_int()
        sp += 1
        lit_len += b
        guard lit_len <= expected_raw_len else {
          raise CorruptLz4("literal length exceeds output size")
        }
        if b != 255 {
          break
        }
      }
    }
    guard sp + lit_len <= src_len && dp + lit_len <= expected_raw_len else {
      raise CorruptLz4("literal slice out of bounds")
    }
    for i = 0; i < lit_len; i = i + 1 {
      dst[dp + i] = src[sp + i]
    }
    sp += lit_len
    dp += lit_len
    if sp == src_len {
      break
    }
    guard sp + 2 <= src_len else { raise CorruptLz4("truncated match offset") }
    let offset = src[sp].to_int() | (src[sp + 1].to_int() << 8)
    sp += 2
    guard offset > 0 && offset <= dp else {
      raise CorruptLz4("invalid match offset")
    }
    let mut match_len = (token & 0x0f) + 4
    if (token & 0x0f) == 15 {
      while true {
        guard sp < src_len else { raise CorruptLz4("truncated match length") }
        let b = src[sp].to_int()
        sp += 1
        match_len += b
        guard dp + match_len <= expected_raw_len else {
          raise CorruptLz4("match length exceeds output size")
        }
        if b != 255 {
          break
        }
      }
    }
    guard dp + match_len <= expected_raw_len else {
      raise CorruptLz4("match copy exceeds output size")
    }
    let mut mp = dp - offset
    for _i = 0; _i < match_len; _i = _i + 1 {
      dst[dp] = dst[mp]
      dp += 1
      mp += 1
    }
  }
  guard dp == expected_raw_len else {
    raise CorruptLz4("decompressed length mismatch")
  }
  Bytes::from_array(dst)
}
