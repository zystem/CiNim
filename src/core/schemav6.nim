## Migration 6 of the schema (docs/database.md, 12.4, step M5a): the settings of an audit sink that belong to its kind (the format and framing of syslog, the size of a datagram, the certificates of a TLS
## sink, the size and number of the files of a file sink) are kept in one column, `audit_sinks.options`, a JSON object. The sinks that exist keep what they did: the syslog sinks send RFC 3164, which is the
## only form of the first version of the export (and the only one Wazuh's syslog listener is known to read), a TCP sink one message to a line.
import ./migrate

const v6ddl = [
  "UPDATE audit_sinks SET options = json_object('format', 'rfc3164', 'max_bytes', 2048) WHERE url LIKE 'syslog+udp://%'",
  "UPDATE audit_sinks SET options = json_object('format', 'rfc3164', 'framing', 'newline') WHERE url LIKE 'syslog+tcp://%'",
]

const v6* = Migration(version: 6, name: "the options of an audit sink (docs/database.md, 12.4 M5a)", statements: @v6ddl,
  addColumns: @[("audit_sinks", "options", "TEXT NOT NULL DEFAULT '{}' CHECK (json_valid(options))")])
