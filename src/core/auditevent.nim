## An event of the audit as the export sends it (docs/audit-export.md): one line of JSON, with the cursor of a sink and what a line of syslog needs to be made (the time and the severity).
## Made here and nowhere else, so that the line a sink gets, the line the outbox keeps (`core/audit.nim`) and the line the fetch call gives are the same.
import std/[json, times]

type Event* = object
  id*, at*: int64        ## `id`: the cursor of a sink (the id of the outbox row); for an event read from the audit itself it is the `seq`
  json*: string          ## the event as one line of JSON
  severity*: int

func severityOf*(outcome: string): int = (if outcome in ["ok", "no_role"]: 6 else: 4)

proc eventJson*(seq, at: int64; actor, action, target, outcome, detail: string; changed: bool): string =
  ## the event as one line of JSON, the form every sink and the export call give; written to the outbox with the event (`core/audit.nim`) and made again from `audit_events` for a fetch
  var e = %*{"id": seq, "time": fromUnix(at).utc.format("yyyy-MM-dd'T'HH:mm:ss'Z'"), "at": at, "source": "cinim", "type": "audit",
             "actor": actor, "action": action, "target": target, "outcome": outcome, "detail": detail}
  if changed: e["changed"] = %true
  $e
