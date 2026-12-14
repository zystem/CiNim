## docs/database.md, section 9: what core/restoredrill.nim decides without a database: the verdict of a drill, how a drill is reported, and the command's arguments.
import std/[unittest, json, os, strutils, times]
import core/restoredrill

suite "docs/database.md 9 the restore drill, without a database":
  test "NFR-007 a drill is good when every check is, and a drill with no check is not":
    check not verdict([])
    check verdict([Check(name: "a", ok: true)])
    check not verdict([Check(name: "a", ok: true), Check(name: "b", ok: false)])
  test "NFR-007 the report says the checks, their details, the lag and the counts":
    let r = DrillReport(ok: false, lagMs: 61000, checks: @[Check(name: "marker", ok: false, detail: "not there")], counts: %*{"runs": {"live": 3, "restored": 2}})
    let v = r.view
    check not v["ok"].getBool and v["backup_lag_ms"].getInt == 61000
    check v["checks"][0]["name"].getStr == "marker" and v["checks"][0]["detail"].getStr == "not there"
    check v["counts"]["runs"]["restored"].getInt == 2
    check not DrillReport(ok: true).view.hasKey("counts")
  test "NFR-007 the command refuses what it was not told, with exit code 2, and reads nothing from the network to do it":
    check runDrill(@[]) == 2
    check runDrill(@["nonsense"]) == 2
    check runDrill(@["begin"]) == 2                                    # no --live
    check runDrill(@["begin", "--live", "http://127.0.0.1:1"]) == 2    # no --out
    check runDrill(@["verify", "--live", "http://127.0.0.1:1"]) == 2   # no --restored and no --marker
  test "NFR-007 a marker file that is empty means the first step did not end: the second step fails and does not guess":
    let f = getTempDir() / ("trestoredrill-" & $getCurrentProcessId())
    writeFile(f, "")
    check runDrill(@["verify", "--live", "http://127.0.0.1:1", "--restored", "http://127.0.0.1:1", "--marker", f]) == 1
    removeFile(f)
  test "NFR-007 the arguments are read both as `--name value` and `--name=value`":
    # a begin that cannot reach any node ends at once with 1 (the nodes could not be listed), whichever way the arguments are written
    let f = getTempDir() / ("trestoredrill-b-" & $getCurrentProcessId())
    check runDrill(@["begin", "--live=http://127.0.0.1:1", "--out=" & f, "--timeout=1"]) == 1
    check runDrill(@["begin", "--live", "http://127.0.0.1:1", "--out", f, "--timeout", "1"]) == 1
    removeFile(f)
  test "NFR-007 a node that does not answer is not waited for longer than it was told":
    let t = epochTime()
    check not waitReady("http://127.0.0.1:1", 1, pollMs = 100)
    check epochTime() - t < 5.0
