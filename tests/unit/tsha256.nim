## src/common/sha256.nim: the SHA-256 of BearSSL gives the digests of FIPS 180-4 and the same digest as `checksums/sha2` (the Nim code it replaces in src/), in one piece and in parts of any size.
import std/[unittest, strutils, random]
import checksums/sha2 as nimsha
import common/sha256

func nimHex(s: string): string =
  for c in secureHash(Sha_256, s): result.add toHex(ord(c), 2).toLowerAscii

suite "SHA-256 of BearSSL":
  test "the vectors of FIPS 180-4: the empty string, abc, and the two-block message":
    check sha256Hex("") == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
    check sha256Hex("abc") == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
    check sha256Hex("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq") == "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1"
  test "a million letters a":
    check sha256Hex('a'.repeat(1_000_000)) == "cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0"
  test "every length from 0 to 300 gives the digest of checksums/sha2, and raw is the same bytes as hex":
    var rng = initRand(2026)
    for n in 0 .. 300:
      var s = newString(n)
      for i in 0 ..< n: s[i] = char(rng.rand(255))
      check sha256Hex(s) == nimHex(s)
      var raw = sha256Raw(s)
      check raw.len == 32
      var hex = ""
      for c in raw: hex.add toHex(ord(c), 2).toLowerAscii
      check hex == sha256Hex(s)
  test "a stream in parts of any size is the digest of the whole, and the state goes on after a digest was taken":
    var rng = initRand(7)
    var s = newString(100_000)
    for i in 0 ..< s.len: s[i] = char(rng.rand(255))
    let want = nimHex(s)
    for part in [1, 7, 63, 64, 65, 1000, 4096, 99_999, 100_000]:
      var st = newSha256Hasher()
      var at = 0
      while at < s.len:
        let n = min(part, s.len - at)
        st.update(s.toOpenArray(at, at + n - 1))
        inc at, n
      check st.hexDigest == want
      check st.hexDigest == want            # taking the digest does not end the stream
    var st = newSha256Hasher()
    st.update("abc")
    check st.hexDigest == sha256Hex("abc")
    st.update("def")
    check st.hexDigest == sha256Hex("abcdef")
    var empty = newSha256Hasher()
    empty.update("")
    check empty.hexDigest == sha256Hex("")
