## docs/database.md, section 10: the rqlite of a shard and the rqlite of its storage service are two clusters that cannot reach each other. Read from what `helm template` makes of the charts
## cinim-shard and cinim-storage (tests/support/chartcheck.py works out who may reach port 4001 and 4002 of each, from the labels of the pods and the NetworkPolicies), and the charts are also
## made to break each rule on purpose, to see that the check sees it. Needs `helm`, `python3` and PyYAML: the workstation has them, the image of the tests (and so the Pod of the pipeline) does
## not, and there this file says what it did not run and fails with CINIM_REQUIRE_HELM=1 set. The part `helm` of tools/test/lint.sh runs where helm is, and checks that the charts render and are valid.
import std/[unittest, os, osproc, strutils, streams]

let root = currentSourcePath().parentDir.parentDir.parentDir
let helm = findExe("helm")
let python = findExe("python3")

proc run(exe: string; args: seq[string]): tuple[output: string, code: int] =
  let p = startProcess(exe, args = args, options = {poStdErrToStdOut})
  defer: p.close()
  result.output = p.outputStream.readAll()
  result.code = p.waitForExit()

proc haveYaml(): bool = python.len > 0 and run(python, @["-I", "-c", "import yaml"]).code == 0

let shardArgs = @["-n", "cinim-001", "--set", "domain=example.test", "--set", "image.repository=registry.example.test/cinim"]
let storageArgs = @["-n", "cinim-001", "--set", "secrets.shards.001=0123456789abcdef0123", "--set", "secrets.adminToken=0123456789abcdef", "--set", "secrets.sealKey=0123456789abcdef0123"]

suite "docs/database.md 10 the databases of the shard and of the storage service are apart":
  if helm.len == 0 or not haveYaml():
    let why = "helm or python3 with PyYAML is missing here"
    echo "  NOT RUN: " & why & "; this file runs on the workstation (and wherever helm, python3 and PyYAML are)"
    test "the charts are checked where the tools are":
      if getEnv("CINIM_REQUIRE_HELM") == "1": fail()
      else: skip()
  else:
    let dir = getTempDir() / ("tcharts-" & $getCurrentProcessId())
    createDir(dir)
    var n = 0
    proc render(chart: string; name: string; base, extra: seq[string]): tuple[output: string, code: int] =
      run(helm, @["template", name, root / "deploy" / "charts" / chart] & base & extra)
    proc check(shardExtra, storageExtra: seq[string]): tuple[output: string, code: int] =
      ## the faults the checker finds in the two charts made with these extra arguments; code -1 when a chart did not render
      inc n
      let a = render("cinim-shard", "cinim-shard", shardArgs, shardExtra)
      let b = render("cinim-storage", "cinim-storage", storageArgs, storageExtra)
      if a.code != 0: return (a.output, -1)
      if b.code != 0: return (b.output, -1)
      let fa = dir / ("shard" & $n & ".yaml")
      let fb = dir / ("storage" & $n & ".yaml")
      writeFile(fa, a.output)
      writeFile(fb, b.output)
      run(python, @["-I", root / "tests" / "support" / "chartcheck.py", fa, fb])

    test "NFR-012 the charts as they are: the core reaches its rqlite and the service reaches its own, and neither reaches the other's; one image, by digest":
      let r = check(@[], @[])
      check r.code == 0 and r.output.strip == "ok"
    test "NFR-012 a policy of the subchart that opens port 4001 to every Pod is seen (it would let the core reach the storage database)":
      let r = check(@[], @["--set", "rqlite.networkPolicy.enabled=true"])
      check r.code == 1 and "the core can reach port 4001 of the storage rqlite" in r.output
    test "NFR-012 the shard's rqlite open to every Pod is seen (it would let the service reach the core's database)":
      let r = check(@["--set", "rqliteAccess.enabled=false", "--set", "rqlite.networkPolicy.enabled=true"], @[])
      check r.code == 1 and "the service of storage can reach port 4001 of the shard's rqlite" in r.output
    test "NFR-012 labels of the two databases that fit each other, or fit the service, are seen":
      let r = check(@[], @["--set", "rqlite.nameOverride=cinim-storage", "--set", "rqlite.fullnameOverride=cinim-storage-db", "--set", "blobgate.rqliteUrl=http://cinim-storage-db"])
      check r.code == 1 and "rqlite" in r.output
    test "NFR-012 two images of rqlite, or an image with no digest, are seen":
      let r = check(@[], @["--set", "rqlite.image.tag=10.9.0"])
      check r.code == 1 and "different images" in r.output and "no digest" in r.output
    test "NFR-012 the service pointed at the shard's database is refused by the chart, and so is a service whose address is not the database the chart installs":
      let shared = render("cinim-storage", "cinim-storage", storageArgs, @["--set", "rqlite.enabled=false", "--set", "blobgate.rqliteUrl=http://rqlite"])
      check shared.code != 0 and "database of the shard" in shared.output
      let lost = render("cinim-storage", "cinim-storage", storageArgs, @["--set", "blobgate.rqliteUrl=http://elsewhere"])
      check lost.code != 0 and "rqlite.enabled installs storage-rqlite" in lost.output
    test "NFR-007 the backup goes to the S3 door of the storage service of the chart, and the nodes and the drill may reach it and the core may not":
      let ok = check(@[], @[])
      check ok.code == 0
      let off = check(@[], @["--set", "blobgate.config.s3Port=0"])
      check off.code == 1 and "the door is off" in off.output
      let elsewhere = check(@["--set", "rqlite.config.backup.storage.endpoint=http://elsewhere:18093"], @[])
      check elsewhere.code == 1 and "not the S3 door of the storage service" in elsewhere.output
      let wrongPort = check(@["--set", "rqlite.config.backup.storage.endpoint=http://cinim-storage:18090"], @[])
      check wrongPort.code == 1 and "not the S3 door" in wrongPort.output
      let open = check(@[], @["--set-json", "networkPolicy.s3From=[{\"app.kubernetes.io/name\":\"cinim-core\"}]"])
      check open.code == 1 and "the core can reach port 18093" in open.output and "a node of the shard's rqlite cannot reach port 18093" in open.output
    test "NFR-007 a key in the values is refused by the chart, and so is no backup that was not acknowledged":
      let literal = render("cinim-shard", "cinim-shard", shardArgs, @["--set", "rqlite.config.backup.storage.secretAccessKey=abcdef"])
      check literal.code != 0 and "does not go into the values" in literal.output
      let none = render("cinim-shard", "cinim-shard", shardArgs, @["--set", "rqlite.config.backup.autoBackup.enabled=false"])
      check none.code != 0 and "has no backup" in none.output and "acknowledgeNoBackup" in none.output
      let known = render("cinim-shard", "cinim-shard", shardArgs, @["--set", "rqlite.config.backup.autoBackup.enabled=false", "--set", "rqlite.config.backup.autoRestore.enabled=false", "--set", "backup.acknowledgeNoBackup=true"])
      check known.code == 0 and "rqlite-restore-drill" notin known.output       # no backup: nothing to restore, so no drill
      let restoreOnly = render("cinim-shard", "cinim-shard", shardArgs, @["--set", "rqlite.config.backup.autoBackup.enabled=false", "--set", "backup.acknowledgeNoBackup=true"])
      check restoreOnly.code != 0 and "nothing that restores from" in restoreOnly.output
    test "NFR-007 the restore drill is a CronJob that asks the live database and restores from where the nodes upload; it can be switched off":
      let drill = render("cinim-shard", "cinim-shard", shardArgs, @[])
      check drill.code == 0 and "kind: CronJob" in drill.output and "name: rqlite-restore-drill" in drill.output
      check "\"/core\", \"restore-drill\", \"begin\"" in drill.output and "\"verify\"" in drill.output
      check "continue_on_failure\\\":false" in drill.output.replace(" ", "")               # a drill with no backup is a failure (the JSON is in a quoted string: \")
      let off = render("cinim-shard", "cinim-shard", shardArgs, @["--set", "backup.restoreDrill.enabled=false"])
      check off.code == 0 and "rqlite-restore-drill" notin off.output
      check check(@["--set", "backup.restoreDrill.enabled=false"], @[]).code == 0
    test "NFR-007 an argument that is not a flag in the node of the drill that restores is seen (the image adds the data directory, and rqlited refuses what follows it)":
      let shard = render("cinim-shard", "cinim-shard", shardArgs, @[])
      let storage = render("cinim-storage", "cinim-storage", storageArgs, @[])
      check shard.code == 0 and storage.code == 0
      var broken: seq[string]
      for line in shard.output.splitLines:
        broken.add line
        if "- -auto-restore=/config/restore.json" in line: broken.add line.replace("-auto-restore=/config/restore.json", "/rqlite/file/data")
      inc n
      let fa = dir / ("shard" & $n & ".yaml")
      let fb = dir / ("storage" & $n & ".yaml")
      writeFile(fa, broken.join("\n"))
      writeFile(fb, storage.output)
      let r = run(python, @["-I", root / "tests" / "support" / "chartcheck.py", fa, fb])
      check r.code == 1 and "arguments that are not flags" in r.output
    test "NFR-007 a node of the drill with a read-only root filesystem and no /tmp is seen (rqlite writes the backup it downloads into /tmp)":
      let shard = render("cinim-shard", "cinim-shard", shardArgs, @[])
      let storage = render("cinim-storage", "cinim-storage", storageArgs, @[])
      check shard.code == 0 and storage.code == 0
      var broken: seq[string]
      for line in shard.output.splitLines:
        if "mountPath: /tmp" in line: continue
        broken.add line
      check broken.len < shard.output.splitLines.len
      inc n
      let fa = dir / ("shard" & $n & ".yaml")
      let fb = dir / ("storage" & $n & ".yaml")
      writeFile(fa, broken.join("\n"))
      writeFile(fb, storage.output)
      let r = run(python, @["-I", root / "tests" / "support" / "chartcheck.py", fa, fb])
      check r.code == 1 and "nothing mounted on /tmp" in r.output
    test "NFR-012 a service on a database of your own: no rqlite is made, and the chart asks nothing of the policy":
      let own = render("cinim-storage", "cinim-storage", storageArgs, @["--set", "rqlite.enabled=false", "--set", "blobgate.rqliteUrl=http://db.example.test:4001"])
      check own.code == 0
      check "storage-rqlite" notin own.output
    removeDir(dir)
