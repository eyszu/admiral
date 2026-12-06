## Sessions, database pools and helpers shared by every API handler.

import std/[asyncdispatch, json, tables, strutils, times, unicode, sequtils]
import radiance
import radiance/[crypto, driver]
import cli

type
  ApiError* = object of CatchableError
    status*: int

  Session* = ref object
    id*: string
    csrf*: string
    authed*: bool              ## passed the Admiral password (or none is set)
    connected*: bool
    config*: Config            ## database credentials, kept only in memory
    pools*: OrderedTable[string, Pool]
    serverKind*: DbKind
    serverVersion*: string
    noBackslash*: bool         ## MySQL NO_BACKSLASH_ESCAPES
    running*: Table[string, Connection]  ## cancellable statements by run id
    created*, seen*: Time

  App* = ref object
    options*: Options
    sessions*: Table[string, Session]

  Ctx* = ref object
    app*: App
    s*: Session
    args*: JsonNode
    upload*: string            ## content of an uploaded file

proc apiError*(msg: string, status = 400): ref ApiError =
  (ref ApiError)(msg: msg, status: status)

proc token*(n = 24): string =
  for b in randomBytes(n): result.add toHex(ord(b), 2).toLowerAscii

proc constantEquals*(a, b: string): bool =
  ## Comparison whose duration does not depend on where the strings differ.
  let x = sha256(a)
  let y = sha256(b)
  var diff = 0
  for i in 0 ..< x.len: diff = diff or (ord(x[i]) xor ord(y[i]))
  diff == 0

# --- arguments ----------------------------------------------------------------

proc str*(c: Ctx, name: string, default = ""): string =
  let n = c.args{name}
  if n == nil or n.kind == JNull: return default
  if n.kind != JString: raise apiError("\"" & name & "\" must be text")
  n.getStr

proc need*(c: Ctx, name: string): string =
  result = c.str(name)
  if result.len == 0: raise apiError("\"" & name & "\" is required")

proc num*(c: Ctx, name: string, default: int): int =
  let n = c.args{name}
  if n == nil or n.kind != JInt: default else: int(n.getBiggestInt)

proc flag*(c: Ctx, name: string, default = false): bool =
  let n = c.args{name}
  if n == nil or n.kind != JBool: default else: n.getBool

proc list*(c: Ctx, name: string): seq[string] =
  let n = c.args{name}
  if n == nil or n.kind == JNull: return
  if n.kind != JArray: raise apiError("\"" & name & "\" must be a list")
  for x in n:
    if x.kind != JString: raise apiError("\"" & name & "\" must be a list of text")
    result.add x.getStr

# --- SQL text -----------------------------------------------------------------

proc isPg*(s: Session): bool = s.serverKind == dkPostgres

proc ident*(s: Session, name: string): string =
  ## A quoted identifier.
  if name.len == 0: raise apiError("a name is empty")
  if '\0' in name: raise apiError("names cannot contain a zero byte")
  if s.isPg: "\"" & name.replace("\"", "\"\"") & "\""
  else: "`" & name.replace("`", "``") & "`"

proc qname*(s: Session, schema, name: string): string =
  if schema.len == 0: s.ident(name) else: s.ident(schema) & "." & s.ident(name)

proc literal*(s: Session, text: string): string =
  ## A quoted string literal.
  if '\0' in text and s.isPg: raise apiError("text cannot contain a zero byte")
  var t = text
  if not s.isPg and not s.noBackslash:
    t = t.multiReplace(("\\", "\\\\"), ("\0", "\\0"))
  "'" & t.replace("'", "''") & "'"

proc hexOf*(data: string): string =
  result = newStringOfCap(data.len * 2)
  for ch in data: result.add toHex(ord(ch), 2)

proc bytesLiteral*(s: Session, data: string): string =
  if s.isPg: "'\\x" & hexOf(data) & "'" else: "X'" & hexOf(data) & "'"

proc isNumericType*(typeName: string): bool =
  typeName.toLowerAscii in ["int2", "int4", "int8", "float4", "float8", "numeric",
    "oid", "tinyint", "smallint", "mediumint", "int", "bigint", "decimal", "float",
    "double", "year"]

proc looksNumeric(v: string): bool =
  if v.len == 0: return false
  var digits = false
  for i, ch in v:
    case ch
    of '0'..'9': digits = true
    of '-', '+':
      if i > 0 and v[i-1] notin {'e', 'E'}: return false
    of '.', 'e', 'E': discard
    else: return false
  digits

proc sqlValue*(s: Session, v: SqlValue, typeName = ""): string =
  ## Any result value as a literal that reads back as the same value.
  case v.kind
  of vkNull: "NULL"
  of vkBool: (if v.boolVal: "TRUE" else: "FALSE")
  of vkInt: $v.intVal
  of vkUInt: $v.uintVal
  of vkFloat:
    let t = $v.floatVal
    if looksNumeric(t): t
    else: s.literal(case t
                    of "inf": "Infinity"
                    of "-inf": "-Infinity"
                    else: "NaN")
  of vkBytes: s.bytesLiteral(v.bytesVal)
  of vkString:
    if isNumericType(typeName) and looksNumeric(v.strVal): v.strVal
    else: s.literal(v.strVal)

# --- values for the browser ---------------------------------------------------

const cellLimit* = 2000

proc validText*(s: string): bool = validateUtf8(s) < 0

proc safeText*(s: string): string =
  ## Always valid UTF-8, so the JSON response is too.
  if validText(s): return s
  for ch in s:
    if ord(ch) < 128: result.add ch
    else: result.add "�"

proc cut(s: string, limit: int): string =
  var n = limit
  while n > 0 and (ord(s[n]) and 0xC0) == 0x80: dec n
  s[0 ..< n]

proc cellJson*(v: SqlValue, limit = cellLimit): JsonNode =
  case v.kind
  of vkNull: newJNull()
  of vkBool: newJBool(v.boolVal)
  of vkInt:
    # JavaScript numbers lose precision past 2^53.
    if abs(v.intVal) < 9_007_199_254_740_992'i64: newJInt(v.intVal) else: newJString($v.intVal)
  of vkUInt:
    if v.uintVal < 9_007_199_254_740_992'u64: newJInt(int64(v.uintVal)) else: newJString($v.uintVal)
  of vkFloat: newJString($v.floatVal)
  of vkString:
    if limit > 0 and v.strVal.len > limit:
      %*{"$long": safeText(cut(v.strVal, limit)), "len": v.strVal.len}
    elif validText(v.strVal): newJString(v.strVal)
    else: %*{"$bin": v.strVal.len, "hex": hexOf(v.strVal[0 ..< min(32, v.strVal.len)])}
  of vkBytes:
    %*{"$bin": v.bytesVal.len, "hex": hexOf(v.bytesVal[0 ..< min(32, v.bytesVal.len)])}

proc columnsJson*(meta: ColumnSet): JsonNode =
  result = newJArray()
  if meta != nil:
    for c in meta.list: result.add %*{"name": safeText(c.name), "type": c.typeName}

proc rowJson*(row: Row, limit = cellLimit): JsonNode =
  result = newJArray()
  for v in row.values: result.add cellJson(v, limit)

proc resultJson*(r: ResultSet, limit = cellLimit): JsonNode =
  var rows = newJArray()
  for row in r.rows: rows.add rowJson(row, limit)
  %*{"columns": columnsJson(r.meta), "rows": rows, "affected": r.affectedRows}

proc plain*(v: SqlValue): JsonNode =
  ## For metadata: text stays whole, even when the server labels it binary.
  case v.kind
  of vkBytes: newJString(safeText(v.bytesVal))
  of vkString: newJString(safeText(v.strVal))
  else: cellJson(v, 0)

proc records*(r: ResultSet): JsonNode =
  ## Rows as objects keyed by column name.
  result = newJArray()
  for row in r.rows:
    var o = newJObject()
    for i, col in r.meta.list: o[col.name] = plain(row.values[i])
    result.add o

proc text*(row: Row, i: int): string =
  let v = row.values[i]
  if v.kind == vkNull: "" else: $v

proc text*(row: Row, name: string): string =
  let v = row[name].value
  if v.kind == vkNull: "" else: $v

# --- connections --------------------------------------------------------------

const maxPools = 6

proc closeAll*(s: Session) {.async.} =
  var open: seq[Pool]
  for p in s.pools.values: open.add p
  s.pools.clear()
  s.connected = false
  s.config = Config()
  for p in open:
    try: await p.close()
    except CatchableError: discard

proc dropPool*(s: Session, database: string) {.async.} =
  if database in s.pools:
    let p = s.pools[database]
    s.pools.del(database)
    try: await p.close()
    except CatchableError: discard

proc homeDatabase*(s: Session): string = s.config.database

proc pool*(c: Ctx, database = ""): Pool =
  ## The pool for one database of the connected server.
  let s = c.s
  if not s.connected: raise apiError("not connected to a database server", 409)
  var db = database
  if db.len == 0: db = if s.isPg: s.config.database else: ""
  if db in s.pools:
    return s.pools[db]
  if s.pools.len >= maxPools:
    for k in toSeq(s.pools.keys):
      if s.pools[k].stats.inUse == 0 and k != s.config.database:
        asyncCheck s.dropPool(k)
        break
  var cfg = s.config
  cfg.database = db
  var options = defaultPoolOptions
  options.maxSize = 4
  options.acquireTimeoutMs = 15_000
  options.maxIdleMs = 120_000
  result = newPool(cfg, options)
  s.pools[db] = result

proc dbArg*(c: Ctx): string =
  ## The database a request is about. PostgreSQL connects to it; MySQL uses it
  ## as a qualifier.
  let db = c.str("db")
  if db.len > 0: db else: c.s.config.database

proc target*(c: Ctx): Pool =
  c.pool(c.dbArg)

proc schemaArg*(c: Ctx): string =
  ## PostgreSQL: the schema. MySQL/MariaDB: the database is the schema.
  if c.s.isPg: c.str("schema", "public")
  else:
    let db = c.dbArg
    if db.len == 0: raise apiError("choose a database first")
    db

proc tableArg*(c: Ctx): string =
  c.s.qname(c.schemaArg, c.need("table"))

proc rows*(c: Ctx, sql: string, params: varargs[SqlValue, toSql]): Future[ResultSet] =
  c.target.run(sql, @params)

proc execSql*(c: Ctx, statements: seq[string], transactional = true) {.async.} =
  ## Runs generated statements on one connection of the current database.
  let p = c.target
  p.withConnection(conn):
    if transactional and c.s.isPg and statements.len > 1:
      conn.transaction:
        for sql in statements: discard await conn.queryRaw(sql)
    else:
      for sql in statements: discard await conn.queryRaw(sql)

proc done*(extra = newJObject()): JsonNode =
  result = extra
  result["ok"] = %true
