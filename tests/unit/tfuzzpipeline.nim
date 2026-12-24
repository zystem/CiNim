## .ci/fuzz.lua, the fuzz pipeline that every repository with `tools/fuzz.py` is run by (docs/fuzzing.md), run against a host that answers the steps by what they are:
## the order of the steps, that the results are put as artifacts also when the fuzzing failed and only then does the run fail with the code of `tools/fuzz.py`, that a corpus is saved
## under a key that is new for every run, that a worker image that was named is not looked for and one that was not named is.
import std/[unittest, options, strutils, os]
import executor/[sandbox, journal, replay]

let script = readFile(if fileExists(".ci/fuzz.lua"): ".ci/fuzz.lua" else: currentSourcePath().parentDir.parentDir.parentDir / ".ci" / "fuzz.lua")

type Seen = object
  kinds: seq[string]          ## the kind of every host call that was a step, in order
  cmds: seq[string]           ## the command of every shell step, in order
  fuzzOpts: string            ## the options the fuzz step was given (its environment)
  fuzzProfile: string         ## the profile of the job that runs `tools/fuzz.py`
  hashCmd: string             ## the step that hashes the Dockerfile of the worker image
  uploads: int                ## steps that were given artifacts to upload
  saveKey: string             ## the key the corpus is saved under
  imageBuilt: bool            ## the step of `j:image` that asks whether the image is there
  events: seq[string]         ## `lock`, `unlock` and the fuzz step, in the order the host saw them
  status: string

proc runIt(extra: seq[(string, string)]; fuzzCode: int; now: string): Seen =
  var res = Seen()
  proc host(seq: int; kind, payload: string): Option[string] =
    if kind == "now": return some(now)
    if kind == "lock" or kind == "unlock": res.events.add kind & ":" & payload.split('\t')[0]
    if kind.startsWith("job_"): res.kinds.add kind
    if kind == "job_sh":
      let parts = payload.split('\t')
      let cmd = parts[^1]
      res.cmds.add cmd
      let at = payload.find("\"mode\":\"save\"")         # the step of `step.cache_save`: its options say the key
      if at >= 0:
        let k = payload.rfind("\"key\":\"", 0, at)
        res.saveKey = payload[k + 7 ..< payload.find('"', k + 7)]
      if "tools/fuzz.py" in cmd:
        res.fuzzOpts = parts[3]
        res.fuzzProfile = parts[2]
        res.events.add "fuzz"
        return some($fuzzCode & "\n")
      if "ls -lR out" in cmd and "artifacts" in parts[3]: inc res.uploads
      if "ACTION=" in cmd and "$CICD_OUTPUT" in cmd: res.imageBuilt = true; return some("0\nACTION=present\nDIGEST=sha256:" & "a".repeat(64) & "\n")
      if "mirror.git" in cmd: return some("0\nSHA=" & "c".repeat(40) & "\nFETCHED=no\n")
      if "sha256sum" in cmd: res.hashCmd = cmd; return some("0\nHASH=0123456789abcdef\n")
    some("0\n")
  var sb = newSandbox()
  var j: Journal
  var params = @[("REPO", "https://github.com/x/proj.git"), ("REGISTRY", "r:5000"), ("@source.repository", "https://x/ci.git"), ("@source.commit", "c".repeat(40)),
                 ("@source.path", ".ci/fuzz.lua")]
  params.add extra
  let r = execute(sb, j, script, host, runId = "fuzz", params = params)
  res.status = $r.status & (if r.message.len > 0: ": " & r.message else: "")
  res

suite "the fuzz pipeline .ci/fuzz.lua":
  test "a run that passes: the fuzz step is `tools/fuzz.py` with the seconds, the results are uploaded, the run is done":
    let s = runIt(@[("IMAGE", "r:5000/fuzz-go:x")], 0, "1797975526")
    check s.status.startsWith("esDone")
    var fuzz = -1
    for i, c in s.cmds:
      if "tools/fuzz.py" in c: fuzz = i
    check fuzz >= 0
    check "cd src && python3 -I tools/fuzz.py" in s.cmds[fuzz]                                 # from the root of the repository, as the contract says
    check "--corpus \"$W/corpus\"" in s.cmds[fuzz] and "--junit \"$W/out/junit.xml\"" in s.cmds[fuzz] and "--crashes \"$W/out/crashes\"" in s.cmds[fuzz] and "--cache \"$W/cache\"" in s.cmds[fuzz]
    check "\"FUZZ_SECONDS\":\"600\"" in s.fuzzOpts
    check s.uploads == 1
  test "a failed fuzzing does not stop the upload of what it found, and the run then fails with its code":
    let s = runIt(@[("IMAGE", "r:5000/fuzz-go:x"), ("SECONDS", "90")], 1, "1797975526")
    check s.uploads == 1                                           # the upload step ran after the failure
    check "ended with code 1" in s.status
    check "\"FUZZ_SECONDS\":\"90\"" in s.fuzzOpts
  test "the key of the saved corpus has the time in it: two runs of one commit on one day do not meet in one key":
    let a = runIt(@[("IMAGE", "r:5000/fuzz-go:x")], 0, "1797975526")
    let b = runIt(@[("IMAGE", "r:5000/fuzz-go:x")], 0, "1797975770")
    check a.saveKey.startsWith("fuzz-proj-corpus-") and b.saveKey.startsWith("fuzz-proj-corpus-")
    check a.saveKey.endsWith("-1797975526") and b.saveKey.endsWith("-1797975770")
    check a.saveKey != b.saveKey
  test "a worker image that is named is not looked for; one that is not named is looked for by the hash of its Dockerfile":
    check not runIt(@[("IMAGE", "r:5000/fuzz-go:x")], 0, "1").imageBuilt
    check runIt(@[], 0, "1").imageBuilt
  test "a Go repository is fuzzed by a job of the build profile with the Go image; a Nim one by a job of the sanitize profile (LeakSanitizer needs ptrace) with the Nim image":
    let g = runIt(@[], 0, "1")
    check g.fuzzProfile == "build" and "Dockerfile.fuzzgo" in g.hashCmd and "Dockerfile.fuzznim" notin g.hashCmd
    let n = runIt(@[("LANGUAGE", "nim")], 0, "1")
    check n.status.startsWith("esDone") and n.fuzzProfile == "sanitize" and "Dockerfile.fuzznim" in n.hashCmd and n.imageBuilt
    check runIt(@[("LANGUAGE", "nim"), ("IMAGE", "r:5000/fuzz-nim:x")], 0, "1").fuzzProfile == "sanitize"
    let g127 = runIt(@[("LANGUAGE", "go127")], 0, "1")                                  # a program on Go 1.27.5: its own image, the build profile
    check g127.status.startsWith("esDone") and g127.fuzzProfile == "build" and "Dockerfile.fuzzgo127" in g127.hashCmd
  test "a language that is not go or nim is refused when the run is made":
    check not runIt(@[("LANGUAGE", "rust")], 0, "1").status.startsWith("esDone")
  test "the fuzz job holds the lock `fuzz` around its steps, so that the fuzz runs of every repository go one at a time; the lock is let go also when the fuzzing failed":
    let ok = runIt(@[("IMAGE", "r:5000/fuzz-go:x")], 0, "1")
    check ok.events == @["lock:fuzz", "fuzz", "unlock:fuzz"]
    let bad = runIt(@[("IMAGE", "r:5000/fuzz-go:x")], 1, "1")
    check bad.events == @["lock:fuzz", "fuzz", "unlock:fuzz"] and "ended with code 1" in bad.status
    check runIt(@[], 0, "1").events == @["lock:fuzz", "fuzz", "unlock:fuzz"]        # the job that makes the image takes no lock
