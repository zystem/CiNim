## The lines of syslog that the sinks of the audit send (docs/audit-export.md): RFC 3164 as the first version of the export sent it, and RFC 5424 with the framing of RFC 6587 (octet counting, or a line
## to a message) over TCP, RFC 5425 (TLS) and RFC 5426 (UDP). The message is the event as one line of JSON in both. Pure text: nothing here touches a socket or the database.
import std/[json, strutils, times]
import ./auditevent

const
  facilityLocal0 = 16
  appName* = "cinim-audit"
  minDatagram* = 480            ## RFC 5426, 3.2: every receiver must take a datagram of this size; what is cut to it is cut for every receiver
  maxDatagram* = 65000
  defaultDatagram* = 2048       ## RFC 5426, 3.2: a receiver should take this much on IPv4
  bom = "\xEF\xBB\xBF"          ## RFC 5424, 6.4: the message starts with it when it is UTF-8 text that is not plain ASCII

func priority(e: Event): int = facilityLocal0 * 8 + e.severity

func headerHost*(host: string): string =
  ## RFC 5424, 6.2.4: the host name is printable ASCII with no space, at most 255 characters; "-" when there is none
  for ch in host:
    if ch in {'!' .. '~'}: result.add ch
    if result.len == 255: break
  if result.len == 0: result = "-"

func clipUtf8*(s: string; n: int): string =
  ## at most `n` bytes of `s`, never in the middle of a character
  if n >= s.len: return s
  var cut = max(n, 0)
  while cut > 0 and (ord(s[cut]) and 0xC0) == 0x80: dec cut
  s[0 ..< cut]

proc fitJson*(line: string; maxBytes: int): string =
  ## `line` itself when it is at most `maxBytes`; else the same event with `"truncated": true` and a `detail`, then a `target`, then an `actor` that were cut as far as it takes (a line of JSON that is cut in
  ## the middle is no JSON), and the event that says only what it was if even that is not enough
  if line.len <= maxBytes: return line
  var j = try: parseJson(line) except CatchableError: return clipUtf8(line, maxBytes)
  if j.kind != JObject: return clipUtf8(line, maxBytes)
  j["truncated"] = %true
  for key in ["detail", "target", "actor"]:
    if not j.hasKey(key) or j[key].kind != JString: continue
    let over = len($j) - maxBytes
    if over <= 0: break
    j[key] = %clipUtf8(j[key].getStr, max(0, j[key].getStr.len - over))
  if len($j) <= maxBytes: return $j
  let small = %*{"id": j{"id"}, "at": j{"at"}, "type": "audit", "truncated": true}
  if len($small) <= maxBytes: $small else: clipUtf8($small, maxBytes)

proc rfc3164*(e: Event; host: string; maxBytes = 0): string =
  ## `<PRI>Mon dd hh:mm:ss host tag: message`, facility local0; the day is padded with a space, the time is UTC. The form of the first version of the export, and what Wazuh's syslog listener is known to read.
  let t = fromUnix(e.at).utc
  let day = if t.monthday < 10: " " & $t.monthday else: $t.monthday
  let head = "<" & $priority(e) & ">" & t.format("MMM") & " " & day & " " & t.format("HH:mm:ss") & " " & host & " " & appName & ": "
  head & (if maxBytes > 0: fitJson(e.json, maxBytes - head.len) else: e.json)

proc rfc5424*(e: Event; host: string; maxBytes = 0): string =
  ## `<PRI>1 TIMESTAMP HOST cinim-audit - audit - MESSAGE` (RFC 5424, 6): version 1, the time in UTC to the second, no process id, the message id `audit`, no structured data. With `maxBytes` the whole
  ## message is cut to it (`fitJson`): a datagram has a size.
  let t = fromUnix(e.at).utc
  let head = "<" & $priority(e) & ">1 " & t.format("yyyy-MM-dd'T'HH:mm:ss") & "Z " & headerHost(host) & " " & appName & " - audit - "
  var msg = e.json
  var ascii = true
  for ch in msg:
    if ord(ch) > 127: ascii = false; break
  let room = if maxBytes > 0: maxBytes - head.len - (if ascii: 0 else: bom.len) else: 0
  if maxBytes > 0: msg = fitJson(msg, room)
  head & (if ascii: "" else: bom) & msg

func octetFrame*(message: string): string =
  ## RFC 6587, 3.4.1: the length of the message in octets, a space, the message; what a receiver can read even if a message has a newline in it
  $message.len & " " & message
