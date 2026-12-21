## Migration 12 of the schema (docs/database.md, 12.4; docs/settings.md `capacity_timeout`): how long a step whose Pod does not fit waits for room. `execution_profiles.capacity_timeout`, in seconds, 3600
## by default and 60 to 86400 (core/retrypolicy.nim `validate`). A Pod that the scheduler refuses for want of CPU or memory is not killed by `liveness_timeout` any more: it waits, and the steps of a run that are
## parallel go one after another where there is no room for them together; this is the bound of that wait (core/liveness.nim). The column is added to the rows that exist with the default.
import ./migrate

const v12* = Migration(version: 12, name: "capacity_timeout of an execution profile: how long a Pod that does not fit waits for room", statements: @[],
  addColumns: @[("execution_profiles", "capacity_timeout", "INTEGER NOT NULL DEFAULT 3600")])
