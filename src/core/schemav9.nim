## Migration 9 of the schema (docs/database.md, 12.4, step M8 item 4): where the archive of the audit is. An anchor (`audit_anchors`, section 5.8) now names a **segment of the chain** that was written to a
## store: the store, the key of the object, its SHA-256 and the number of events in it, with the range of `seq` and the hash of the head that the table had already. `exported_at` is when the object was written
## and read back (0: not exported). A segment is made by `core/auditarchive.nim` for the events that are a week short of their term.
## (**Numbered 9 here, and 10 when it meets `runs.retry_of` of the other branch** (`m8-retry-archived`, also numbered 9 there): the second of the two to be merged is renumbered in its merge.)
import ./migrate

const v9* = Migration(version: 9, name: "the archive of the audit: the object of an anchor (docs/database.md, 12.4 M8)", statements: @[],
  addColumns: @[("audit_anchors", "store", "TEXT NOT NULL DEFAULT ''"), ("audit_anchors", "key", "TEXT NOT NULL DEFAULT ''"),
                ("audit_anchors", "sha256", "TEXT NOT NULL DEFAULT ''"), ("audit_anchors", "events", "INTEGER NOT NULL DEFAULT 0")])
