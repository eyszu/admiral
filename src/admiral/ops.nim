## Creating, changing and dropping databases, schemas, tables and indexes.

import std/[asyncdispatch, json, strutils]
import radiance
import core, meta

proc word(value, what: string): string =
  ## A bare SQL word such as a character set or index method.
  for ch in value:
    if ch notin {'a'..'z', 'A'..'Z', '0'..'9', '_', '-', '.', '@'}:
      raise apiError("invalid " & what & ": " & value)
  value

proc fragment(value, what: string): string =
  ## A piece of SQL typed by the user, such as a type or default expression.
  ## It must stay inside the statement it is placed in.
  var depth = 0
  var i = 0
  while i < value.len:
    case value[i]
    of '\'':
      inc i
      while i < value.len and value[i] != '\'':
        if value[i] == '\\': inc i
        inc i
      if i >= value.len: raise apiError("unclosed quote in " & what)
    of '(': inc depth
    of ')':
      dec depth
      if depth < 0: raise apiError("unbalanced parentheses in " & what)
    of ';': raise apiError(what & " cannot contain ';'")
    of ',':
      if depth == 0: raise apiError(what & " cannot contain a ',' outside parentheses")
    of '-':
      if i + 1 < value.len and value[i+1] == '-': raise apiError(what & " cannot contain a comment")
    of '/':
      if i + 1 < value.len and value[i+1] == '*': raise apiError(what & " cannot contain a comment")
    of '#': raise apiError(what & " cannot contain '#'")
    else: discard
    inc i
  if depth != 0: raise apiError("unbalanced parentheses in " & what)
  value.strip

proc maintenance*(c: Ctx, avoid: seq[string]): Pool =
  ## A PostgreSQL pool that is not connected to any database in `avoid`.
  if not c.s.isPg: return c.pool("")
  for db in [c.s.config.database, "postgres", "template1"]:
    if db notin avoid: return c.pool(db)
  raise apiError("no other database is available to run this from")

proc createDatabase*(c: Ctx): Future[JsonNode] {.async.} =
  let name = c.need("name")
  var sql = "CREATE DATABASE " & c.s.ident(name)
  let encoding = word(c.str("encoding"), "character set")
  let collation = word(c.str("collation"), "collation")
  if c.s.isPg:
    let owner = c.str("owner")
    if owner.len > 0: sql.add " OWNER " & c.s.ident(owner)
    if encoding.len > 0: sql.add " ENCODING '" & encoding & "' TEMPLATE template0"
  else:
    # Old servers still default to latin1, which cannot hold most text.
    if encoding.len > 0: sql.add " CHARACTER SET " & encoding
    elif collation.len == 0: sql.add " CHARACTER SET utf8mb4"
    if collation.len > 0: sql.add " COLLATE " & collation
  discard await c.maintenance(@[name]).run(sql)
  return done()

proc dropDatabase*(c: Ctx): Future[JsonNode] {.async.} =
  let name = c.need("name")
  if c.str("confirm") != name: raise apiError("type the database name to confirm")
  await c.s.dropPool(name)
  var sql = "DROP DATABASE " & c.s.ident(name)
  if c.s.isPg and c.flag("force"): sql.add " WITH (FORCE)"
  discard await c.maintenance(@[name]).run(sql)
  if c.s.config.database == name:
    c.s.config.database = if c.s.isPg: (if name == "postgres": "template1" else: "postgres") else: ""
  return done()

proc renameDatabase*(c: Ctx): Future[JsonNode] {.async.} =
  let name = c.need("name")
  let newName = c.need("newName")
  if name == newName: raise apiError("the new name is the same")
  if c.s.isPg:
    await c.s.dropPool(name)
    let p = c.maintenance(@[name, newName])
    if c.flag("force"):
      discard await p.query("SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = ? AND pid <> pg_backend_pid()", name)
      await sleepAsync(200)
    discard await p.run("ALTER DATABASE " & c.s.ident(name) & " RENAME TO " & c.s.ident(newName))
  else:
    # MySQL has no RENAME DATABASE. Moving tables is safe only when there is
    # nothing else in the database that would be left behind.
    let p = c.pool("")
    let other = await p.query("""SELECT
      (SELECT COUNT(*) FROM information_schema.VIEWS WHERE TABLE_SCHEMA = ?) +
      (SELECT COUNT(*) FROM information_schema.ROUTINES WHERE ROUTINE_SCHEMA = ?) +
      (SELECT COUNT(*) FROM information_schema.TRIGGERS WHERE TRIGGER_SCHEMA = ?) +
      (SELECT COUNT(*) FROM information_schema.EVENTS WHERE EVENT_SCHEMA = ?)""", name, name, name, name)
    if other[0][0].asInt > 0:
      raise apiError("MySQL and MariaDB cannot rename a database. Admiral can move its tables, " &
        "but this one also has views, routines, triggers or events, which would be lost. " &
        "Export it and import it under the new name instead.")
    let info = await p.query("""SELECT DEFAULT_CHARACTER_SET_NAME, DEFAULT_COLLATION_NAME
      FROM information_schema.SCHEMATA WHERE SCHEMA_NAME = ?""", name)
    if info.len == 0: raise apiError("database " & name & " was not found", 404)
    let tables = await p.query("SELECT TABLE_NAME FROM information_schema.TABLES WHERE TABLE_SCHEMA = ?", name)
    discard await p.run("CREATE DATABASE " & c.s.ident(newName) & " CHARACTER SET " &
      word(info[0].text(0), "character set") & " COLLATE " & word(info[0].text(1), "collation"))
    if tables.len > 0:
      var moves: seq[string]
      for row in tables:
        moves.add c.s.qname(name, row.text(0)) & " TO " & c.s.qname(newName, row.text(0))
      try:
        # One statement, so either every table moves or none does.
        discard await p.run("RENAME TABLE " & moves.join(", "))
      except SqlError as e:
        discard await p.run("DROP DATABASE " & c.s.ident(newName))
        raise e
    await c.s.dropPool(name)
    discard await p.run("DROP DATABASE " & c.s.ident(name))
  if c.s.config.database == name: c.s.config.database = newName
  return done()

proc schemaAction*(c: Ctx): Future[JsonNode] {.async.} =
  if not c.s.isPg: raise apiError("on MySQL and MariaDB a schema is a database")
  let name = c.need("name")
  case c.need("action")
  of "create":
    var sql = "CREATE SCHEMA " & c.s.ident(name)
    if c.str("owner").len > 0: sql.add " AUTHORIZATION " & c.s.ident(c.str("owner"))
    discard await c.target.run(sql)
  of "rename":
    discard await c.target.run("ALTER SCHEMA " & c.s.ident(name) & " RENAME TO " & c.s.ident(c.need("newName")))
  of "owner":
    discard await c.target.run("ALTER SCHEMA " & c.s.ident(name) & " OWNER TO " & c.s.ident(c.need("owner")))
  of "drop":
    if c.str("confirm") != name: raise apiError("type the schema name to confirm")
    discard await c.target.run("DROP SCHEMA " & c.s.ident(name) & (if c.flag("cascade"): " CASCADE" else: " RESTRICT"))
  else: raise apiError("unknown schema action")
  return done()

proc columnSql(c: Ctx, col: JsonNode): string =
  let name = col{"name"}.getStr
  var typ = fragment(col{"type"}.getStr, "column type")
  if typ.len == 0: raise apiError("column " & name & " needs a type")
  let auto = col{"autoIncrement"}.getBool
  if auto and c.s.isPg:
    typ = case typ.toLowerAscii
      of "bigint", "int8": "bigserial"
      of "smallint", "int2": "smallserial"
      else: "serial"
  result = c.s.ident(name) & " " & typ
  if not col{"nullable"}.getBool(true) or col{"primary"}.getBool: result.add " NOT NULL"
  let default = fragment(col{"default"}.getStr, "default")
  if default.len > 0 and not auto: result.add " DEFAULT " & default
  if auto and not c.s.isPg: result.add " AUTO_INCREMENT"

proc tableAction*(c: Ctx): Future[JsonNode] {.async.} =
  let s = c.s
  let action = c.need("action")
  let table = c.need("table")
  let name = c.tableArg
  var sql: seq[string]
  case action
  of "create":
    let cols = c.args{"columns"}
    if cols == nil or cols.kind != JArray or cols.len == 0: raise apiError("add at least one column")
    var parts, primary: seq[string]
    for col in cols:
      parts.add c.columnSql(col)
      if col{"primary"}.getBool: primary.add s.ident(col{"name"}.getStr)
    if primary.len > 0: parts.add "PRIMARY KEY (" & primary.join(", ") & ")"
    sql.add "CREATE TABLE " & name & " (\n  " & parts.join(",\n  ") & "\n)"
  of "drop":
    var kind = "TABLE"
    case c.str("kind")
    of "view": kind = "VIEW"
    of "materialized view": kind = "MATERIALIZED VIEW"
    of "foreign table": kind = "FOREIGN TABLE"
    else: discard
    sql.add "DROP " & kind & " " & name & (if s.isPg and c.flag("cascade"): " CASCADE" else: "")
  of "truncate":
    sql.add "TRUNCATE TABLE " & name & (if s.isPg and c.flag("cascade"): " CASCADE" else: "")
  of "rename":
    let newName = c.need("newName")
    sql.add(if s.isPg: "ALTER TABLE " & name & " RENAME TO " & s.ident(newName)
            else: "RENAME TABLE " & name & " TO " & s.qname(c.schemaArg, newName))
  of "addColumn":
    sql.add "ALTER TABLE " & name & " ADD COLUMN " & c.columnSql(c.args{"column"})
  of "dropColumn":
    sql.add "ALTER TABLE " & name & " DROP COLUMN " & s.ident(c.need("name"))
  of "renameColumn":
    sql.add "ALTER TABLE " & name & " RENAME COLUMN " & s.ident(c.need("name")) & " TO " & s.ident(c.need("newName"))
  of "addForeignKey":
    var local, remote: seq[string]
    for x in c.list("columns"): local.add s.ident(x)
    for x in c.list("refColumns"): remote.add s.ident(x)
    if local.len == 0 or local.len != remote.len: raise apiError("pick the same number of columns on both sides")
    var q = "ALTER TABLE " & name & " ADD "
    if c.str("name").len > 0: q.add "CONSTRAINT " & s.ident(c.str("name")) & " "
    q.add "FOREIGN KEY (" & local.join(", ") & ") REFERENCES " &
      s.qname(c.str("refSchema", c.schemaArg), c.need("refTable")) & " (" & remote.join(", ") & ")"
    for (arg, clause) in [("onDelete", " ON DELETE "), ("onUpdate", " ON UPDATE ")]:
      let rule = c.str(arg).toUpperAscii
      if rule.len > 0:
        if rule notin ["CASCADE", "RESTRICT", "SET NULL", "NO ACTION"]: raise apiError("unknown rule " & rule)
        q.add clause & rule
    sql.add q
  of "dropForeignKey":
    sql.add "ALTER TABLE " & name & (if s.isPg: " DROP CONSTRAINT " else: " DROP FOREIGN KEY ") & s.ident(c.need("name"))
  of "dropConstraint":
    sql.add "ALTER TABLE " & name & " DROP CONSTRAINT " & s.ident(c.need("name"))
  else: raise apiError("unknown table action for " & table)
  await c.execSql(sql)
  return done(%*{"sql": sql.join(";\n")})

proc createIndexSql(c: Ctx, table: string, spec: JsonNode): tuple[clause, statement: string] =
  let s = c.s
  var cols: seq[string]
  let list = spec{"columns"}
  if list != nil:
    for x in list:
      var column = x.getStr
      # MySQL prefix lengths are written name(10).
      if not s.isPg and column.endsWith(")") and '(' in column:
        let at = column.rfind('(')
        let n = column[at + 1 .. ^2]
        if n.len > 0 and n.allCharsInSet(Digits):
          cols.add s.ident(column[0 ..< at]) & "(" & n & ")"
          continue
      cols.add s.ident(column)
  let expression = fragment(spec{"expression"}.getStr, "index expression")
  if expression.len > 0: cols.add "(" & expression & ")"
  if cols.len == 0: raise apiError("choose at least one column")
  let name = spec{"name"}.getStr
  let kind = word(spec{"method"}.getStr, "index method").toUpperAscii
  let unique = spec{"unique"}.getBool
  let columns = "(" & cols.join(", ") & ")"
  if spec{"primary"}.getBool:
    result.clause = "ADD PRIMARY KEY " & columns
    result.statement = "ALTER TABLE " & table & " " & result.clause
  elif s.isPg:
    result.statement = "CREATE " & (if unique: "UNIQUE " else: "") & "INDEX " &
      (if name.len > 0: s.ident(name) & " " else: "") & "ON " & table &
      (if kind.len > 0: " USING " & kind.toLowerAscii else: "") & " " & columns
  else:
    if kind notin ["", "BTREE", "HASH", "FULLTEXT", "SPATIAL"]: raise apiError("unknown index method " & kind)
    let prefix = if kind in ["FULLTEXT", "SPATIAL"]: kind & " " elif unique: "UNIQUE " else: ""
    result.clause = "ADD " & prefix & "INDEX " & (if name.len > 0: s.ident(name) & " " else: "") &
      columns & (if kind in ["BTREE", "HASH"]: " USING " & kind else: "")
    result.statement = "ALTER TABLE " & table & " " & result.clause

proc indexAction*(c: Ctx): Future[JsonNode] {.async.} =
  ## create, drop, or replace (modify) an index.
  let s = c.s
  let action = c.need("action")
  let schema = c.schemaArg
  let name = c.tableArg
  var sql: seq[string]
  if action == "create":
    sql.add c.createIndexSql(name, c.args{"index"}).statement
  elif action in ["drop", "replace"]:
    let old = c.need("name")
    var found: IndexInfo
    for ix in await c.indexInfo(schema, c.need("table")):
      if ix.name == old: found = ix
    if found.name.len == 0: raise apiError("index " & old & " was not found", 404)
    if s.isPg:
      sql.add(
        if found.constraint: "ALTER TABLE " & name & " DROP CONSTRAINT " & s.ident(old)
        else: "DROP INDEX " & s.qname(schema, old))
      if action == "replace": sql.add c.createIndexSql(name, c.args{"index"}).statement
    else:
      var q = "ALTER TABLE " & name & (if found.primary: " DROP PRIMARY KEY" else: " DROP INDEX " & s.ident(old))
      # A single ALTER keeps the old index if the new one cannot be built.
      if action == "replace": q.add ", " & c.createIndexSql(name, c.args{"index"}).clause
      sql.add q
  else: raise apiError("unknown index action")
  await c.execSql(sql)    # PostgreSQL runs a replacement in one transaction
  return done(%*{"sql": sql.join(";\n")})
