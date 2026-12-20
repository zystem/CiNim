## A reader of syslog for the tests of the audit sinks (core/auditsyslog.nim): RFC 5424 into its fields (section 6: PRI, VERSION, TIMESTAMP, HOSTNAME, APP-NAME, PROCID, MSGID, STRUCTURED-DATA, MSG) and the
## octet-counting frames of RFC 6587. A test compares fields, not substrings of the text: a line that only looks like syslog fails here.
import std/[strutils, times, parseutils]

type Syslog5424* = object
  pri*, version*: int
  facility*, severity*: int
  timestamp*, host*, app*, procId*, msgId*, sd*, msg*: string
  hasBom*: bool

proc parse5424*(line: string): tuple[ok: bool, why: string, m: Syslog5424] =
  ## `ok` false, with the reason, for anything that is not RFC 5424 as the sinks write it
  var i = 0
  if line.len < 3 or line[0] != '<': return (false, "no <PRI>", Syslog5424())
  var pri = 0
  let n = parseInt(line, pri, 1)
  i = 1 + n
  if n == 0 or n > 3 or i >= line.len or line[i] != '>' or pri > 191: return (false, "bad PRI", Syslog5424())
  inc i
  var m = Syslog5424(pri: pri, facility: pri div 8, severity: pri mod 8)
  var ver = 0
  let nv = parseInt(line, ver, i)
  if nv == 0 or ver != 1: return (false, "the version is not 1", m)
  m.version = ver
  i += nv
  proc field(name: string): string =
    ## a field up to the next space, which must be there
    if i >= line.len or line[i] != ' ': return ""
    inc i
    let start = i
    while i < line.len and line[i] != ' ': inc i
    result = line[start ..< i]
  m.timestamp = field("timestamp")
  m.host = field("host")
  m.app = field("app")
  m.procId = field("procid")
  m.msgId = field("msgid")
  if m.timestamp.len == 0 or m.host.len == 0 or m.app.len == 0 or m.procId.len == 0 or m.msgId.len == 0: return (false, "a header field is missing", m)
  try: discard parse(m.timestamp, "yyyy-MM-dd'T'HH:mm:ss'Z'", utc())
  except CatchableError: return (false, "the timestamp is not RFC 3339 in UTC: " & m.timestamp, m)
  if m.host.len > 255 or m.app.len > 48 or m.procId.len > 128 or m.msgId.len > 32: return (false, "a header field is too long", m)
  for f in [m.host, m.app, m.procId, m.msgId]:
    for ch in f:
      if ch notin {'!' .. '~'}: return (false, "a header field has a character that is not printable ASCII", m)
  if i >= line.len or line[i] != ' ': return (false, "no STRUCTURED-DATA", m)
  inc i
  if i < line.len and line[i] == '-':
    m.sd = "-"
    inc i
  elif i < line.len and line[i] == '[':
    let start = i
    while i < line.len and line[i] == '[':
      inc i
      while i < line.len and line[i] != ']':
        if line[i] == '\\': inc i
        inc i
      if i >= line.len: return (false, "an element of STRUCTURED-DATA is not closed", m)
      inc i
    m.sd = line[start ..< i]
  else:
    return (false, "STRUCTURED-DATA is - or [elements]", m)
  if i < line.len:
    if line[i] != ' ': return (false, "no space before MSG", m)
    inc i
    m.msg = line[i .. ^1]
    if m.msg.startsWith("\xEF\xBB\xBF"):
      m.hasBom = true
      m.msg = m.msg[3 .. ^1]
  (true, "", m)

proc deframe*(data: string): tuple[ok: bool, messages: seq[string], rest: string] =
  ## RFC 6587, 3.4.1: `MSG-LEN SP SYSLOG-MSG`, message after message; `rest` is a frame that is not whole yet; `ok` is false for a length that is not a number or that has a leading zero
  var msgs: seq[string]
  var i = 0
  var ok = true
  while i < data.len:
    var n = 0
    let digits = parseInt(data, n, i)
    if digits == 0 or digits > 7 or (digits > 1 and data[i] == '0') or n == 0:
      ok = false
      break
    if i + digits >= data.len: break
    if data[i + digits] != ' ':
      ok = false
      break
    let start = i + digits + 1
    if start + n > data.len: break
    msgs.add data[start ..< start + n]
    i = start + n
  result.ok = ok
  result.messages = msgs
  result.rest = if i < data.len: data[i .. ^1] else: ""
