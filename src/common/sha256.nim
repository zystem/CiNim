## SHA-256 of BearSSL (`br_sha256_*`), the one hash of the platform: a digest of bytes, of a stream, and its lower-case hex form.
##
## Why not `checksums/sha2` (Nim): it is 470 times slower under ThreadSanitizer than the same code built plainly (8 MiB: 12.2 s against 0.03 s, 2026-12-17), and `tests/integration/tshimdirect.nim`
## hashes about 170 MiB, so the file took 304 s of the 900 s that a file of the ThreadSanitizer run may take (848 s in a Pod). BearSSL's C code keeps its state in registers: 0.21 s for
## the same 8 MiB under ThreadSanitizer, 0.022 s built plainly, and the same digest (checked against `checksums/sha2` on that input and by `tests/unit/tsha256.nim`).
## BearSSL is a dependency already (nimgrpc and kubeclient take it through `bearssl_tls`; `cinim.lock` pins it), so this adds no new package.
import bearssl/hash
import stew/byteutils            # `toHex` of bytes, lower case (a dependency of protobuf_serialization; `cinim.lock` pins it)

type Sha256Hasher* = object
  ctx: Sha256Context

func newSha256Hasher*(): Sha256Hasher =
  sha256Init(result.ctx)

func update*(s: var Sha256Hasher; p: pointer; n: int) =
  if n > 0: sha256Update(s.ctx, p, csize_t(n))

func update*(s: var Sha256Hasher; data: openArray[char]) =
  if data.len > 0: update(s, unsafeAddr data[0], data.len)

func digest*(s: var Sha256Hasher): array[32, byte] =
  ## the 32 bytes; the state is left as it was, so more can be added after
  sha256Out(s.ctx, addr result[0])

func hexDigest*(s: var Sha256Hasher): string = toHex(s.digest)

func sha256Hex*(data: string): string =
  ## the digest of a string, in lower-case hex
  var s = newSha256Hasher()
  s.update(data)
  s.hexDigest

func sha256Raw*(data: string): string =
  ## the digest of a string, as the 32 bytes in a string
  var s = newSha256Hasher()
  s.update(data)
  for b in s.digest: result.add char(b)
