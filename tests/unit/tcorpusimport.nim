## .ci/corpus-import.lua, the one-off pipeline that puts the corpus the Buildbot kept for a repository into the cache of the organisation (docs/fuzzing.md, "The corpora of the Buildbot"), run against a
## host that answers the steps by what they are: that the tar is checked against its SHA-256 before it is unpacked, that only the corpus folder is taken, that the corpus is saved under a key that the
## fuzz pipeline's prefix finds, and that a malformed address or digest is refused before anything runs.
import std/[unittest, options, strutils, os]
import executor/[sandbox, journal, replay]

let script = readFile(if fileExists(".ci/corpus-import.lua"): ".ci/corpus-import.lua" else: currentSourcePath().parentDir.parentDir.parentDir / ".ci" / "corpus-import.lua")
const url = "http://192.0.2.10:9000/corpora/corpus-backup/2026-12-23/fuzzall-nim-posixglob.tar?X-Amz-Algorithm=AWS4-HMAC-SHA256&X-Amz-Credential=KEY%2F20261224%2Fus-east-1%2Fs3%2Faws4_request&X-Amz-Signature=0123abcd"

type Seen = object
  cmds: seq[string]           ## the command of every shell step, in order
  saveKey: string             ## the key the corpus is saved under
  savePaths: string
  envOf: string               ## the options of the import step (its environment)
  status: string

proc runIt(extra: seq[(string, string)]; now: string): Seen =
  var res = Seen()
  proc host(seq: int; kind, payload: string): Option[string] =
    if kind == "now": return some(now)
    if kind == "job_sh":
      let parts = payload.split('\t')
      res.cmds.add parts[^1]
      let at = payload.find("\"mode\":\"save\"")
      if at >= 0:
        let k = payload.rfind("\"key\":\"", 0, at)
        res.saveKey = payload[k + 7 ..< payload.find('"', k + 7)]
        res.savePaths = payload
      if "wget" in parts[^1]: res.envOf = parts[3]
    some("0\n")
  var sb = newSandbox()
  var j: Journal
  var params = @[("NAME", "nim-posixglob"), ("DIR", "nim-posixglob"), ("URL", url), ("SHA256", "ab".repeat(32)), ("@source.repository", "https://x/ci.git"),
                 ("@source.commit", "c".repeat(40)), ("@source.path", ".ci/corpus-import.lua")]
  params.add extra
  let r = execute(sb, j, script, host, runId = "import", params = params)
  res.status = $r.status & (if r.message.len > 0: ": " & r.message else: "")
  res

suite "the corpus import .ci/corpus-import.lua":
  test "the tar is read by the address, its SHA-256 is checked before it is unpacked, and only the corpus folder is taken":
    let s = runIt(@[], "1798140000")
    check s.status.startsWith("esDone")
    check s.cmds.len >= 1
    let c = s.cmds[0]
    check "wget -q -O backup.tar \"$URL\"" in c and "sha256sum -c -" in c
    check c.find("sha256sum -c -") < c.find("tar -xf backup.tar \"$DIR/corpus\"")        # checked first, then unpacked
    check "set -eu" in c and "[ \"$n\" -gt 0 ]" in c                                       # a tar with no input is a failure, not an empty cache entry
    check "\"DIR\":\"nim-posixglob\"" in s.envOf and "\"SHA256\":\"" & "ab".repeat(32) & "\"" in s.envOf
  test "the corpus is saved under a key that the fuzz run restores by its prefix, and the key is new every time":
    let a = runIt(@[], "1798140000")
    let b = runIt(@[], "1798140111")
    check a.saveKey == "fuzz-nim-posixglob-corpus-import-1798140000" and b.saveKey == "fuzz-nim-posixglob-corpus-import-1798140111"
    check a.saveKey.startsWith("fuzz-" & "nim-posixglob" & "-corpus-")                     # what .ci/fuzz.lua restores: keys of the prefix "fuzz-<name>-corpus-"
    check "\"corpus\"" in a.savePaths
  test "an address that is not http or https, a short or non-hexadecimal digest, and a missing name are refused before anything runs":
    check not runIt(@[("URL", "file:///etc/passwd")], "1").status.startsWith("esDone")
    check not runIt(@[("SHA256", "abc")], "1").status.startsWith("esDone")
    check not runIt(@[("SHA256", "zz".repeat(32))], "1").status.startsWith("esDone")
    check not runIt(@[("NAME", "bad name")], "1").status.startsWith("esDone")
