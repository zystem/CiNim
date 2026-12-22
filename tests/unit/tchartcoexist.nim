## SHD-006 (the `single` mode): two independent installations of the chart can live in one cluster. What decides it is the names of the objects that belong to the whole cluster (the ClusterRoles and
## their binding, the admission policy and its binding, and the marker of the mode): every one carries the name of the namespace of its release, `<namespacePrefix>-<shard>`, so two releases that differ
## in the shard or in the prefix share none, and one that is installed twice shares all of them, so Helm still refuses the second one with a conflict of ownership. Read from what `helm template` makes of the chart.
## Needs `helm`: the image of the tests has none, there this file says what it did not run and fails with CINIM_REQUIRE_HELM=1 set (as tcharts.nim does).
import std/[unittest, os, osproc, strutils, streams, sets, sequtils]

let root = currentSourcePath().parentDir.parentDir.parentDir
let helm = findExe("helm")

proc run(exe: string; args: seq[string]): tuple[output: string, code: int] =
  let p = startProcess(exe, args = args, options = {poStdErrToStdOut})
  defer: p.close()
  result.output = p.outputStream.readAll()
  result.code = p.waitForExit()

const clusterKinds = ["ClusterRole", "ClusterRoleBinding", "ValidatingAdmissionPolicy", "ValidatingAdmissionPolicyBinding"]

proc clusterObjects(shard, prefix, domain: string): tuple[names: HashSet[string], code: int, output: string] =
  ## `kind/name` of every object of the chart that belongs to the whole cluster, for a release installed as the chart wants it
  let ns = prefix & "-" & shard
  let r = run(helm, @["template", "rel", root / "deploy" / "charts" / "cinim-shard", "-n", ns, "--set-string", "shard=" & shard, "--set-string", "namespacePrefix=" & prefix,
                      "--set", "domain=" & domain, "--set", "image.repository=registry.example.test/cinim"])
  result.code = r.code
  result.output = r.output
  if r.code != 0: return
  for doc in r.output.split("\n---"):
    var kind = ""
    var name = ""
    var inMeta = false
    for line in doc.splitLines:
      if line.startsWith("kind: "): kind = line[6 .. ^1].strip
      elif line == "metadata:": inMeta = true
      elif inMeta and line.startsWith("  name: "):
        name = line[8 .. ^1].strip.strip(chars = {'"'})
        inMeta = false
      elif inMeta and not line.startsWith(" "): inMeta = false
    if kind in clusterKinds and name.len > 0: result.names.incl kind & "/" & name

suite "SHD-006 two independent installations in one cluster":
  if helm.len == 0:
    echo "  NOT RUN: helm is missing here; this file runs on the workstation (and wherever helm is)"
    test "the chart is checked where helm is":
      if getEnv("CINIM_REQUIRE_HELM") == "1": fail()
      else: skip()
  else:
    test "the single-mode marker is one of the cluster-wide objects, and the chart makes them":
      let a = clusterObjects("001", "cinim", "a.example.test")
      check a.code == 0
      check a.names.len > 0
      check a.names.anyIt(it.startsWith("ClusterRole/") and it.endsWith("single-mode-marker"))
      check "ValidatingAdmissionPolicy/cinim-001-core" in a.names
    test "another shard in the same cluster shares no cluster-wide name":
      let a = clusterObjects("001", "cinim", "a.example.test")
      let b = clusterObjects("002", "cinim", "b.example.test")
      check a.code == 0 and b.code == 0
      check (a.names * b.names).len == 0
    test "the same shard under another namespace prefix shares none either":
      let a = clusterObjects("001", "cinim", "a.example.test")
      let b = clusterObjects("001", "cinim-stable", "b.example.test")
      check a.code == 0 and b.code == 0
      check (a.names * b.names).len == 0
    test "a release installed twice shares every name, so Helm refuses the second one":
      let a = clusterObjects("001", "cinim", "a.example.test")
      let b = clusterObjects("001", "cinim", "a.example.test")
      check a.code == 0 and b.code == 0
      check a.names == b.names and a.names.len > 0
