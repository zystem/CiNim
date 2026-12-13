## The time of the database: milliseconds UTC (docs/database.md, section 4, principle 10). Every time column of schema v1 is an `INTEGER` of these; a value that is compared with a column is made
## with `nowMs`, never with `toUnix` (that is seconds: a comparison with it is wrong by a factor of a thousand and no error says so).
import std/times

proc nowMs*(): int64 =
  let t = getTime()
  t.toUnix * 1000 + t.nanosecond div 1_000_000

proc toMs*(t: Time): int64 = t.toUnix * 1000 + t.nanosecond div 1_000_000

const secondMs* = 1000'i64
const minuteMs* = 60 * secondMs
const hourMs* = 60 * minuteMs
const dayMs* = 24 * hourMs
