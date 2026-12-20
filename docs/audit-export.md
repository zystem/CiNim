# Sending the audit log to other systems (D-97)

The audit log of the shard (`audit_events`, a chain of hashes, kept 90 days; who did what to whom and how it ended) can go to the systems that watch it. Six kinds of sink and a fetch, all driven by the **cursor** of each sink: the core
sends what is newer than the last event the receiver took, so an event is delivered at least once and in order. Every event is written also as one row of the outbox (topic `audit_export`,
`docs/database.md` 5.7) in the transaction of the event, and a sink's cursor is the **id of such a row**; the rows are kept for 7 days and never deleted before the slowest enabled sink has
passed them. A sink that is on and does not answer therefore holds the rows (look at `last_error` and `last_ok_at` in the list of sinks).

| Way | How |
|---|---|
| standard output | `PUT /api/v1/audit/sinks/node {"url": "stdout:"}`. One line of JSON to an event on the standard output of the core, for a collector that reads the logs of the node (Fluent Bit and the like). The lines are told from the core's own log by `"type":"audit"` and `"source":"cinim"`, which the core's own lines (plain text) do not have. The cursor moves when the lines were written. |
| a file | `PUT /api/v1/audit/sinks/disk {"url": "file:audit.log", "max_size": 10485760, "keep": 5}`. The same lines in `audit.log` of the directory the shard sets (`auditExport.fileVolume` of the chart: a volume that a collector reads too). The core turns the file over by size, because the image has no logrotate: `audit.log` becomes `audit.log.1`, that becomes `audit.log.2`, and so on up to `keep`, and the oldest is deleted; a line is never split between two files, and the file is flushed to the disk before the cursor moves. The name is a name, never a path. |
| syslog over UDP | `PUT /api/v1/audit/sinks/wazuh {"url": "syslog+udp://wazuh-manager.example:514", "format": "rfc3164"}`. One datagram to an event (RFC 5426). **A datagram can be lost, reordered or cut on the way and nothing tells the core: the events of a UDP sink are the responsibility of whoever chose UDP.** The answer of the API and the list of sinks say so (`warning`). The cursor moves when the datagram was sent. A line longer than `max_bytes` (default 2048, at least 480) is cut and says so (`"truncated": true`): see below. |
| syslog over TCP | `PUT /api/v1/audit/sinks/collector {"url": "syslog+tcp://collector.example:514"}`. RFC 5424 with octet counting (RFC 6587): the length of the message in octets, a space, the message; a message with a newline in it comes through whole. `"framing": "newline"` sends a message to a line, as the first version did. The cursor moves when the connection took the bytes. |
| syslog over TLS | `PUT /api/v1/audit/sinks/siem {"url": "syslog+tls://siem.example:6514", "ca_file": "ca.crt", "cert_file": "client.crt", "key_file": "client.key"}`. RFC 5425: TLS, the same frames as TCP. The certificate of the receiver is checked against the CA and against the name (`server_name`, else the host of the address); an expired one, one for another name and one of a CA that is not trusted are refused, the events stay where they were and the reason is in `last_error`. The files are names in the directory of the shard (`auditExport.tlsSecret` of the chart), never paths. |
| HTTP | `PUT /api/v1/audit/sinks/siem {"url": "https://siem.example/in", "token_env": "CINIM_AUDIT_TOKEN_SIEM"}`: lines of JSON, `Content-Type: application/x-ndjson`, `Authorization: Bearer <the variable>`. The variable is set on the core from a Secret of Kubernetes; its name must begin `CINIM_AUDIT_TOKEN_`. |
| fetch | `GET /api/v1/audit/export?after=<id>&limit=500`: the same lines, the oldest first; the id of the last is in `X-Audit-Last-Id`. |

## The settings of a sink

`PUT /api/v1/audit/sinks/{name}` takes these fields; one that does not belong to the kind of the sink is refused with the reason, and so is a field that is not on the list.

| Field | Kinds | Default | What it is |
|---|---|---|---|
| `url` | all | none: required | `stdout:`, `file:NAME`, `syslog+udp://host:port`, `syslog+tcp://host:port`, `syslog+tls://host:port`, `http://` or `https://`. |
| `enabled` | all | `true` | A sink that is off is not sent to and holds no events (it starts at the oldest row kept when it is switched on). |
| `from_start` | all | `false` | Only when the sink is made: `true` starts at the oldest event the outbox still holds, `false` at the newest. A sink that exists keeps its cursor. |
| `token_env` | HTTP | none | The name of an environment variable of the core that begins `CINIM_AUDIT_TOKEN_`. |
| `format` | the three syslog kinds | `rfc5424` | `rfc5424`, or `rfc3164` as the first version of the export sent it. **Wazuh's syslog listener is known to read `rfc3164` only; whether it reads RFC 5424 was not checked** (see below), so a Wazuh sink sets `rfc3164`. A TLS sink sends RFC 5424 only (RFC 5425). |
| `framing` | syslog over TCP | `octet` | `octet` (RFC 6587 octet counting) or `newline` (a message to a line). A TLS sink always counts octets. |
| `max_bytes` | syslog over UDP | `2048` | The size of a datagram, 480 to 65000 (RFC 5426: a receiver must take 480 and should take 2048). |
| `server_name` | syslog over TLS | the host of the address | The name the certificate of the receiver must have. |
| `ca_file` | syslog over TLS | none | The CA that signed the receiver's certificate: a file of the directory `CINIM_AUDIT_TLS_DIR`. With none, the trust of the image is used, and the image holds none. |
| `cert_file`, `key_file` | syslog over TLS | none | A client certificate, for a receiver that asks for one; both or neither. |
| `max_size` | file | `10485760` (10 MiB) | The size, in bytes (1024 to 1 GiB), at which the file is turned over. |
| `keep` | file | `5` | How many turned files are kept besides the current one, 1 to 100. The volume holds `keep + 1` times `max_size` at most. |

A file sink needs the directory `CINIM_AUDIT_FILE_DIR` on the core and a TLS file needs `CINIM_AUDIT_TLS_DIR`; the chart sets them when `auditExport.fileVolume` and `auditExport.tlsSecret` are set, and without them such a sink is refused at the `PUT`. A change of the settings of a sink takes effect at the next beat of the loop of the triggers (every 20 seconds), with no restart.

`GET /api/v1/audit/sinks` shows each sink with its settings, its cursor (the id of a row of the outbox), when it last succeeded and the last error; a UDP sink carries `warning`. `PUT` and `DELETE` need `audit.export` (the shard's administrators), `GET` needs `audit.read`.

## What a sink is sent, and when the cursor moves

The lines of syslog carry the event as one line of JSON (the line below), in the message: RFC 5424 is `<PRI>1 TIME HOST cinim-audit - audit - MESSAGE` (facility local0, severity 6 for `ok` and `no_role`, 4 for the others; the host is the `HOSTNAME` of the pod, made fit for the header; a message that is not plain ASCII starts with the byte order mark of section 6.4).
Each kind says when the cursor moves, and so what "delivered" means: **TCP, TLS and HTTP: when the connection took the bytes (a syslog receiver does not acknowledge a message, so a receiver that dies after it took them has lost them); UDP: when the datagrams were sent; `stdout` and `file`: when the lines were written (and, for a file, flushed to the disk)**. A core that dies between the write and the cursor sends the batch again: delivery is at least once, and the receiver tells a repeat by the `id` of the event.
An event that does not fit a datagram is cut by the rule of `fitJson`: the same event with `"truncated": true` and a `detail`, then a `target`, then an `actor` that are cut as far as it takes, never in the middle of a character, so that the line is JSON still; with a datagram of the default size no event is cut (an event is at most about 1 KiB), and with `max_bytes` of 480 one with a long detail is.

One event:

```json
{"id":12,"time":"2026-10-30T09:15:04Z","at":1793351704,"source":"cinim","type":"audit","actor":"user:ann","action":"access","target":"DELETE /api/v1/runs/x","outcome":"denied","detail":"needs run.delete"}
```

`outcome` is `ok`, `failed`, `denied`, `throttled`, `no_role`... The old and the new value of a variable (`before`, `after`) are never sent; `"changed": true` says there were.

## Wazuh

Wazuh has no HTTP intake for events: its manager takes logs from agents and from its **syslog listener**. So the way is syslog.

1. On the manager, allow the core to send (in `ossec.conf`):

   ```xml
   <remote>
     <connection>syslog</connection>
     <port>514</port>
     <protocol>udp</protocol>
     <allowed-ips>10.0.0.0/8</allowed-ips>
   </remote>
   ```

2. Copy `deploy/examples/wazuh/cinim_decoders.xml` to `/var/ossec/etc/decoders/` and `cinim_rules.xml` to `/var/ossec/etc/rules/`, and restart the manager.
3. `PUT /api/v1/audit/sinks/wazuh {"url": "syslog+udp://<manager>:514", "format": "rfc3164"}`.

What was checked (Wazuh 4.9.2): the lines of the formatter through `wazuh-logtest`, and sent by UDP to a manager with the listener above; the alerts 100500 (every event), 100501 (denied), 100502 and 100503
(wrong password, throttled) and 100510 (access changed) were raised. Two things learned: the priority `<134>` is removed by the listener, so the pre-decoder finds the host and the program name;
`action` and `id` are static fields of Wazuh, so a rule cannot name them with `<field>`: the rules look for the action in the text of the event (`<match>"action":"login"</match>`).

Not checked: TCP to Wazuh; **whether the syslog listener of Wazuh reads RFC 5424** (no Wazuh was at hand on 2026-12-20; a search of the web found no statement that it does, and one report of trouble with the RFC 5424 of FreeBSD, so `format` stays `rfc3164` for a Wazuh sink); other collectors (Filebeat, Vector, Loki, Splunk HEC).
