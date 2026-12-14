## docs/database.md, 5.5: what core/archive.nim decides without a database: the terms (the shard's and an organisation's, which may only be shorter), the key of an object, and the
## way an object goes to the store and comes back (one call for a small one, parts for a big one, a size and a SHA-256 that are read back).
import std/[unittest, tables, strutils, os]
import common/storagebackend
import core/archive

type MemStore = ref object of ObjectBackend
  objects: Table[string, string]
  parts: Table[string, seq[string]]      # upload id -> parts in order
  keys: Table[string, string]            # upload id -> key
  aborted: int
  failPart: int                          # the part with this number fails (0: none)

method putObject(b: MemStore; key, data: string): Outcome = (b.objects[key] = data; done())
method createMultipart(b: MemStore; key: string): tuple[res: Outcome, uploadId: string] =
  let id = "u" & $b.keys.len
  b.keys[id] = key
  b.parts[id] = @[]
  (done(), id)
method uploadPart(b: MemStore; key, uploadId: string; part: int; data: string): tuple[res: Outcome, etag: string] =
  if part == b.failPart: return (fail("connection reset", retry = true), "")
  b.parts[uploadId].add data
  (done(), "e" & $part)
method completeMultipart(b: MemStore; key, uploadId: string; parts: seq[(int, string)]): Outcome =
  b.objects[key] = b.parts[uploadId].join("")
  done()
method abortMultipart(b: MemStore; key, uploadId: string): Outcome = (inc b.aborted; done())
method objectSize(b: MemStore; key: string): tuple[res: Outcome, size: int64] =
  if key notin b.objects: return (fail("no such object"), -1'i64)
  (done(), int64(b.objects[key].len))
method readRange(b: MemStore; key: string; offset, length: int64): tuple[res: Outcome, data: string] =
  if key notin b.objects: return (fail("no such object"), "")
  (done(), b.objects[key][int(offset) ..< int(min(offset + length, int64(b.objects[key].len)))])

proc newStore(): MemStore = MemStore(objects: initTable[string, string](), parts: initTable[string, seq[string]](), keys: initTable[string, string]())

suite "docs/database.md 5.5 the terms of keeping":
  setup:
    delEnv("CINIM_ARCHIVE_AFTER_DAYS")
    delEnv("CINIM_RUN_RETENTION_DAYS")

  test "NFR-010 the shard keeps 7 days in the database and 90 days in all, unless it is told otherwise":
    check shardTerms() == Terms(archiveAfterDays: 7, runRetentionDays: 90)
  test "NFR-010 the settings of the shard: a number is taken, nonsense is the default, 0 days of archive is 1 day, and the export is never later than the deletion":
    putEnv("CINIM_ARCHIVE_AFTER_DAYS", "3")
    putEnv("CINIM_RUN_RETENTION_DAYS", "30")
    check shardTerms() == Terms(archiveAfterDays: 3, runRetentionDays: 30)
    putEnv("CINIM_ARCHIVE_AFTER_DAYS", "many")
    check shardTerms().archiveAfterDays == 7
    putEnv("CINIM_ARCHIVE_AFTER_DAYS", "0")
    check shardTerms().archiveAfterDays == 1
    putEnv("CINIM_ARCHIVE_AFTER_DAYS", "20")
    putEnv("CINIM_RUN_RETENTION_DAYS", "10")
    check shardTerms() == Terms(archiveAfterDays: 10, runRetentionDays: 10)
  test "NFR-010 0 days of retention keeps the rows of runs for ever, and an organisation may then set any term":
    putEnv("CINIM_RUN_RETENTION_DAYS", "0")
    let shard = shardTerms()
    check shard.runRetentionDays == 0
    check effectiveTerms(shard, 0, 0) == (7'i64, 0'i64)
    check effectiveTerms(shard, 0, 400) == (7'i64, 400'i64)
    check validateTerms(shard, 0, 400) == ""

  test "NFR-010 an organisation's term counts when it is shorter than the shard's, and 0 is the shard's value":
    let shard = Terms(archiveAfterDays: 7, runRetentionDays: 90)
    check effectiveTerms(shard, 0, 0) == (7'i64, 90'i64)
    check effectiveTerms(shard, 2, 30) == (2'i64, 30'i64)
    check effectiveTerms(shard, 0, 30) == (7'i64, 30'i64)
    check effectiveTerms(shard, 7, 90) == (7'i64, 90'i64)
  test "NFR-010 an organisation may shorten the terms and never lengthen them, and the export is never later than the deletion":
    let shard = Terms(archiveAfterDays: 7, runRetentionDays: 90)
    check validateTerms(shard, 0, 0) == ""
    check validateTerms(shard, 3, 30) == ""
    check "at most 7" in validateTerms(shard, 8, 0)
    check "at most 90" in validateTerms(shard, 0, 91)
    check "0 or more" in validateTerms(shard, -1, 0)
    check "cannot be more than" in validateTerms(shard, 6, 5)          # 6 days to the archive, 5 to the deletion
    check "cannot be more than" in validateTerms(shard, 0, 3)          # the shard's 7 days are more than 3
    check validateTerms(shard, 0, 7) == ""

suite "docs/database.md 5.5 the object":
  test "NFR-010 the key of an object names the run and its version, so a run that is retried and ends again never writes over the first object":
    check archiveKey("t1", "r1", 3) == "history/t1/r1/v3.jsonl.gz"
    check archiveKey("t1", "r1", 3) != archiveKey("t1", "r1", 4)
  test "NFR-010 a small object goes in one call, and what is read back is what was put":
    let be = newStore()
    check be.putWhole("k", "hello").ok
    check be.keys.len == 0
    let got = be.readWhole("k", 1000)
    check got.res.ok and got.data == "hello"
  test "NFR-010 a big object goes in parts of at most partSize, and what is read back is what was put":
    let be = newStore()
    let data = "x".repeat(partSize * 2 + 5)
    check be.putWhole("big", data).ok
    check be.keys.len == 1
    check be.parts["u0"].len == 3 and be.parts["u0"][2].len == 5
    check be.readWhole("big", int64(data.len)).data == data
  test "NFR-010 a part that fails cancels the upload and says so, so the store does not keep the parts":
    let be = newStore()
    be.failPart = 2
    let r = be.putWhole("big", "x".repeat(partSize * 2 + 5))
    check not r.ok and r.retry
    check be.aborted == 1 and "big" notin be.objects
  test "NFR-010 an object that is not there, or is larger than the limit, is not read":
    let be = newStore()
    check not be.readWhole("none", 100).res.ok
    discard be.putWhole("k", "x".repeat(50))
    let r = be.readWhole("k", 10)
    check not r.res.ok and "larger" in r.res.error
  test "NFR-010 the SHA-256 is the lower-case hex of the bytes":
    check sha256Hex("") == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
    check sha256Hex("abc") == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
  test "NFR-010 the metrics say what the alert needs: the runs that were not exported a day after their term":
    let m = archiveMetrics(4)
    check "cinim_archive_overdue_runs 4\n" in m
    check "# TYPE cinim_archive_exported_total counter" in m
