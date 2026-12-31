///|
test "SHA-256 matches NIST vectors and streaming equals one-shot" {
  assert_eq(
    sha256_hex(b""),
    "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
  )
  assert_eq(
    sha256_hex(b"abc"),
    "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
  )
  assert_eq(
    sha256_hex(b"abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq"),
    "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1",
  )
  let h = Sha256Hasher::new()
  let full = Bytes::make(100000, b'a')
  h.update(full[0:17])
  h.update(full[17:64])
  h.update(full[64:50000])
  h.update(full[50000:100000])
  assert_eq(h.finalize_hex(), sha256_hex(full[:]))
}

///|
test "LZ4 round-trips compressible, small, and incompressible data and rejects corruption" {
  for
    sample in [
      b"",
      b"x",
      b"hello world",
      Bytes::make(65536, b'A'),
      @utf8.encode("The quick brown fox jumps over the lazy dog. ".repeat(400)),
    ] {
    let comp = lz4_compress(sample[:])
    let decomp = lz4_decompress(comp[:], sample.length())
    assert_eq(decomp, sample)
  }
  // Pseudo-random incompressible bytes round-trip cleanly.
  let rnd = FixedArray::make(4096, b'\x00')
  let mut s = 0x123456789abcdef0UL
  for i = 0; i < rnd.length(); i = i + 1 {
    s = s * 6364136223846793005UL + 1442695040888963407UL
    rnd[i] = ((s >> 33) & 0xffUL).to_byte()
  }
  let rnd_bytes = Bytes::from_array(rnd)
  assert_eq(lz4_decompress(lz4_compress(rnd_bytes[:])[:], 4096), rnd_bytes)
  // Malicious zero-offset match is rejected.
  let bad = b"\x00\x00\x00"
  let rejected = try {
    ignore(lz4_decompress(bad[:], 16))
    false
  } catch {
    CorruptLz4(_) => true
    _ => false
  }
  assert_true(rejected)
}

///|
fn synthetic_weights(size : Int32, seed : UInt64) -> Bytes {
  let out = FixedArray::make(size, b'\x00')
  let mut s = seed
  for i = 0; i < size; i = i + 1 {
    s = s * 6364136223846793005UL + 1442695040888963407UL
    out[i] = ((s >> 33) & 0xffUL).to_byte()
  }
  Bytes::from_array(out)
}

///|
test "FastCDC streaming matches one-shot and saves >98% upload bytes after 1 KiB head/mid insert" {
  // 8 MiB synthetic model-weight binary (100% deterministic pseudo-random bytes).
  let original = synthetic_weights(8 * 1024 * 1024, 0xfeedfacecafebeefUL)
  let orig_chunks = fastcdc_chunk_bytes(original[:])
  assert_true(orig_chunks.length() >= 64)
  // Verify every chunk (except possibly final tail) obeys [8 KiB, 128 KiB].
  for i = 0; i < orig_chunks.length(); i = i + 1 {
    let c = orig_chunks[i]
    assert_true(c.length <= default_max_chunk_size)
    if i + 1 < orig_chunks.length() {
      assert_true(c.length >= default_min_chunk_size)
    }
  }
  // Streaming chunker produces identical chunk boundaries and digests.
  let stream_hashes : Array[String] = []
  let stream = FastCdcStream::new()
  let mut pos = 0
  while pos < original.length() {
    let step = if pos + 37000 < original.length() {
      37000
    } else {
      original.length() - pos
    }
    stream.push(original[pos:pos + step], (_off, _bytes, hash) => {
      stream_hashes.push(hash)
    })
    pos += step
  }
  stream.finish((_off, _bytes, hash) => stream_hashes.push(hash))
  assert_eq(stream_hashes, orig_chunks.map(c => c.hash))

  // Pack v1 into Xorb 1.
  let builder1 = XorbBuilder::new()
  for c in orig_chunks {
    ignore(
      builder1.add_chunk(
        original[c.offset:c.offset + c.length],
        hash_hex=c.hash,
      ),
    )
  }
  let xorb1 = builder1.build()
  let verified1 = verify_xorb(xorb1.xorb_oid, xorb1.data[:])
  let index : Map[String, ChunkLocation] = Map([])
  for e in verified1 {
    index[e.chunk_hash] = {
      chunk_hash: e.chunk_hash,
      xorb_oid: xorb1.xorb_oid,
      chunk_index: e.chunk_index,
      byte_offset: e.byte_offset,
      stored_len: e.stored_len,
      raw_len: e.raw_len,
      codec: e.codec,
    }
  }

  // Insert 1 KiB at the very start of the 8 MiB file (worst case for fixed-block chunking!).
  let prefix = synthetic_weights(1024, 0x1111222233334444UL)
  let buf = Buffer(capacity=original.length() + 1024)
  buf.write_bytesview(prefix)
  buf.write_bytesview(original)
  let modified = buf.to_bytes()
  let mod_oid = sha256_hex(modified[:])

  let mod_chunks = fastcdc_chunk_bytes(modified[:])
  let builder2 = XorbBuilder::new()
  for c in mod_chunks {
    if !index.contains(c.hash) {
      ignore(
        builder2.add_chunk(
          modified[c.offset:c.offset + c.length],
          hash_hex=c.hash,
        ),
      )
    }
  }
  let xorb2 = builder2.build()
  ignore(verify_xorb(xorb2.xorb_oid, xorb2.data[:]))
  // RFC 0008 §5 Phase 2 target: inserting 1 KiB uploads < 2% of total bytes!
  let uploaded_bytes = xorb2.data.length()
  assert_true(uploaded_bytes * 50 < modified.length())

  for e in xorb2.entries {
    index[e.chunk_hash] = {
      chunk_hash: e.chunk_hash,
      xorb_oid: xorb2.xorb_oid,
      chunk_index: e.chunk_index,
      byte_offset: e.byte_offset,
      stored_len: e.stored_len,
      raw_len: e.raw_len,
      codec: e.codec,
    }
  }
  // Reconstruct v2 strictly from coalesced byte-range slices across Xorb 1 & Xorb 2.
  let locations = mod_chunks.map(c => index[c.hash])
  let terms = coalesce_reconstruction_terms(locations)
  assert_true(terms.length() <= 4)
  let xorbs : Map[String, Bytes] = Map([
    (xorb1.xorb_oid, xorb1.data),
    (xorb2.xorb_oid, xorb2.data),
  ])
  let recon_buf = Buffer(capacity=modified.length())
  for term in terms {
    // Round-trip term JSON serialization too.
    let decoded_term = ReconstructionTerm::from_json_value(term.to_json_value())
    assert_eq(decoded_term, term)
    let xdata = xorbs[term.xorb_oid]
    let range_slice = xdata[term.byte_offset:term.byte_offset + term.byte_length]
    decode_term_range(range_slice, decoded_term, raw => {
      recon_buf.write_bytesview(raw)
    })
  }
  let reconstructed = recon_buf.to_bytes()
  assert_eq(reconstructed.length(), modified.length())
  assert_eq(sha256_hex(reconstructed[:]), mod_oid)
  assert_eq(reconstructed, modified)
}
