///|
let sha256_k : FixedArray[UInt32] = [
  0x428a2f98U, 0x71374491U, 0xb5c0fbcfU, 0xe9b5dba5U, 0x3956c25bU, 0x59f111f1U, 0x923f82a4U,
  0xab1c5ed5U, 0xd807aa98U, 0x12835b01U, 0x243185beU, 0x550c7dc3U, 0x72be5d74U, 0x80deb1feU,
  0x9bdc06a7U, 0xc19bf174U, 0xe49b69c1U, 0xefbe4786U, 0x0fc19dc6U, 0x240ca1ccU, 0x2de92c6fU,
  0x4a7484aaU, 0x5cb0a9dcU, 0x76f988daU, 0x983e5152U, 0xa831c66dU, 0xb00327c8U, 0xbf597fc7U,
  0xc6e00bf3U, 0xd5a79147U, 0x06ca6351U, 0x14292967U, 0x27b70a85U, 0x2e1b2138U, 0x4d2c6dfcU,
  0x53380d13U, 0x650a7354U, 0x766a0abbU, 0x81c2c92eU, 0x92722c85U, 0xa2bfe8a1U, 0xa81a664bU,
  0xc24b8b70U, 0xc76c51a3U, 0xd192e819U, 0xd6990624U, 0xf40e3585U, 0x106aa070U, 0x19a4c116U,
  0x1e376c08U, 0x2748774cU, 0x34b0bcb5U, 0x391c0cb3U, 0x4ed8aa4aU, 0x5b9cca4fU, 0x682e6ff3U,
  0x748f82eeU, 0x78a5636fU, 0x84c87814U, 0x8cc70208U, 0x90befffaU, 0xa4506cebU, 0xbef9a3f7U,
  0xc67178f2U,
]

///|
fn rotr32(x : UInt32, n : Int32) -> UInt32 {
  (x >> n) | (x << (32 - n))
}

///|
/// Streaming FIPS 180-4 SHA-256 hasher (zero external dependencies, native+wasm).
pub struct Sha256Hasher {
  state : FixedArray[UInt32]
  block : FixedArray[Byte]
  mut block_len : Int32
  mut total_bytes : UInt64
  w : FixedArray[UInt32]
}

///|
pub fn Sha256Hasher::new() -> Sha256Hasher {
  {
    state: [
      0x6a09e667U, 0xbb67ae85U, 0x3c6ef372U, 0xa54ff53aU, 0x510e527fU, 0x9b05688cU,
      0x1f83d9abU, 0x5be0cd19U,
    ],
    block: FixedArray::make(64, b'\x00'),
    block_len: 0,
    total_bytes: 0UL,
    w: FixedArray::make(64, 0U),
  }
}

///|
fn Sha256Hasher::compress_block(self : Sha256Hasher) -> Unit {
  let w = self.w
  let b = self.block
  for i = 0; i < 16; i = i + 1 {
    let j = i * 4
    w[i] = (b[j].to_uint() << 24) |
      (b[j + 1].to_uint() << 16) |
      (b[j + 2].to_uint() << 8) |
      b[j + 3].to_uint()
  }
  for i = 16; i < 64; i = i + 1 {
    let x = w[i - 15]
    let s0 = rotr32(x, 7) ^ rotr32(x, 18) ^ (x >> 3)
    let y = w[i - 2]
    let s1 = rotr32(y, 17) ^ rotr32(y, 19) ^ (y >> 10)
    w[i] = w[i - 16] + s0 + w[i - 7] + s1
  }
  let mut a = self.state[0]
  let mut bb = self.state[1]
  let mut c = self.state[2]
  let mut d = self.state[3]
  let mut e = self.state[4]
  let mut f = self.state[5]
  let mut g = self.state[6]
  let mut h = self.state[7]
  for i = 0; i < 64; i = i + 1 {
    let s1 = rotr32(e, 6) ^ rotr32(e, 11) ^ rotr32(e, 25)
    let ch = (e & f) ^ (e.lnot() & g)
    let temp1 = h + s1 + ch + sha256_k[i] + w[i]
    let s0 = rotr32(a, 2) ^ rotr32(a, 13) ^ rotr32(a, 22)
    let maj = (a & bb) ^ (a & c) ^ (bb & c)
    let temp2 = s0 + maj
    h = g
    g = f
    f = e
    e = d + temp1
    d = c
    c = bb
    bb = a
    a = temp1 + temp2
  }
  self.state[0] = self.state[0] + a
  self.state[1] = self.state[1] + bb
  self.state[2] = self.state[2] + c
  self.state[3] = self.state[3] + d
  self.state[4] = self.state[4] + e
  self.state[5] = self.state[5] + f
  self.state[6] = self.state[6] + g
  self.state[7] = self.state[7] + h
}

///|
pub fn Sha256Hasher::update(self : Sha256Hasher, data : BytesView) -> Unit {
  let len = data.length()
  if len == 0 {
    return
  }
  self.total_bytes += len.to_uint64()
  let mut offset = 0
  if self.block_len > 0 {
    let need = 64 - self.block_len
    let take = if len < need { len } else { need }
    for i = 0; i < take; i = i + 1 {
      self.block[self.block_len + i] = data[i]
    }
    self.block_len += take
    offset += take
    if self.block_len == 64 {
      self.compress_block()
      self.block_len = 0
    }
  }
  while offset + 64 <= len {
    for i = 0; i < 64; i = i + 1 {
      self.block[i] = data[offset + i]
    }
    self.compress_block()
    offset += 64
  }
  while offset < len {
    self.block[self.block_len] = data[offset]
    self.block_len += 1
    offset += 1
  }
}

///|
pub fn Sha256Hasher::finalize_bytes(self : Sha256Hasher) -> Bytes {
  let bit_len = self.total_bytes << 3
  self.block[self.block_len] = b'\x80'
  self.block_len += 1
  if self.block_len > 56 {
    while self.block_len < 64 {
      self.block[self.block_len] = b'\x00'
      self.block_len += 1
    }
    self.compress_block()
    self.block_len = 0
  }
  while self.block_len < 56 {
    self.block[self.block_len] = b'\x00'
    self.block_len += 1
  }
  for i = 0; i < 8; i = i + 1 {
    self.block[56 + i] = ((bit_len >> (56 - i * 8)) & 0xffUL).to_byte()
  }
  self.compress_block()
  self.block_len = 0
  let out = FixedArray::make(32, b'\x00')
  for i = 0; i < 8; i = i + 1 {
    let word = self.state[i]
    out[i * 4] = ((word >> 24) & 0xffU).to_byte()
    out[i * 4 + 1] = ((word >> 16) & 0xffU).to_byte()
    out[i * 4 + 2] = ((word >> 8) & 0xffU).to_byte()
    out[i * 4 + 3] = (word & 0xffU).to_byte()
  }
  Bytes::from_array(out)
}

///|
pub fn bytes_to_hex(bytes : BytesView) -> String {
  let digits = "0123456789abcdef"
  let buf = StringBuilder(capacity=bytes.length() * 2)
  for b in bytes {
    let v = b.to_int()
    buf.write_char(digits.get_char(v >> 4).unwrap())
    buf.write_char(digits.get_char(v & 0x0f).unwrap())
  }
  buf.to_string()
}

///|
pub fn hex_to_bytes32(hex : String) -> Bytes raise XetCodecError {
  guard hex.length() == 64 else {
    raise InvalidHash("expected 64-char hex SHA-256")
  }
  let out = FixedArray::make(32, b'\x00')
  for i = 0; i < 32; i = i + 1 {
    let hi = hex_nibble(hex[i * 2])
    let lo = hex_nibble(hex[i * 2 + 1])
    out[i] = ((hi << 4) | lo).to_byte()
  }
  Bytes::from_array(out)
}

///|
fn hex_nibble(code : UInt16) -> Int32 raise XetCodecError {
  if code >= 48 && code <= 57 {
    code.to_int() - 48
  } else if code >= 97 && code <= 102 {
    code.to_int() - 87
  } else {
    raise InvalidHash("expected lowercase hex character")
  }
}

///|
pub fn Sha256Hasher::finalize_hex(self : Sha256Hasher) -> String {
  bytes_to_hex(self.finalize_bytes())
}

///|
pub fn sha256_bytes(data : BytesView) -> Bytes {
  let hasher = Sha256Hasher::new()
  hasher.update(data)
  hasher.finalize_bytes()
}

///|
pub fn sha256_hex(data : BytesView) -> String {
  bytes_to_hex(sha256_bytes(data))
}

///|
pub fn valid_sha256_hex(hex : String) -> Bool {
  hex.length() == 64 &&
  hex.iter().all(ch => (ch >= '0' && ch <= '9') || (ch >= 'a' && ch <= 'f'))
}
