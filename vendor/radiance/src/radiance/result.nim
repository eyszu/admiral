## Result sets and rows.

import std/[options, tables, strutils, times, unicode]
import errors, values, suggest

type
  Column* = object
    name*: string
    typeName*: string   ## database type name, e.g. "int4" or "VARCHAR"
    typeId*: int        ## PostgreSQL type OID or MySQL column type
    flags*: int         ## MySQL column flags
    charset*: int       ## MySQL character set number
    decimals*: int

  ColumnSet* = ref object
    list*: seq[Column]
    index: Table[string, int]

  Row* = object
    meta*: ColumnSet
    values*: seq[SqlValue]

  Cell* = object
    ## A value that remembers its column, so conversion errors can name it.
    column*: string
    value*: SqlValue

  ResultSet* = ref object
    ## A reference, so passing large results around costs nothing.
    meta*: ColumnSet
    rows*: seq[Row]
    affectedRows*: int64    ## rows changed (or matched, for UPDATE)
    lastInsertId*: uint64   ## MySQL/MariaDB only; use RETURNING on PostgreSQL
    command*: string        ## PostgreSQL command tag, e.g. "INSERT 0 1"

proc newColumnSet*(cols: seq[Column]): ColumnSet =
  result = ColumnSet(list: cols)
  for i, c in cols:
    if c.name notin result.index: result.index[c.name] = i

proc columns*(r: ResultSet): seq[string] =
  if r.meta != nil:
    for c in r.meta.list: result.add c.name

proc columns*(r: Row): seq[string] =
  if r.meta != nil:
    for c in r.meta.list: result.add c.name

proc len*(r: ResultSet): int = r.rows.len
proc len*(r: Row): int = r.values.len
proc `[]`*(r: ResultSet, i: int): Row =
  if i < 0 or i >= r.rows.len:
    raise usageError("row " & $i & " requested but the result has " &
                     $r.rows.len & " row(s)")
  r.rows[i]

iterator items*(r: ResultSet): Row =
  for row in r.rows: yield row

proc find*(r: Row, name: string): int =
  ## Column position by name (exact, then case-insensitive), or -1.
  if r.meta == nil: return -1
  result = r.meta.index.getOrDefault(name, -1)
  if result < 0:
    for i, c in r.meta.list:
      if cmpIgnoreCase(c.name, name) == 0: return i

proc hasColumn*(r: Row, name: string): bool = r.find(name) >= 0

proc missingColumn*(r: Row, name: string): ref UsageError =
  let cols = r.columns
  var hint = didYouMean(name, cols)
  if hint.len > 0: hint.add " "
  hint.add "Available columns: " & (if cols.len > 0: cols.join(", ") else: "(none)")
  usageError("no column named \"" & name & "\" in this row", hint)

proc `[]`*(r: Row, name: string): Cell =
  let i = r.find(name)
  if i < 0: raise missingColumn(r, name)
  Cell(column: name, value: r.values[i])

proc `[]`*(r: Row, i: int): Cell =
  if i < 0 or i >= r.values.len:
    raise usageError("column " & $i & " requested but the row has " &
                     $r.values.len & " column(s)")
  Cell(column: r.meta.list[i].name, value: r.values[i])

proc ctx(c: Cell): string = "column \"" & c.column & "\": "

proc isNull*(c: Cell): bool = c.value.isNull
proc asString*(c: Cell): string = asString(c.value, ctx(c))
proc asInt*(c: Cell): int = asInt(c.value, ctx(c))
proc asInt64*(c: Cell): int64 = asInt64(c.value, ctx(c))
proc asUInt64*(c: Cell): uint64 = asUInt64(c.value, ctx(c))
proc asFloat*(c: Cell): float = asFloat(c.value, ctx(c))
proc asBool*(c: Cell): bool = asBool(c.value, ctx(c))
proc asBytes*(c: Cell): seq[byte] = asBytes(c.value, ctx(c))
proc asDateTime*(c: Cell): DateTime = asDateTime(c.value, ctx(c))
proc `$`*(c: Cell): string = $c.value
proc toSql*(c: Cell): SqlValue = c.value

proc convert*[T](v: SqlValue, ctx: string, dest: var T) =
  ## Converts a value into any supported Nim type.
  mixin convert
  when T is Option:
    if v.isNull: dest = default(T)
    else:
      var inner: typeof(dest.get)
      convert(v, ctx, inner)
      dest = some(inner)
  elif T is SqlValue: dest = v
  elif T is string: dest = asString(v, ctx)
  elif T is bool: dest = asBool(v, ctx)
  elif T is enum:
    let s = asString(v, ctx)
    var found = false
    for e in T:
      if $e == s:
        dest = e
        found = true
        break
    if not found:
      var names: seq[string]
      for e in T: names.add $e
      raise decodeError("cannot read " & ctx & shortRepr(v) & " as " & $T,
                        "Expected one of: " & names.join(", "))
  elif T is SomeSignedInt:
    let x = asInt64(v, ctx)
    if x < int64(low(T)) or x > int64(high(T)):
      raise decodeError(ctx & $x & " does not fit in " & $T)
    dest = T(x)
  elif T is SomeUnsignedInt:
    let x = asUInt64(v, ctx)
    if x > uint64(high(T)):
      raise decodeError(ctx & $x & " does not fit in " & $T)
    dest = T(x)
  elif T is SomeFloat: dest = T(asFloat(v, ctx))
  elif T is seq[byte]: dest = asBytes(v, ctx)
  elif T is DateTime: dest = asDateTime(v, ctx)
  elif T is Time: dest = asDateTime(v, ctx).toTime
  else:
    {.error: "radiance cannot decode into " & $T.}

proc get*[T](c: Cell, t: typedesc[T]): T =
  mixin convert
  convert(c.value, ctx(c), result)

proc get*[T](r: Row, name: string, t: typedesc[T]): T = r[name].get(T)
proc get*[T](r: Row, i: int, t: typedesc[T]): T = r[i].get(T)

proc pretty(rows: seq[Row], meta: ColumnSet, maxRows: int): string =
  if meta == nil or meta.list.len == 0: return ""
  var table: seq[seq[string]] = @[newSeq[string]()]
  for c in meta.list: table[0].add c.name
  for i in 0 ..< min(rows.len, maxRows):
    var line: seq[string]
    for v in rows[i].values:
      line.add(if v.kind == vkString and v.strVal.len <= 40 and '\n' notin v.strVal: v.strVal
               else: shortRepr(v, 37))
    table.add line
  var widths = newSeq[int](meta.list.len)
  for line in table:
    for i, s in line: widths[i] = max(widths[i], s.runeLen)
  for n, line in table:
    var parts: seq[string]
    for i, s in line: parts.add s & strutils.repeat(' ', widths[i] - s.runeLen)
    result.add " " & parts.join(" | ") & "\n"
    if n == 0:
      var dashes: seq[string]
      for w in widths: dashes.add strutils.repeat('-', w)
      result.add "-" & dashes.join("-+-") & "-\n"
  if rows.len > maxRows: result.add " ... " & $(rows.len - maxRows) & " more\n"

proc `$`*(r: ResultSet): string =
  ## An ASCII table, handy while debugging.
  result = pretty(r.rows, r.meta, 50)
  if result.len == 0:
    result = "(" & $r.affectedRows & " row(s) affected)"
  else:
    result.add "(" & $r.rows.len & " row(s))"

proc `$`*(r: Row): string =
  var parts: seq[string]
  for i, v in r.values: parts.add r.meta.list[i].name & ": " & shortRepr(v)
  "(" & parts.join(", ") & ")"
