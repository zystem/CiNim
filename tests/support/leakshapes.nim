## NFR-013: shapes of code that lose memory because of the compiler (Nim 2.2.4, 2.2.12 and 2.4.0, shown 2026-11-29 with LeakSanitizer). A heap value that a variable holds is not freed when
## `compiler/injectdestructors.nim` writes the new one over it as a plain copy of bytes, which it does:
##   - for every `return value`: what `result` held is lost;
##   - for an assignment that it takes for the first one: the variable (`result`, or a local declared with no value) was only appended to inside a loop or a branch, and is assigned later in the block
##     that declares it.
## The cure in code: build in a local and end with it (`return local`, `result = local`), or `reset(result)` just before the `return`.
## This reads the syntax tree with the compiler's own parser, so it knows no types: it sees `add`, `&=`, `incl` and `[...] =`; a value put there through a `var` parameter it does not see (a run of
## LeakSanitizer does, on the paths that the tests execute). The program that imports it needs `--path:"$nim"` (its `.nim.cfg`).
## The rule for `return value` is stricter than the compiler on purpose: whether a form of `return` loses the old value or frees it depends on how the value is built (a tuple made of temporaries is
## moved in with `=sink`), which the syntax does not tell. A `reset(result)` that was not needed costs nothing.
import std/[strutils, sets, sequtils]
import compiler/[parser, ast, idents, options, llstream, pathutils, renderer, lineinfos]

type Shape* = tuple[line: int, routine, why: string]

const
  routineKinds = {nkProcDef, nkFuncDef, nkMethodDef, nkConverterDef, nkIteratorDef}
  innerKinds = routineKinds + {nkLambda, nkDo, nkTemplateDef, nkMacroDef}
  loopKinds = {nkForStmt, nkWhileStmt}
  blockKinds = loopKinds + {nkIfStmt, nkWhenStmt, nkCaseStmt, nkTryStmt, nkBlockStmt}
  appends = ["add", "incl", "addLast", "addFirst"]

proc name(n: PNode): string =
  var m = n
  while m != nil and m.kind in {nkPostfix, nkPragmaExpr, nkAccQuoted} and m.safeLen > 0:
    m = if m.kind == nkPostfix: m[1] else: m[0]
  if m != nil and m.kind == nkIdent: m.ident.s else: ""

proc rootName(n: PNode): string =
  var m = n
  while m != nil and m.kind in {nkDotExpr, nkBracketExpr} and m.safeLen > 0: m = m[0]
  name(m)

proc mentions(n: PNode; who: string): bool =
  if n == nil: return false
  if n.kind == nkIdent: return n.ident.s == who
  if n.kind notin {nkNone..nkNilLit}:
    for c in n:
      if mentions(c, who): return true

proc appendTarget(n: PNode): string =
  ## the variable that `n` appends to, or ""
  case n.kind
  of nkCall, nkCommand:
    if n.len > 0 and n[0].kind == nkDotExpr and n[0].len == 2 and name(n[0][1]) in appends: return rootName(n[0][0])
    if n.len > 1 and name(n[0]) in appends: return rootName(n[1])
  of nkInfix:
    if n.len == 3 and name(n[0]) == "&=": return rootName(n[1])
  of nkAsgn:
    if n.len == 2 and n[0].kind == nkBracketExpr: return rootName(n[0])
  else: discard
  ""

proc appendsInside(n: PNode; who: string): bool =
  if n == nil or n.kind in innerKinds: return false
  if appendTarget(n) == who: return true
  if n.kind notin {nkNone..nkNilLit}:
    for c in n:
      if appendsInside(c, who): return true

proc appendsAndGoesOn(n: PNode; who: string): bool =
  ## an append to `who` after which the routine may go on past `n`: a branch that ends with its own `return` or `raise` does not reach what comes later
  if n == nil or n.kind in innerKinds: return false
  if appendTarget(n) == who: return true
  if n.kind in {nkNone..nkNilLit}: return false
  if n.kind == nkStmtList:
    var held = false
    for c in n:
      if c.kind in {nkReturnStmt, nkRaiseStmt}: return false
      if appendsAndGoesOn(c, who): held = true
    return held
  for c in n:
    if appendsAndGoesOn(c, who): return true

proc header(n: PNode): PNode =
  ## what of a block is evaluated whether or not its body runs: the first condition of an `if`, the condition of a `while`, what a `for` goes over, the value of a `case`
  case n.kind
  of nkIfStmt, nkWhenStmt: (if n.safeLen > 0 and n[0].safeLen > 1: n[0][0] else: nil)
  of nkWhileStmt, nkCaseStmt: (if n.safeLen > 0: n[0] else: nil)
  of nkForStmt: (if n.safeLen > 1: n[^2] else: nil)
  else: nil

proc isReset(n: PNode): bool =
  n.kind in {nkCall, nkCommand} and n.len == 2 and name(n[0]) == "reset" and name(n[1]) == "result"

proc writesResult(n: PNode): bool =
  ## an append, or an assignment of something that may be on the heap, to `result` or a part of it
  if appendTarget(n) == "result": return true
  if n.kind != nkAsgn or n.len != 2 or rootName(n[0]) != "result": return false
  let v = n[1]
  if v.kind in {nkCharLit .. nkNilLit} or name(v) in ["true", "false"]: return false
  not (v.kind == nkPrefix and v.len == 2 and name(v[0]) == "@" and v[1].kind == nkBracket and v[1].len == 0)

proc returns(n: PNode; held: var bool; routine: string; found: var seq[Shape]) =
  ## `held`: `result` may hold something that was written into it
  if n == nil or n.kind in innerKinds: return
  if writesResult(n): held = true
  if isReset(n): held = false
  if n.kind in loopKinds and not held and appendsInside(n, "result"): held = true     # a loop comes round: a `return` above the `add` runs after it
  if n.kind == nkReturnStmt and n.len == 1 and n[0].kind != nkEmpty and held and renderTree(n[0]) != "result":
    var value = n[0]
    if value.kind == nkAsgn and value.len == 2 and name(value[0]) == "result": value = value[1]     # the parser's form of `return x` in some versions
    found.add (n.info.line.int, routine, "`return value` after `result` was written into: what it held is lost (`reset(result)` just before it)")
  if n.kind notin {nkNone..nkNilLit}:
    if n.kind == nkStmtList:
      var i = 0
      while i < n.len:
        if i + 1 < n.len and isReset(n[i]) and n[i + 1].kind == nkReturnStmt:     # `reset(result)` just before a `return` clears it for that path only
          if n[i + 1].len == 1 and mentions(n[i + 1][0], "result"):
            found.add (n[i + 1].info.line.int, routine, "the returned value reads `result` after it was reset")
          i += 2
          continue
        returns(n[i], held, routine, found)
        inc i
    elif n.kind in {nkIfStmt, nkCaseStmt, nkWhenStmt, nkTryStmt}:
      # the branches exclude each other: what one appended is not held in the next
      var after = held
      for c in n:
        var here = held
        returns(c, here, routine, found)
        if here and not (c.safeLen > 0 and c[^1].kind == nkStmtList and c[^1].safeLen > 0 and c[^1][^1].kind in {nkReturnStmt, nkRaiseStmt}): after = true
      held = after
    else:
      for c in n: returns(c, held, routine, found)

proc lateAssignments(body: PNode; routine: string; hasResult: bool; found: var seq[Shape]) =
  ## The compiler takes an assignment for the first one when nothing at the level of the declaration has mentioned the variable: what happened inside a loop or a branch it does not count.
  if body.kind != nkStmtList: return
  var untouched = initHashSet[string]()     # declared in this block with no value, and not mentioned at its level since
  var grown = initHashSet[string]()         # of them, appended to inside a loop or a branch
  if hasResult: untouched.incl "result"
  for s in body:
    if s.kind == nkVarSection:
      for d in s:
        if d.kind == nkIdentDefs and d[^1].kind == nkEmpty:
          for i in 0 ..< d.len - 2: untouched.incl name(d[i])
    elif s.kind in blockKinds:
      let head = header(s)
      for who in toSeq(untouched):
        if mentions(head, who):
          untouched.excl who
          grown.excl who
        elif appendsAndGoesOn(s, who): grown.incl who
    elif s.kind == nkAsgn and s.len == 2:
      let who = name(s[0])
      if who in grown and not mentions(s[1], who):
        found.add (s.info.line.int, routine, "`" & who & " = value` after it was appended to only in a loop or a branch: what it held is lost")
      for w in toSeq(untouched):
        if w == who or mentions(s[1], w):
          untouched.excl w
          grown.excl w
    else:
      for who in toSeq(untouched):
        if mentions(s, who):
          untouched.excl who
          grown.excl who

proc walkRoutines(n: PNode; found: var seq[Shape]) =
  if n == nil: return
  if n.kind in routineKinds and n.len > 6 and n[6].kind != nkEmpty:
    let routine = name(n[0])
    let hasResult = n[3].kind == nkFormalParams and n[3].len > 0 and n[3][0].kind != nkEmpty
    if hasResult:
      var held = false
      returns(n[6], held, routine, found)
    lateAssignments(n[6], routine, hasResult, found)
  if n.kind notin {nkNone..nkNilLit}:
    for c in n: walkRoutines(c, found)

proc parseNim(source, file: string): PNode =
  let conf = newConfigRef()
  conf.errorMax = high(int)
  var p: Parser
  openParser(p, AbsoluteFile(file), llStreamOpen(source), newIdentCache(), conf)
  result = parseAll(p)
  closeParser(p)

proc leakShapes*(source: string; file = "source.nim"): seq[Shape] =
  walkRoutines(parseNim(source, file), result)

proc threadStarts(n: PNode; found: var seq[Shape]) =
  if n == nil: return
  if n.kind in routineKinds + {nkLambda} and n.len > 6 and n[4].kind == nkPragma and n[6].kind != nkEmpty:
    var isThread = false
    for p in n[4]:
      if name(p) == "thread": isThread = true
    if isThread:
      let body = n[6]
      var first = body
      if body.kind == nkStmtList:
        for c in body:
          if c.kind != nkCommentStmt:
            first = c
            break
      if renderTree(first).replace("\n", " ").splitWhitespace.join(" ") != "defer: GC_fullCollect()":
        found.add (n.info.line.int, name(n[0]), "a thread that does not start with `defer: GC_fullCollect()`: what ORC keeps for it is lost when it ends")
  if n.kind notin {nkNone..nkNilLit}:
    for c in n: threadStarts(c, found)

proc threadsWithoutCollect*(source: string; file = "source.nim"): seq[Shape] =
  threadStarts(parseNim(source, file), result)
