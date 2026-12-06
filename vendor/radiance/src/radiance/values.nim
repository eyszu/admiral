## `SqlValue`: the type of every query parameter and result cell.

import std/[options, strutils, times, math]
import errors

type
  ValueKind* = enum
    vkNull = "null"
    vkBool = "bool"
    vkInt = "int"
    vkUInt = "uint"
    vkFloat = "float"
    vkString = "string"
    vkBytes = "bytes"

  SqlValue* = object
    case kind*: ValueKind
    of vkNull: discard
    of vkBool: boolVal*: bool
    of vkInt: intVal*: int64
    of vkUInt: uintVal*: uint64
    of vkFloat: floatVal*: float64
    of vkString: strVal*: string
    of vkBytes: bytesVal*: string   ## raw bytes stored in a string

  Blob* = object
    ## Marks a string as binary data: `db.exec(sql, blob(data))`.
    data*: string

const sqlNull* = SqlValue(kind: vkNull)

proc blob*(data: string): Blob = Blob(data: data)
proc blob*(data: openArray[byte]): Blob =
  result.data = newString(data.len)
  if data.len > 0: copyMem(addr result.data[0], unsafeAddr data[0], data.len)

proc toSql*(v: SqlValue): SqlValue = v
proc toSql*(v: typeof(nil)): SqlValue = sqlNull
proc toSql*(v: bool): SqlValue = SqlValue(kind: vkBool, boolVal: v)
proc toSql*(v: int): SqlValue = SqlValue(kind: vkInt, intVal: int64(v))
proc toSql*(v: int8 | int16 | int32 | int64): SqlValue =
  SqlValue(kind: vkInt, intVal: int64(v))
proc toSql*(v: SomeUnsignedInt): SqlValue =
  SqlValue(kind: vkUInt, uintVal: uint64(v))
proc toSql*(v: SomeFloat): SqlValue = SqlValue(kind: vkFloat, floatVal: float64(v))
proc toSql*(v: string): SqlValue = SqlValue(kind: vkString, strVal: v)
proc toSql*(v: char): SqlValue = SqlValue(kind: vkString, strVal: $v)
proc toSql*(v: Blob): SqlValue = SqlValue(kind: vkBytes, bytesVal: v.data)
proc toSql*(v: seq[byte]): SqlValue = SqlValue(kind: vkBytes, bytesVal: blob(v).data)
proc toSql*(v: enum): SqlValue = SqlValue(kind: vkString, strVal: $v)
proc toSql*(v: DateTime): SqlValue =
  ## Sent as UTC. Radiance sets every session's time zone to UTC.
  SqlValue(kind: vkString, strVal: v.utc.format("yyyy-MM-dd HH:mm:ss'.'ffffff"))
proc toSql*(v: Time): SqlValue = toSql(v.utc)
proc toSql*[T](v: Option[T]): SqlValue =
  mixin toSql
  if v.isSome: toSql(v.get) else: sqlNull

proc toBytes*(s: string): seq[byte] =
  result = newSeq[byte](s.len)
  if s.len > 0: copyMem(addr result[0], unsafeAddr s[0], s.len)

proc shortRepr*(v: SqlValue, limit = 60): string =
  ## Compact rendering for error reports and logs.
  case v.kind
  of vkNull: "NULL"
  of vkBool: $v.boolVal
  of vkInt: $v.intVal
  of vkUInt: $v.uintVal
  of vkFloat: $v.floatVal
  of vkString:
    var cut = min(limit, v.strVal.len)
    while cut > 0 and cut < v.strVal.len and (v.strVal[cut].ord and 0xC0) == 0x80:
      dec cut
    let s = v.strVal[0 ..< cut].multiReplace(("\n", "\\n"), ("\r", "\\r"), ("\0", "\\0"))
    "\"" & s & (if cut < v.strVal.len: "...\" (" & $v.strVal.len & " bytes)" else: "\"")
  of vkBytes: "<" & $v.bytesVal.len & " bytes>"

proc `$`*(v: SqlValue): string =
  case v.kind
  of vkNull: "NULL"
  of vkString: v.strVal
  of vkBytes: v.bytesVal
  else: shortRepr(v)

proc `==`*(a, b: SqlValue): bool =
  if a.kind != b.kind: return false
  case a.kind
  of vkNull: true
  of vkBool: a.boolVal == b.boolVal
  of vkInt: a.intVal == b.intVal
  of vkUInt: a.uintVal == b.uintVal
  of vkFloat: a.floatVal == b.floatVal
  of vkString: a.strVal == b.strVal
  of vkBytes: a.bytesVal == b.bytesVal

proc isNull*(v: SqlValue): bool = v.kind == vkNull

proc cannot(v: SqlValue, target, ctx: string): ref DecodeError =
  let what =
    if v.kind == vkNull: "NULL"
    else: $v.kind & " value " & shortRepr(v)
  let hint =
    if v.kind == vkNull: "Check isNull first, or read it as Option[" & target & "]."
    else: ""
  decodeError("cannot read " & ctx & what & " as " & target, hint)

proc asString*(v: SqlValue, ctx = ""): string =
  if v.kind == vkNull: raise cannot(v, "string", ctx)
  $v

proc asInt64*(v: SqlValue, ctx = ""): int64 =
  case v.kind
  of vkInt: return v.intVal
  of vkUInt:
    if v.uintVal <= uint64(high(int64)): return int64(v.uintVal)
  of vkBool: return int64(v.boolVal)
  of vkString:
    try: return parseBiggestInt(v.strVal)
    except ValueError: discard
  of vkFloat:
    if v.floatVal == floor(v.floatVal) and abs(v.floatVal) < 9.2e18:
      return int64(v.floatVal)
  else: discard
  raise cannot(v, "int64", ctx)

proc asInt*(v: SqlValue, ctx = ""): int =
  let x = asInt64(v, ctx)
  if x < int64(low(int)) or x > int64(high(int)): raise cannot(v, "int", ctx)
  int(x)

proc asUInt64*(v: SqlValue, ctx = ""): uint64 =
  case v.kind
  of vkUInt: return v.uintVal
  of vkString:
    try: return parseBiggestUInt(v.strVal)
    except ValueError: discard
  else:
    let x = asInt64(v, ctx)
    if x >= 0: return uint64(x)
  raise cannot(v, "uint64", ctx)

proc asFloat*(v: SqlValue, ctx = ""): float64 =
  case v.kind
  of vkFloat: return v.floatVal
  of vkInt: return float64(v.intVal)
  of vkUInt: return float64(v.uintVal)
  of vkString:
    try: return parseFloat(v.strVal)
    except ValueError: discard
  else: discard
  raise cannot(v, "float", ctx)

proc asBool*(v: SqlValue, ctx = ""): bool =
  case v.kind
  of vkBool: return v.boolVal
  of vkInt:
    if v.intVal in [0'i64, 1]: return v.intVal == 1
  of vkUInt:
    if v.uintVal in [0'u64, 1]: return v.uintVal == 1
  of vkString:
    case v.strVal.toLowerAscii
    of "t", "true", "1": return true
    of "f", "false", "0": return false
    else: discard
  else: discard
  raise cannot(v, "bool", ctx)

proc asBytes*(v: SqlValue, ctx = ""): seq[byte] =
  case v.kind
  of vkBytes: toBytes(v.bytesVal)
  of vkString: toBytes(v.strVal)
  else: raise cannot(v, "bytes", ctx)

proc asDateTime*(v: SqlValue, ctx = ""): DateTime =
  ## Parses DATE, DATETIME and TIMESTAMP text. Values without an offset are UTC.
  if v.kind != vkString: raise cannot(v, "DateTime", ctx)
  var s = v.strVal.strip
  try:
    if s.len == 10:
      return parse(s, "yyyy-MM-dd", utc())
    if s.len < 19: raise newException(ValueError, "too short")
    result = parse(s[0 .. 9] & " " & s[11 .. 18], "yyyy-MM-dd HH:mm:ss", utc())
    var i = 19
    if i < s.len and s[i] == '.':
      inc i
      var frac = ""
      while i < s.len and s[i] in Digits:
        frac.add s[i]
        inc i
      frac = (frac & "000000000")[0 .. 8]
      result = result + initDuration(nanoseconds = parseInt(frac))
    if i < s.len and s[i] in {'+', '-'}:
      let sign = if s[i] == '+': 1 else: -1
      let parts = s[i + 1 .. ^1].split(':')
      var secs = parseInt(parts[0]) * 3600
      if parts.len > 1: secs += parseInt(parts[1]) * 60
      if parts.len > 2: secs += parseInt(parts[2])
      result = result - initDuration(seconds = sign * secs)
    elif i < s.len and s[i] != 'Z':
      raise newException(ValueError, "trailing text")
  except ValueError, TimeParseError, IndexDefect:
    raise cannot(v, "DateTime", ctx)
