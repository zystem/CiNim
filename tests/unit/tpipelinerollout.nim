## D-48, D-115: the rollout step of .ci/pipeline.lua (the script `ROLLOUT`), run for real with the shell and stand-ins for `helm`, `kubectl` and `jq`, which write down what they were asked.
## The release of the storage service is optional: STORAGE_RELEASE empty means the storage service is not a release of this namespace (a blobgate outside the cluster), and then nothing of it is
## upgraded, rolled back or waited for. With the default the storage release is upgraded before the shard, as it was.
import std/[unittest, os, osproc, strutils, streams, sequtils, strtabs]

let root = currentSourcePath.parentDir.parentDir.parentDir
let sh = findExe("sh")

proc rolloutScript(): string =
  ## the text of the Lua long string `local ROLLOUT = [[ ... ]]`
  let lua = readFile(root / ".ci" / "pipeline.lua")
  let a = lua.find("local ROLLOUT = [[\n")
  doAssert a >= 0, "ROLLOUT not found in .ci/pipeline.lua"
  let start = a + "local ROLLOUT = [[\n".len
  let b = lua.find("\n]]\n", start)
  doAssert b > start
  lua[start .. b]

const helmStub = """#!/bin/sh
echo "helm $*" >> "$STUB_LOG"
case "$1" in
  history) echo '[{"revision":7}]' ;;
  upgrade) [ "${HELM_FAIL:-}" = "$2" ] && exit 1; exit 0 ;;
  rollback) exit 0 ;;
esac
"""
const jqStub = """#!/bin/sh
cat > /dev/null
echo 7
"""
const kubectlStub = """#!/bin/sh
echo "kubectl $*" >> "$STUB_LOG"
case "$*" in
  *containers*) echo "registry.example.test/cinim:$IMAGE_TAG" ;;
  *readyReplicas*) echo 1 ;;
esac
"""

var runs = 0

proc runRollout(env: openArray[(string, string)]): tuple[log: seq[string], output: string, code: int] =
  inc runs
  let dir = getTempDir() / ("trollout-" & $getCurrentProcessId() & "-" & $runs)
  createDir(dir / "bin")
  createDir(dir / "charts-cache")
  writeFile(dir / "charts-cache" / "x.tgz", "x")
  for (name, text) in [("helm", helmStub), ("jq", jqStub), ("kubectl", kubectlStub)]:
    writeFile(dir / "bin" / name, text)
    setFilePermissions(dir / "bin" / name, {fpUserRead, fpUserWrite, fpUserExec})
  writeFile(dir / "rollout.sh", rolloutScript())
  var e = newStringTable(modeCaseSensitive)
  for (k, v) in {"PATH": dir / "bin" & ":" & getEnv("PATH"), "STUB_LOG": dir / "log", "NAMESPACE": "cinim-9", "RELEASE": "cinim-test", "REGISTRY": "registry.example.test",
                 "IMAGE_TAG": "20260101-abcdef0", "HOME": dir}: e[k] = v
  for (k, v) in env: e[k] = v
  let p = startProcess(sh, workingDir = dir, args = ["rollout.sh"], env = e, options = {poStdErrToStdOut})
  result.output = p.outputStream.readAll()
  result.code = p.waitForExit()
  p.close()
  result.log = if fileExists(dir / "log"): readFile(dir / "log").splitLines.filterIt(it.len > 0) else: @[]
  removeDir(dir)


suite "D-48 D-115 the rollout of the platform":
  if sh.len == 0:
    test "a shell is needed": skip()
  else:
    test "with a storage release: it is upgraded first, then the shard, and the storage service is waited for":
      let r = runRollout({"STORAGE_RELEASE": "cinim-storage"})
      check r.code == 0
      let ups = r.log.filterIt(it.startsWith("helm upgrade"))
      check ups.len == 2
      check "cinim-storage" in ups[0] and "cinim-test" in ups[1]
      check r.log.anyIt("get deploy cinim-storage" in it)
      check "storage revision 7" in r.output
    test "with no storage release: only the shard is upgraded, and nothing is asked about a storage service":
      let r = runRollout({"STORAGE_RELEASE": ""})
      check r.code == 0
      check r.log.filterIt(it.startsWith("helm upgrade")).len == 1
      check not r.log.anyIt("cinim-storage" in it)
      check "rolled out 20260101-abcdef0" in r.output
    test "with no storage release a failed upgrade of the shard brings back the shard only":
      let r = runRollout({"STORAGE_RELEASE": "", "HELM_FAIL": "cinim-test"})
      check r.code == 1
      let rb = r.log.filterIt(it.startsWith("helm rollback"))
      check rb.len == 1 and "cinim-test" in rb[0]
    test "with a storage release a failed upgrade of the shard brings both back":
      let r = runRollout({"STORAGE_RELEASE": "cinim-storage", "HELM_FAIL": "cinim-test"})
      check r.code == 1
      check r.log.filterIt(it.startsWith("helm rollback")).len == 2
