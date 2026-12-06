## Browsing and editing rows.

import std/[asyncdispatch, json, strutils, tables, parseutils]
import radiance
import core, meta

const ctidName = "__admiral_ctid"

type TableShape* = object
  schema*, table*, name*: string   ## name is the quoted, qualified form
  columns*: seq[ColumnInfo]
  key*: seq[string]                ## columns that identify a row
  ctid*: bool                      ## PostgreSQL table without a key

proc shape*(c: Ctx): Future[TableShape] {.async.} =
  var t = TableShape(schema: c.schemaArg, table: c.need("table"))
  t.name = c.s.qname(t.schema, t.table)
  t.columns = await c.columnInfo(t.schema, t.table)
  for ix in await c.indexInfo(t.schema, t.table):
    if ix.usableKey:
      t.key = ix.columns
      break
  if t.key.len == 0 and c.s.isPg:
    let r = await c.rows("""SELECT c.relkind = 'r' FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
      WHERE n.nspname = ? AND c.relname = ?""", t.schema, t.table)
    if r.len > 0 and r[0][0].asBool:
      t.key = @[ctidName]
      t.ctid = true
  return t

proc column(t: TableShape, name: string): ColumnInfo =
  for col in t.columns:
    if col.name == name: return col
  raise apiError("no column named \"" & name & "\" in " & t.table)

proc jsonParam(n: JsonNode): SqlValue =
  case n.kind
  of JNull: sqlNull
  of JString: toSql(n.getStr)
  of JInt: toSql(n.getBiggestInt)
  of JFloat: toSql(n.getFloat)
  of JBool: toSql(n.getBool)
  of JObject:
    let h = n{"$hex"}
    if h == nil or h.kind != JString or h.getStr.len mod 2 != 0:
      raise apiError("unsupported value")
    var data = ""
    let s = h.getStr
    for i in countup(0, s.len - 2, 2):
      var b = 0
      if parseHex(s, b, i, 2) != 2: raise apiError("bad binary value")
      data.add chr(b)
    toSql(blob(data))
  else: raise apiError("unsupported value")

proc placeholder(c: Ctx, col: ColumnInfo): string =
  if not c.s.isPg and col.typ.startsWith("bit"): "CAST(? AS UNSIGNED)" else: "?"

proc whereKey(c: Ctx, t: TableShape, key: JsonNode, params: var seq[SqlValue]): string =
  if t.key.len == 0:
    raise apiError("this table has no primary or unique key, so a single row cannot be addressed safely")
  if key == nil or key.kind != JObject: raise apiError("the row key is missing")
  var parts: seq[string]
  for name in t.key:
    if name notin key: raise apiError("the row key is missing column " & name)
    if t.ctid:
      parts.add "ctid = ?"
    else:
      if key[name].kind == JNull: raise apiError("the row key has a NULL")
      parts.add c.s.ident(name) & " = " & c.placeholder(t.column(name))
    params.add jsonParam(key[name])
  parts.join(" AND ")

proc whereFilters(c: Ctx, t: TableShape, params: var seq[SqlValue]): string =
  var parts: seq[string]
  let filters = c.args{"filters"}
  if filters != nil and filters.kind == JArray:
    for f in filters:
      let col = t.column(f{"column"}.getStr)
      let name = c.s.ident(col.name)
      let op = f{"op"}.getStr("=")
      let value = f{"value"}.getStr
      case op
      of "=", "!=", "<", ">", "<=", ">=":
        parts.add name & " " & (if op == "!=": "<>" else: op) & " " & c.placeholder(col)
        params.add toSql(value)
      of "contains", "like", "not like":
        let asText = if c.s.isPg: name & "::text" else: "CAST(" & name & " AS CHAR)"
        let like = if c.s.isPg: "ILIKE" else: "LIKE"
        parts.add asText & (if op == "not like": " NOT " else: " ") & like & " ?"
        params.add toSql(
          if op == "contains":
            "%" & value.multiReplace(("\\", "\\\\"), ("%", "\\%"), ("_", "\\_")) & "%"
          else: value)
      of "is null": parts.add name & " IS NULL"
      of "is not null": parts.add name & " IS NOT NULL"
      else: raise apiError("unknown filter operator " & op)
  if parts.len == 0: "" else: " WHERE " & parts.join(" AND ")

proc keyJson(v: SqlValue): JsonNode =
  case v.kind
  of vkBytes: %*{"$hex": hexOf(v.bytesVal)}
  of vkNull: newJNull()
  of vkString:
    if validText(v.strVal): %v.strVal else: %*{"$hex": hexOf(v.strVal)}
  else: %($v)

proc orderBy(c: Ctx, t: TableShape): string =
  var order: seq[string]
  let sort = c.str("sort")
  if sort.len > 0:
    order.add c.s.ident(t.column(sort).name) & (if c.str("dir") == "desc": " DESC" else: " ASC")
  # The key as a tie breaker keeps pages stable.
  if not t.ctid:
    for k in t.key:
      if k != sort: order.add c.s.ident(k)
  elif sort.len > 0: order.add "ctid"
  if order.len == 0: "" else: " ORDER BY " & order.join(", ")

proc browse*(c: Ctx): Future[JsonNode] {.async.} =
  let t = await c.shape()
  let size = clamp(c.num("size", 50), 1, 1000)
  let page = max(0, c.num("page", 0))
  var params: seq[SqlValue]
  let where = c.whereFilters(t, params)
  let select = if t.ctid: "SELECT ctid::text AS " & c.s.ident(ctidName) & ", * FROM " else: "SELECT * FROM "
  let sql = select & t.name & where & c.orderBy(t) & " LIMIT " & $size & " OFFSET " & $(page * size)
  let timeout = c.app.options.queryTimeout * 1000
  let r = await c.target.run(sql, params, timeout)
  var total = newJNull()
  var estimated = false
  try:
    let n = await c.target.run("SELECT COUNT(*) FROM " & t.name & where, params, 4000)
    total = %n[0][0].asInt64
  except SqlTimeoutError:
    if where.len == 0:
      let e = await c.rows(
        (if c.s.isPg: """SELECT GREATEST(c.reltuples, 0)::bigint FROM pg_class c JOIN pg_namespace n
            ON n.oid = c.relnamespace WHERE n.nspname = ? AND c.relname = ?"""
         else: "SELECT TABLE_ROWS FROM information_schema.TABLES WHERE TABLE_SCHEMA = ? AND TABLE_NAME = ?"),
        t.schema, t.table)
      if e.len > 0 and not e[0][0].isNull:
        total = %e[0][0].asInt64
        estimated = true
  let skip = if t.ctid: 1 else: 0
  var columns = newJArray()
  if r.meta != nil:
    for i in skip ..< r.meta.list.len:
      let name = r.meta.list[i].name
      let info = t.column(name)
      columns.add %*{"name": name, "type": info.typ, "nullable": info.nullable,
        "key": name in t.key, "generated": info.generated or info.identityAlways}
  else:
    for info in t.columns:
      columns.add %*{"name": info.name, "type": info.typ, "nullable": info.nullable,
        "key": info.name in t.key, "generated": info.generated or info.identityAlways}
  var rows = newJArray()
  var keys = newJArray()
  for row in r:
    var cells = newJArray()
    for i in skip ..< row.len: cells.add cellJson(row.values[i], 300)
    rows.add cells
    if t.key.len > 0:
      var k = newJObject()
      for name in t.key: k[name] = keyJson(row[name].value)
      keys.add k
  return %*{"columns": columns, "rows": rows, "keys": keys, "editable": t.key.len > 0,
            "keyColumns": t.key, "total": total, "estimated": estimated,
            "page": page, "size": size, "sql": sql}

proc fetchRow(c: Ctx, t: TableShape, key: JsonNode): Future[Row] {.async.} =
  var params: seq[SqlValue]
  let where = c.whereKey(t, key, params)
  let r = await c.target.run("SELECT * FROM " & t.name & " WHERE " & where, params)
  if r.len != 1: raise apiError("that row no longer exists, or has changed; reload the page", 409)
  return r[0]

proc cell*(c: Ctx): Future[JsonNode] {.async.} =
  let t = await c.shape()
  let row = await c.fetchRow(t, c.args{"key"})
  let name = t.column(c.need("column")).name
  let v = row[name].value
  if v.kind == vkBytes or v.kind == vkString and not validText(v.strVal):
    let data = if v.kind == vkBytes: v.bytesVal else: v.strVal
    return %*{"binary": true, "length": data.len, "hex": hexOf(data[0 ..< min(4096, data.len)])}
  return %*{"binary": false, "value": cellJson(v, 0)}

proc changeOne(c: Ctx, sql: string, params: seq[SqlValue]) {.async.} =
  ## Runs a statement that must touch exactly one row, or nothing happens.
  c.target.transaction(tx):
    let r = await tx.run(sql, params)
    if r.affectedRows != 1:
      raise apiError("expected to change one row but matched " & $r.affectedRows &
                     "; nothing was changed. Reload the page.", 409)

proc update*(c: Ctx): Future[JsonNode] {.async.} =
  let t = await c.shape()
  let col = t.column(c.need("column"))
  if col.generated: raise apiError("generated columns cannot be edited")
  let value = c.args{"value"}
  if value == nil: raise apiError("\"value\" is required")
  var params = @[jsonParam(value)]
  let where = c.whereKey(t, c.args{"key"}, params)
  await c.changeOne("UPDATE " & t.name & " SET " & c.s.ident(col.name) & " = " &
                    c.placeholder(col) & " WHERE " & where, params)
  return done()

proc insert*(c: Ctx): Future[JsonNode] {.async.} =
  let t = await c.shape()
  let values = c.args{"values"}
  if values == nil or values.kind != JObject: raise apiError("\"values\" is required")
  var names, marks: seq[string]
  var params: seq[SqlValue]
  for name, v in values:
    let col = t.column(name)
    names.add c.s.ident(col.name)
    marks.add c.placeholder(col)
    params.add jsonParam(v)
  let sql =
    if names.len > 0:
      "INSERT INTO " & t.name & " (" & names.join(", ") & ") VALUES (" & marks.join(", ") & ")"
    elif c.s.isPg: "INSERT INTO " & t.name & " DEFAULT VALUES"
    else: "INSERT INTO " & t.name & " () VALUES ()"
  discard await c.target.run(sql, params)
  return done()

proc delete*(c: Ctx): Future[JsonNode] {.async.} =
  let t = await c.shape()
  let keys = c.args{"keys"}
  if keys == nil or keys.kind != JArray or keys.len == 0: raise apiError("select rows to delete")
  c.target.transaction(tx):
    for key in keys:
      var params: seq[SqlValue]
      let where = c.whereKey(t, key, params)
      let r = await tx.run("DELETE FROM " & t.name & " WHERE " & where, params)
      if r.affectedRows != 1:
        raise apiError("a selected row no longer matches; nothing was deleted. Reload the page.", 409)
  return done(%*{"deleted": keys.len})

proc literalKey(c: Ctx, t: TableShape, row: Row): string =
  var parts: seq[string]
  if t.key.len > 0 and not t.ctid:
    for k in t.key:
      parts.add c.s.ident(k) & " = " & c.s.sqlValue(row[k].value, t.column(k).typ.split('(')[0])
  else:
    for col in t.columns:
      let v = row[col.name].value
      parts.add c.s.ident(col.name) &
        (if v.isNull: " IS NULL" else: " = " & c.s.sqlValue(v, col.typ.split('(')[0]))
  parts.join(" AND ")

proc insertSql*(c: Ctx, t: TableShape, row: Row): string =
  var names, values: seq[string]
  var overriding = ""
  for col in t.columns:
    if col.generated: continue
    if col.identityAlways: overriding = " OVERRIDING SYSTEM VALUE"
    names.add c.s.ident(col.name)
    values.add c.s.sqlValue(row[col.name].value, col.typ.split('(')[0])
  "INSERT INTO " & t.name & " (" & names.join(", ") & ")" & overriding & " VALUES (" &
    values.join(", ") & ");"

proc generate*(c: Ctx): Future[JsonNode] {.async.} =
  ## INSERT, UPDATE or DELETE statements for the selected rows, or a template.
  let t = await c.shape()
  let kind = c.need("kind")
  if kind notin ["insert", "update", "delete", "select"]: raise apiError("unknown statement kind")
  let keys = c.args{"keys"}
  var lines: seq[string]
  if keys != nil and keys.kind == JArray and keys.len > 0 and kind != "select":
    for key in keys:
      let row = await c.fetchRow(t, key)
      case kind
      of "insert": lines.add c.insertSql(t, row)
      of "delete": lines.add "DELETE FROM " & t.name & " WHERE " & c.literalKey(t, row) & ";"
      else:
        var sets: seq[string]
        for col in t.columns:
          if col.name in t.key or col.generated or col.identityAlways: continue
          sets.add c.s.ident(col.name) & " = " & c.s.sqlValue(row[col.name].value, col.typ.split('(')[0])
        if sets.len == 0: raise apiError("every column is part of the key; there is nothing to update")
        lines.add "UPDATE " & t.name & " SET " & sets.join(", ") & " WHERE " & c.literalKey(t, row) & ";"
  else:
    var names, marks, sets, cond: seq[string]
    for col in t.columns:
      if col.generated: continue
      names.add c.s.ident(col.name)
      marks.add "NULL /* " & col.typ & " */"
      if col.name notin t.key: sets.add c.s.ident(col.name) & " = NULL"
    for k in t.key:
      if not t.ctid: cond.add c.s.ident(k) & " = NULL"
    if cond.len == 0: cond.add "1 = 0 /* add a condition */"
    if sets.len == 0: sets = @[names[0] & " = NULL"]
    lines.add case kind
      of "insert": "INSERT INTO " & t.name & " (" & names.join(", ") & ")\nVALUES (" & marks.join(", ") & ");"
      of "update": "UPDATE " & t.name & "\nSET " & sets.join(",\n    ") & "\nWHERE " & cond.join(" AND ") & ";"
      of "delete": "DELETE FROM " & t.name & "\nWHERE " & cond.join(" AND ") & ";"
      else: "SELECT " & names.join(", ") & "\nFROM " & t.name & "\nLIMIT 100;"
  return %*{"sql": lines.join("\n")}
