## D-97, docs/database.md 12.4 (step M5a), AUD-005: the lines of syslog of the audit sinks (core/auditsyslog.nim) and the settings of a sink (core/auditexport.nim `parseSink`). The lines are read back with a parser of
## RFC 5424 and of the frames of RFC 6587 (tests/support/syslogparse.nim): fields are compared, not substrings. The sockets are tests/integration/tauditsinks.nim.
import std/[unittest, json, strutils, os, times]
import core/[auditexport, auditsyslog, auditevent]
import ../support/syslogparse

proc event(seq: int; outcome = "ok"; detail = "dev"; at = 1793305426'i64; actor = "user:ann"): Event =
  Event(id: seq, at: at, severity: severityOf(outcome), json: eventJson(seq, at, actor, "member.set", "bob-" & $seq, outcome, detail, false))

suite "AUD-005 RFC 5424 lines":
  test "AUD-005 the line has every field of RFC 5424, the priority of local0 and the severity of the outcome, and the message is the event":
    let e = event(7)
    let p = parse5424(rfc5424(e, "core-0"))
    check p.ok
    check p.m.pri == 134 and p.m.facility == 16 and p.m.severity == 6 and p.m.version == 1
    check p.m.timestamp == "2026-10-29T20:23:46Z" and p.m.host == "core-0" and p.m.app == "cinim-audit" and p.m.procId == "-" and p.m.msgId == "audit" and p.m.sd == "-"
    check not p.m.hasBom and parseJson(p.m.msg) == parseJson(e.json)
    check parse5424(rfc5424(event(8, "denied"), "h")).m.pri == 132
  test "AUD-005 a host name that has a space or is empty is made fit for the header: printable ASCII with no space, or -":
    check parse5424(rfc5424(event(1), "core 0\n")).m.host == "core0"
    check parse5424(rfc5424(event(1), "")).m.host == "-"
    check headerHost("ä") == "-" and headerHost("x".repeat(300)).len == 255
  test "AUD-005 a message that is not plain ASCII starts with the byte order mark, and the parser reads it back":
    let e = event(2, detail = "пароль неверный")
    let p = parse5424(rfc5424(e, "h"))
    check p.ok and p.m.hasBom and parseJson(p.m.msg)["detail"].getStr == "пароль неверный"
  test "AUD-005 the parser refuses what is not RFC 5424 (so that a line that only looks like it fails the tests)":
    for bad in ["", "no priority", "<999>1 2026-10-29T20:23:46Z h a - m - x", "<134>2 2026-10-29T20:23:46Z h a - m - x", "<134>1 yesterday h a - m - x", "<134>1 2026-10-29T20:23:46Z h a - m", "<134>1 2026-10-29T20:23:46Z h a - m x",
                syslogLine(event(1), "h")]:
      check not parse5424(bad).ok
  test "AUD-005 RFC 3164 is the line the first version sent, byte for byte":
    check syslogLine(Event(id: 7, at: 1793305426, json: """{"id":7}""", severity: 4), "core-0") == "<132>Oct 29 20:23:46 core-0 cinim-audit: {\"id\":7}"
    check syslogLine(Event(id: 1, at: 1791073206, json: "{}", severity: 6), "h") == "<134>Oct  4 00:20:06 h cinim-audit: {}"

suite "AUD-005 the frames of RFC 6587":
  test "AUD-005 octet counting: the length in octets, a space, the message; a message with a newline or a multi-byte character comes back whole":
    let a = rfc5424(event(1), "h")
    let b = rfc5424(event(2, detail = "a\nb ü"), "h")
    check octetFrame("abc") == "3 abc"
    let d = deframe(octetFrame(a) & octetFrame(b))
    check d.ok and d.messages == @[a, b] and d.rest == ""
    check parse5424(d.messages[1]).ok
  test "AUD-005 a frame that is not whole is left as the rest, and a length that is not a number or has a leading zero is refused":
    let a = octetFrame("hello")
    let d = deframe(a & a[0 .. 3])
    check d.ok and d.messages == @["hello"] and d.rest == a[0 .. 3]
    check not deframe("x5 hello").ok and not deframe("05 hello").ok and not deframe("5hello").ok

suite "AUD-005 a datagram has a size":
  test "AUD-005 a line that fits is not touched":
    let e = event(1)
    check fitJson(e.json, 4000) == e.json
  test "AUD-005 a line that does not fit is the same event with truncated true, cut where it can be (the detail first), and it is JSON still":
    let e = event(3, detail = "d".repeat(300))
    for limit in [e.json.len - 1, e.json.len - 60, 300, 250]:
      let cut = fitJson(e.json, limit)
      check cut.len <= limit
      let j = parseJson(cut)
      check j["truncated"].getBool and j["id"].getInt == 3 and j["action"].getStr == "member.set"
    check parseJson(fitJson(e.json, e.json.len - 60))["detail"].getStr.len < 300
  test "AUD-005 a cut never breaks a character in two":
    let e = event(4, detail = "ж".repeat(150))
    for limit in 240 .. 330:
      let cut = fitJson(e.json, limit)
      check cut.len <= limit
      check parseJson(cut)["truncated"].getBool or cut == e.json
  test "AUD-005 an event too big for the datagram even with no detail is cut to what says what it was":
    let e = event(5, detail = "d".repeat(300), actor = "a".repeat(100))
    let cut = fitJson(e.json, 80)
    check cut.len <= 80
    check parseJson(cut)["truncated"].getBool
  test "AUD-005 a whole datagram, header and all, is at most the size asked, and the parser reads it":
    let e = event(6, detail = "d".repeat(300), actor = "a".repeat(100))
    check e.json.len > 400
    for format in ["rfc5424", "rfc3164"]:
      let line = if format == "rfc5424": rfc5424(e, "core-0", 400) else: rfc3164(e, "core-0", 400)
      check line.len <= 400
      let msg = if format == "rfc5424": (let p = parse5424(line); check p.ok; p.m.msg) else: line[line.find("cinim-audit: ") + 13 .. ^1]
      check parseJson(msg)["truncated"].getBool

suite "D-97 the settings of a sink":
  setup:
    putEnv(fileDirEnv, getTempDir())
    putEnv(tlsDirEnv, getTempDir())
  proc sink(url: string; extra: JsonNode = nil): tuple[sink: Sink, error: string] =
    var j = %*{"url": url}
    if extra != nil:
      for k, v in extra.pairs: j[k] = v
    parseSink("s", j)
  test "D-97 each kind is taken with its defaults":
    check sink("stdout:").error == "" and sinkKind("stdout:") == "stdout"
    let f = sink("file:audit.log")
    check f.error == "" and f.sink.fileMaxBytes == 10 * 1024 * 1024 and f.sink.fileKeep == 5
    let u = sink("syslog+udp://h:514")
    check u.error == "" and u.sink.format == "rfc5424" and u.sink.maxBytes == 2048
    let t = sink("syslog+tcp://h:514")
    check t.error == "" and t.sink.format == "rfc5424" and t.sink.framing == "octet"
    let l = sink("syslog+tls://h:6514")
    check l.error == "" and l.sink.format == "rfc5424" and l.sink.framing == "octet"
    check sink("https://siem.example/in", %*{"token_env": "CINIM_AUDIT_TOKEN_X"}).error == ""
  test "D-97 the options of a kind are taken and kept in the column":
    let t = sink("syslog+tcp://h:514", %*{"format": "rfc3164", "framing": "newline"})
    check t.error == "" and t.sink.optionsJson == %*{"format": "rfc3164", "framing": "newline"}
    let u = sink("syslog+udp://h:514", %*{"max_bytes": 480})
    check u.error == "" and u.sink.maxBytes == 480
    let l = sink("syslog+tls://h:6514", %*{"server_name": "audit.example", "ca_file": "ca.pem", "cert_file": "c.pem", "key_file": "c.key"})
    check l.error == "" and l.sink.optionsJson["ca_file"].getStr == "ca.pem" and l.sink.optionsJson["server_name"].getStr == "audit.example"
    let f = sink("file:a-1.log", %*{"max_size": 2048, "keep": 3})
    check f.error == "" and f.sink.fileMaxBytes == 2048 and f.sink.fileKeep == 3
  test "D-97 what is wrong is refused with a reason: an option of another kind, an unknown field, a value out of range":
    for (url, extra) in [("stdout:", %*{"format": "rfc5424"}), ("https://x", %*{"framing": "octet"}), ("syslog+udp://h:514", %*{"framing": "octet"}), ("syslog+tcp://h:514", %*{"max_bytes": 600}),
                         ("syslog+udp://h:514", %*{"token_env": "CINIM_AUDIT_TOKEN_X"}), ("file:a.log", %*{"ca_file": "x"}), ("syslog+tcp://h:514", %*{"nonsense": 1}),
                         ("syslog+udp://h:514", %*{"max_bytes": 100}), ("syslog+udp://h:514", %*{"max_bytes": 70000}), ("syslog+udp://h:514", %*{"max_bytes": "big"}),
                         ("syslog+tcp://h:514", %*{"format": "rfc9999"}), ("syslog+tcp://h:514", %*{"framing": "chunked"}), ("file:a.log", %*{"max_size": 10}), ("file:a.log", %*{"keep": 0}),
                         ("file:a.log", %*{"keep": 101}), ("syslog+tls://h:6514", %*{"format": "rfc3164"}), ("syslog+tls://h:6514", %*{"cert_file": "c.pem"}), ("syslog+tls://h:6514", %*{"key_file": "c.key"}),
                         ("syslog+tls://h:6514", %*{"ca_file": "../etc/passwd"}), ("syslog+tls://h:6514", %*{"ca_file": "/etc/ssl/ca.pem"}), ("syslog+tcp://h", newJObject()), ("syslog+tcp://h:0", newJObject()),
                         ("ftp://x", newJObject()), ("stdout", newJObject())]:
      check sink(url, extra).error.len > 0
  test "D-97 a file sink is a name, never a path, and needs the directory the shard sets; a TLS file needs the directory of certificates":
    for bad in ["file:", "file:../a", "file:a/b", "file:.hidden", "file:a b", "file:" & "x".repeat(65), "file:a..b"]:
      check sink(bad).error.len > 0
    delEnv(fileDirEnv)
    check "no directory for file sinks" in sink("file:a.log").error
    delEnv(tlsDirEnv)
    check "no directory for certificates" in sink("syslog+tls://h:6514", %*{"ca_file": "ca.pem"}).error
    check sink("syslog+tls://h:6514").error == ""                    # no file asked for: the trust of the system is used
  test "D-97 only a UDP sink carries the warning, in the list and in the answer":
    check sink("syslog+udp://h:514").sink.view["warning"].getStr.contains("lost")
    check not sink("syslog+tcp://h:514").sink.view.hasKey("warning") and not sink("file:a.log").sink.view.hasKey("warning")
  test "D-97 the name of a sink is lowercase letters, digits, - and _":
    check parseSink("Bad Name", %*{"url": "stdout:"}).error.len > 0 and parseSink("", %*{"url": "stdout:"}).error.len > 0

suite "D-97 the page of the sinks names every kind and every setting":
  let page = readFile(currentSourcePath.parentDir / ".." / ".." / "docs" / "audit-export.md")
  test "D-97 each kind of sink has a line in the table of docs/audit-export.md":
    let literal = {"stdout": "`stdout:`", "file": "`file:", "syslog-udp": "syslog+udp://", "syslog-tcp": "syslog+tcp://", "syslog-tls": "syslog+tls://", "http": "`https://"}
    check literal.len == sinkKinds.len
    for (kind, lit) in literal:
      check kind in sinkKinds
      var found = false
      for line in page.splitLines:
        if line.startsWith("|") and lit in line and not line.startsWith("| Way"): found = true
      check found
  test "D-97 each setting of a sink is written on the page":
    for k in knownFields: check ("`" & k & "`") in page
