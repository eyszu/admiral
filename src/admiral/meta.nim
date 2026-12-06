## Browsing: databases, schemas, tables, structure, relationships.

import std/[asyncdispatch, json, strutils, tables, sequtils]
import radiance
import core

proc serverInfo*(c: Ctx): Future[JsonNode] {.async.} =
  let s = c.s
  let p = c.pool()
  var info = newJArray()
  proc add(name, value: string) = info.add %*{"name": name, "value": value}
  add "Server", $s.serverKind & " " & s.serverVersion
  add "Address", s.config.endpoint
  if s.isPg:
    let r = await p.query("""SELECT current_user::text, version(),
      date_trunc('second', now() - pg_postmaster_start_time())::text,
      (SELECT count(*) FROM pg_stat_activity)::text, current_setting('server_encoding'),
      current_setting('max_connections'), pg_is_in_recovery()::text""")
    for i, label in ["User", "Build", "Uptime", "Sessions", "Encoding", "Max connections", "Replica"]:
      add label, r[0].text(i)
  else:
    let r = await p.query("SELECT CURRENT_USER(), @@version_comment, @@character_set_server, @@collation_server, @@max_connections")
    for i, label in ["User", "Build", "Character set", "Collation", "Max connections"]:
      add label, r[0].text(i)
    let st = await p.query("SHOW GLOBAL STATUS WHERE Variable_name IN ('Uptime','Threads_connected','Questions')")
    for row in st: add row.text(0), row.text(1)
  return %*{"info": info}

proc databases*(c: Ctx): Future[JsonNode] {.async.} =
  let p = c.pool()
  let r =
    if c.s.isPg:
      await p.query("""SELECT d.datname::text AS name, pg_get_userbyid(d.datdba)::text AS owner,
        pg_encoding_to_char(d.encoding)::text AS encoding, d.datcollate::text AS collation,
        CASE WHEN has_database_privilege(d.oid, 'CONNECT') THEN pg_database_size(d.oid) END AS size,
        shobj_description(d.oid, 'pg_database') AS comment
        FROM pg_database d WHERE NOT d.datistemplate AND d.datallowconn ORDER BY 1""")
    else:
      await p.query("""SELECT s.SCHEMA_NAME AS name, s.DEFAULT_CHARACTER_SET_NAME AS encoding,
        s.DEFAULT_COLLATION_NAME AS collation, CAST(COALESCE(SUM(t.DATA_LENGTH + t.INDEX_LENGTH), 0) AS SIGNED) AS size,
        COUNT(t.TABLE_NAME) AS tables
        FROM information_schema.SCHEMATA s LEFT JOIN information_schema.TABLES t ON t.TABLE_SCHEMA = s.SCHEMA_NAME
        GROUP BY s.SCHEMA_NAME, s.DEFAULT_CHARACTER_SET_NAME, s.DEFAULT_COLLATION_NAME ORDER BY 1""")
  return %*{"databases": records(r), "current": c.s.config.database}

proc schemas*(c: Ctx): Future[JsonNode] {.async.} =
  if not c.s.isPg: return %*{"schemas": []}
  let r = await c.rows("""SELECT n.nspname::text AS name, pg_get_userbyid(n.nspowner)::text AS owner,
    count(cl.oid) AS tables, COALESCE(sum(pg_total_relation_size(cl.oid)), 0)::bigint AS size,
    obj_description(n.oid, 'pg_namespace') AS comment
    FROM pg_namespace n LEFT JOIN pg_class cl ON cl.relnamespace = n.oid AND cl.relkind IN ('r','m')
    WHERE n.nspname !~ '^pg_(toast|temp)' AND (? OR n.nspname NOT IN ('pg_catalog','information_schema'))
    GROUP BY n.oid, n.nspname, n.nspowner ORDER BY 1""", c.flag("system"))
  return %*{"schemas": records(r)}

proc tableList*(c: Ctx): Future[JsonNode] {.async.} =
  let schema = c.schemaArg
  let r =
    if c.s.isPg:
      await c.rows("""SELECT c.relname::text AS name,
        CASE c.relkind WHEN 'v' THEN 'view' WHEN 'm' THEN 'materialized view' WHEN 'f' THEN 'foreign table' ELSE 'table' END AS type,
        GREATEST(c.reltuples, 0)::bigint AS row_estimate, pg_total_relation_size(c.oid) AS size,
        obj_description(c.oid, 'pg_class') AS comment
        FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE n.nspname = ? AND c.relkind IN ('r','p','v','m','f') ORDER BY 1""", schema)
    else:
      await c.rows("""SELECT TABLE_NAME AS name, IF(TABLE_TYPE LIKE '%VIEW', 'view', 'table') AS type,
        TABLE_ROWS AS row_estimate, CAST(DATA_LENGTH + INDEX_LENGTH AS SIGNED) AS size,
        TABLE_COMMENT AS comment, ENGINE AS engine
        FROM information_schema.TABLES WHERE TABLE_SCHEMA = ? ORDER BY 1""", schema)
  return %*{"tables": records(r)}

type
  ColumnInfo* = object
    name*, typ*, default*, extra*, comment*: string
    nullable*, hasDefault*, generated*, identityAlways*: bool

  IndexInfo* = object
    name*, kind*, definition*: string
    columns*: seq[string]
    unique*, primary*, constraint*, usableKey*: bool
    size*: int64

proc columnInfo*(c: Ctx, schema, table: string): Future[seq[ColumnInfo]] {.async.} =
  var list: seq[ColumnInfo]
  if c.s.isPg:
    let r = await c.rows("""SELECT a.attname::text, format_type(a.atttypid, a.atttypmod), NOT a.attnotnull,
      pg_get_expr(d.adbin, d.adrelid), a.attidentity::text, a.attgenerated::text, col_description(c.oid, a.attnum)
      FROM pg_attribute a JOIN pg_class c ON c.oid = a.attrelid JOIN pg_namespace n ON n.oid = c.relnamespace
      LEFT JOIN pg_attrdef d ON d.adrelid = c.oid AND d.adnum = a.attnum
      WHERE n.nspname = ? AND c.relname = ? AND a.attnum > 0 AND NOT a.attisdropped ORDER BY a.attnum""",
      schema, table)
    for row in r:
      let identity = row.text(4)
      let generated = row.text(5) == "s"
      var extra: seq[string]
      if identity == "a": extra.add "identity always"
      if identity == "d": extra.add "identity"
      if generated: extra.add "generated"
      list.add ColumnInfo(name: row.text(0), typ: row.text(1), nullable: row[2].asBool,
        default: row.text(3), hasDefault: not row[3].isNull, extra: extra.join(", "),
        generated: generated, identityAlways: identity == "a", comment: row.text(6))
  else:
    let r = await c.rows("""SELECT COLUMN_NAME, COLUMN_TYPE, IS_NULLABLE, COLUMN_DEFAULT, EXTRA, COLUMN_COMMENT
      FROM information_schema.COLUMNS WHERE TABLE_SCHEMA = ? AND TABLE_NAME = ? ORDER BY ORDINAL_POSITION""",
      schema, table)
    for row in r:
      let extra = row.text(4)
      let up = extra.toUpperAscii
      list.add ColumnInfo(name: row.text(0), typ: row.text(1), nullable: row.text(2) == "YES",
        default: row.text(3), hasDefault: not row[3].isNull and row.text(3) != "NULL",
        extra: extra, comment: row.text(5),
        generated: "VIRTUAL GENERATED" in up or "STORED GENERATED" in up or "PERSISTENT" in up)
  if list.len == 0: raise apiError("table " & schema & "." & table & " was not found", 404)
  return list

proc indexInfo*(c: Ctx, schema, table: string): Future[seq[IndexInfo]] {.async.} =
  var list: seq[IndexInfo]
  if c.s.isPg:
    let r = await c.rows("""SELECT i.relname::text, am.amname::text, pg_get_indexdef(ix.indexrelid),
      ix.indisunique, ix.indisprimary,
      EXISTS (SELECT 1 FROM pg_constraint k WHERE k.conindid = ix.indexrelid AND k.conrelid = ix.indrelid),
      pg_relation_size(i.oid),
      ix.indpred IS NULL AND ix.indexprs IS NULL AND ix.indisvalid AND NOT EXISTS (
        SELECT 1 FROM generate_series(0, ix.indnkeyatts - 1) g JOIN pg_attribute a
        ON a.attrelid = ix.indrelid AND a.attnum = ix.indkey[g] WHERE NOT a.attnotnull),
      (SELECT string_agg(pg_get_indexdef(ix.indexrelid, g, true), chr(1) ORDER BY g)
        FROM generate_series(1, ix.indnkeyatts) g)
      FROM pg_index ix JOIN pg_class i ON i.oid = ix.indexrelid JOIN pg_class t ON t.oid = ix.indrelid
      JOIN pg_namespace n ON n.oid = t.relnamespace JOIN pg_am am ON am.oid = i.relam
      WHERE n.nspname = ? AND t.relname = ? ORDER BY ix.indisprimary DESC, 1""", schema, table)
    for row in r:
      var cols = row.text(8).split('\x01')
      for col in cols.mitems:
        if col.len > 1 and col[0] == '"' and col[^1] == '"':
          col = col[1 .. ^2].replace("\"\"", "\"")
      list.add IndexInfo(name: row.text(0), kind: row.text(1), definition: row.text(2),
        unique: row[3].asBool, primary: row[4].asBool, constraint: row[5].asBool,
        size: row[6].asInt64, usableKey: row[3].asBool and row[7].asBool, columns: cols)
  else:
    let r = await c.rows("""SELECT INDEX_NAME, NON_UNIQUE, INDEX_TYPE, COLUMN_NAME, SUB_PART, NULLABLE
      FROM information_schema.STATISTICS WHERE TABLE_SCHEMA = ? AND TABLE_NAME = ?
      ORDER BY INDEX_NAME = 'PRIMARY' DESC, INDEX_NAME, SEQ_IN_INDEX""", schema, table)
    for row in r:
      let name = row.text(0)
      if list.len == 0 or list[^1].name != name:
        let unique = row[1].asInt == 0
        list.add IndexInfo(name: name, kind: row.text(2), unique: unique,
          primary: name == "PRIMARY", constraint: name == "PRIMARY", usableKey: unique)
      var col = row.text(3)
      if not row[4].isNull:
        list[^1].usableKey = false
        col.add "(" & row.text(4) & ")"
      if row[3].isNull or row.text(5) == "YES": list[^1].usableKey = false
      list[^1].columns.add(if row[3].isNull: "(expression)" else: col)
  return list

proc foreignKeys*(c: Ctx, schema: string, table = ""): Future[JsonNode] {.async.} =
  let r =
    if c.s.isPg:
      await c.rows("""SELECT con.conname::text AS name, n.nspname::text AS from_schema, c.relname::text AS from_table,
        (SELECT string_agg(a.attname, ', ' ORDER BY k.ord) FROM unnest(con.conkey) WITH ORDINALITY k(num, ord)
          JOIN pg_attribute a ON a.attrelid = con.conrelid AND a.attnum = k.num) AS from_columns,
        fn.nspname::text AS to_schema, f.relname::text AS to_table,
        (SELECT string_agg(a.attname, ', ' ORDER BY k.ord) FROM unnest(con.confkey) WITH ORDINALITY k(num, ord)
          JOIN pg_attribute a ON a.attrelid = con.confrelid AND a.attnum = k.num) AS to_columns,
        pg_get_constraintdef(con.oid) AS definition
        FROM pg_constraint con JOIN pg_class c ON c.oid = con.conrelid JOIN pg_namespace n ON n.oid = c.relnamespace
        JOIN pg_class f ON f.oid = con.confrelid JOIN pg_namespace fn ON fn.oid = f.relnamespace
        WHERE con.contype = 'f' AND (n.nspname = ? OR fn.nspname = ?) ORDER BY 3, 1""", schema, schema)
    else:
      await c.rows("""SELECT k.CONSTRAINT_NAME AS name, k.TABLE_SCHEMA AS from_schema, k.TABLE_NAME AS from_table,
        GROUP_CONCAT(k.COLUMN_NAME ORDER BY k.ORDINAL_POSITION SEPARATOR ', ') AS from_columns,
        k.REFERENCED_TABLE_SCHEMA AS to_schema, k.REFERENCED_TABLE_NAME AS to_table,
        GROUP_CONCAT(k.REFERENCED_COLUMN_NAME ORDER BY k.ORDINAL_POSITION SEPARATOR ', ') AS to_columns,
        CONCAT('ON DELETE ', r.DELETE_RULE, ' ON UPDATE ', r.UPDATE_RULE) AS definition
        FROM information_schema.KEY_COLUMN_USAGE k JOIN information_schema.REFERENTIAL_CONSTRAINTS r
          ON r.CONSTRAINT_SCHEMA = k.CONSTRAINT_SCHEMA AND r.CONSTRAINT_NAME = k.CONSTRAINT_NAME AND r.TABLE_NAME = k.TABLE_NAME
        WHERE k.REFERENCED_TABLE_NAME IS NOT NULL AND (k.TABLE_SCHEMA = ? OR k.REFERENCED_TABLE_SCHEMA = ?)
        GROUP BY k.CONSTRAINT_NAME, k.TABLE_SCHEMA, k.TABLE_NAME, k.REFERENCED_TABLE_SCHEMA, k.REFERENCED_TABLE_NAME,
          r.DELETE_RULE, r.UPDATE_RULE ORDER BY 3, 1""", schema, schema)
  var list = newJArray()
  for fk in records(r):
    if table.len == 0 or
       (fk["from_table"].getStr == table and fk["from_schema"].getStr == schema) or
       (fk["to_table"].getStr == table and fk["to_schema"].getStr == schema):
      list.add fk
  return list

proc structure*(c: Ctx): Future[JsonNode] {.async.} =
  let schema = c.schemaArg
  let table = c.need("table")
  let columns = await c.columnInfo(schema, table)
  let indexes = await c.indexInfo(schema, table)
  var cols = newJArray()
  for col in columns:
    var key = ""
    for ix in indexes:
      if ix.primary and col.name in ix.columns: key = "primary"
    cols.add %*{"name": col.name, "type": col.typ, "nullable": col.nullable,
      "default": (if col.hasDefault: %col.default else: newJNull()), "extra": col.extra,
      "comment": col.comment, "key": key, "generated": col.generated}
  var ixs = newJArray()
  for ix in indexes:
    ixs.add %*{"name": ix.name, "method": ix.kind, "columns": ix.columns, "unique": ix.unique,
      "primary": ix.primary, "constraint": ix.constraint, "definition": ix.definition, "size": ix.size}
  var checks = newJArray()
  var triggers = newJArray()
  if c.s.isPg:
    checks = records(await c.rows("""SELECT k.conname::text AS name, pg_get_constraintdef(k.oid) AS definition
      FROM pg_constraint k JOIN pg_class t ON t.oid = k.conrelid JOIN pg_namespace n ON n.oid = t.relnamespace
      WHERE n.nspname = ? AND t.relname = ? AND k.contype IN ('c','u','x') ORDER BY 1""", schema, table))
    triggers = records(await c.rows("""SELECT tg.tgname::text AS name, pg_get_triggerdef(tg.oid) AS definition
      FROM pg_trigger tg JOIN pg_class t ON t.oid = tg.tgrelid JOIN pg_namespace n ON n.oid = t.relnamespace
      WHERE n.nspname = ? AND t.relname = ? AND NOT tg.tgisinternal ORDER BY 1""", schema, table))
  else:
    triggers = records(await c.rows("""SELECT TRIGGER_NAME AS name, CONCAT(ACTION_TIMING, ' ', EVENT_MANIPULATION) AS definition
      FROM information_schema.TRIGGERS WHERE EVENT_OBJECT_SCHEMA = ? AND EVENT_OBJECT_TABLE = ? ORDER BY 1""",
      schema, table))
  return %*{"columns": cols, "indexes": ixs, "constraints": checks, "triggers": triggers,
            "foreignKeys": await c.foreignKeys(schema, table)}

proc relations*(c: Ctx): Future[JsonNode] {.async.} =
  ## Everything needed to draw the schema's relationship diagram.
  let schema = c.schemaArg
  let fks = await c.foreignKeys(schema)
  let r = await c.rows(
    (if c.s.isPg: """SELECT table_name::text, column_name::text FROM information_schema.columns
       WHERE table_schema = ? ORDER BY table_name, ordinal_position LIMIT 20000"""
     else: """SELECT TABLE_NAME, COLUMN_NAME FROM information_schema.COLUMNS
       WHERE TABLE_SCHEMA = ? ORDER BY TABLE_NAME, ORDINAL_POSITION LIMIT 20000"""), schema)
  var tables = initOrderedTable[string, seq[string]]()
  for row in r: tables.mgetOrPut(row.text(0), @[]).add row.text(1)
  var list = newJArray()
  for name, cols in tables: list.add %*{"name": name, "columns": cols}
  return %*{"tables": list, "foreignKeys": fks, "schema": schema}

proc completion*(c: Ctx): Future[JsonNode] {.async.} =
  ## Names for the editor's autocomplete.
  if not c.s.isPg and c.dbArg.len == 0: return %*{"tables": [], "functions": []}
  let r =
    if c.s.isPg:
      await c.rows("""SELECT table_schema::text, table_name::text, column_name::text FROM information_schema.columns
        WHERE table_schema NOT IN ('pg_catalog','information_schema')
        ORDER BY table_schema, table_name, ordinal_position LIMIT 20000""")
    else:
      await c.rows("""SELECT TABLE_SCHEMA, TABLE_NAME, COLUMN_NAME FROM information_schema.COLUMNS
        WHERE TABLE_SCHEMA = ? ORDER BY TABLE_NAME, ORDINAL_POSITION LIMIT 20000""", c.dbArg)
  var tables = initOrderedTable[(string, string), seq[string]]()
  for row in r: tables.mgetOrPut((row.text(0), row.text(1)), @[]).add row.text(2)
  var list = newJArray()
  for key, cols in tables: list.add %*{"schema": key[0], "name": key[1], "columns": cols}
  let f = await c.rows(
    (if c.s.isPg: """SELECT DISTINCT p.proname::text FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
       WHERE n.nspname NOT IN ('pg_catalog','information_schema') ORDER BY 1 LIMIT 2000"""
     else: """SELECT DISTINCT ROUTINE_NAME FROM information_schema.ROUTINES
       WHERE ROUTINE_SCHEMA = DATABASE() ORDER BY 1 LIMIT 2000"""))
  return %*{"tables": list, "functions": f.rows.mapIt(it.text(0))}
