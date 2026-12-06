## Importing and restoring SQL scripts, and loading CSV files.

import std/[asyncdispatch, json, strutils, streams, parsecsv, monotimes, times]
import radiance
import core, splitter, sqlrun, meta, ops

proc content(c: Ctx): string =
  result = c.upload
  if result.startsWith("\xEF\xBB\xBF"): result = result[3 .. ^1]
  if result.len == 0: raise apiError("the file is empty")

proc importSql*(c: Ctx): Future[JsonNode] {.async.} =
  let script = c.content()
  if script.startsWith("\x1f\x8b"): raise apiError("this file is gzip compressed; unpack it first")
  if script.startsWith("PGDMP"):
    raise apiError("this is a pg_dump custom-format archive; use pg_restore, or export as plain SQL")
  let mysql = not c.s.isPg
  let statements = split(script, mysql)
  if statements.len == 0: raise apiError("the file contains no statements")
  if c.s.isPg:
    for st in statements:
      if st.sql.startsWith("\\"):
        raise apiError("line " & $st.line & ": psql commands such as " & st.sql.splitWhitespace[0] &
                       " are not SQL; export with pg_dump --inserts and remove them")
      if firstWord(st.sql, false) == "copy" and "stdin" in st.sql.toLowerAscii:
        raise apiError("line " & $st.line & ": COPY FROM stdin is not supported; export with pg_dump --inserts")
  let stopOnError = c.flag("stopOnError", true)
  let atomic = c.flag("transaction") and stopOnError
  let started = getMonoTime()
  let conn = await c.editorConnection()
  var ran, failed = 0
  var errors = newJArray()
  var rolledBack = false
  try:
    if atomic:
      discard await conn.queryRaw(if mysql: "START TRANSACTION" else: "BEGIN", timeoutMs = 0)
    for st in statements:
      try:
        discard await conn.queryRaw(st.sql, proc (row: Row): Future[void] {.async.} = discard, 0)
        inc ran
      except SqlError as e:
        inc failed
        if errors.len < 25:
          var err = errorJson((ref SqlError)(e))
          err["line"] = %st.line
          err["sql"] = %safeText(st.sql[0 ..< min(st.sql.len, 600)])
          errors.add err
        if stopOnError or not conn.usable: break
    if atomic and conn.usable:
      if failed > 0:
        discard await conn.queryRaw("ROLLBACK", timeoutMs = 0)
        rolledBack = true
      else:
        discard await conn.queryRaw("COMMIT", timeoutMs = 0)
  finally:
    await conn.close()
  return %*{"statements": statements.len, "ran": ran, "failed": failed, "errors": errors,
            "rolledBack": rolledBack, "ms": (getMonoTime() - started).inMilliseconds}

proc parseDelimiter(s: string): char =
  case s
  of "", ",": ','
  of "\\t", "tab", "\t": '\t'
  of ";", "|": s[0]
  else: raise apiError("unsupported delimiter")

proc importCsv*(c: Ctx): Future[JsonNode] {.async.} =
  let data = c.content()
  let delimiter = parseDelimiter(c.str("delimiter", ","))
  let header = c.flag("header", true)
  let emptyNull = c.flag("emptyIsNull", true)
  let nullText = c.str("nullText")
  let create = c.flag("createTable")
  let truncate = c.flag("truncate")
  let schema = c.schemaArg
  let table = c.need("table")
  let name = c.s.qname(schema, table)

  var parser: CsvParser
  parser.open(newStringStream(data), "upload.csv", separator = delimiter)
  var first: seq[string]
  try:
    if not parser.readRow(): raise apiError("the file has no rows")
  except CsvError as e: raise apiError("CSV: " & e.msg)
  first = parser.row

  var columns: seq[string]
  if create:
    for i, h in first:
      var n = if header: h.strip else: ""
      if n.len == 0: n = "column_" & $(i + 1)
      var candidate = n
      var k = 2
      while candidate.toLowerAscii in columns.join("\0").toLowerAscii.split('\0'):
        candidate = n & "_" & $k
        inc k
      columns.add candidate
  else:
    let existing = await c.columnInfo(schema, table)
    if header:
      for h in first:
        var match = ""
        for col in existing:
          if col.name == h.strip: match = col.name
        if match.len == 0:
          for col in existing:
            if cmpIgnoreCase(col.name, h.strip) == 0: match = col.name
        if match.len == 0:
          var names: seq[string]
          for col in existing: names.add col.name
          raise apiError("CSV column \"" & h & "\" is not in " & table & ". Table columns: " & names.join(", "))
        if match in columns: raise apiError("CSV column \"" & h & "\" appears twice")
        columns.add match
    else:
      if first.len > existing.len:
        raise apiError("the file has " & $first.len & " columns but " & table & " has " & $existing.len)
      for i in 0 ..< first.len: columns.add existing[i].name
  var quotedColumns: seq[string]
  for col in columns: quotedColumns.add c.s.ident(col)

  # Read everything first so that a broken file changes nothing.
  var records: seq[tuple[line: int, fields: seq[string]]]
  if not header: records.add (1, first)
  try:
    while parser.readRow():
      if parser.row.len != columns.len:
        raise apiError("line " & $parser.processedRows & ": expected " & $columns.len &
                       " fields but found " & $parser.row.len)
      records.add (parser.processedRows, parser.row)
  except CsvError as e: raise apiError("CSV: " & e.msg)

  let head = "INSERT INTO " & name & " (" & quotedColumns.join(", ") & ") VALUES "
  let marks = "(" & repeat("?, ", columns.len - 1) & "?)"
  let batch = max(1, min(500, 30_000 div columns.len))
  proc params(fields: seq[string]): seq[SqlValue] =
    for f in fields:
      if (emptyNull and f.len == 0) or (nullText.len > 0 and f == nullText): result.add sqlNull
      else: result.add toSql(f)

  if create:
    var defs: seq[string]
    for col in quotedColumns: defs.add col & (if c.s.isPg: " text" else: " longtext")
    await c.execSql(@["CREATE TABLE " & name & " (" & defs.join(", ") & ")"])
  try:
    c.target.transaction(tx):
      if truncate and not create:
        # DELETE, unlike TRUNCATE on MySQL, can still be rolled back.
        discard await tx.run("DELETE FROM " & name, @[], 0)
      var at = 0
      while at < records.len:
        let stop = min(records.len, at + batch)
        var values: seq[SqlValue]
        var groups: seq[string]
        for i in at ..< stop:
          values.add params(records[i].fields)
          groups.add marks
        var bad: ref SqlError
        try:
          tx.transaction:
            discard await tx.run(head & groups.join(", "), values, 0)
        except SqlError as e:
          bad = (ref SqlError)(e)
        if bad != nil:
          # Find the offending line.
          for i in at ..< stop:
            try:
              tx.transaction:
                discard await tx.run(head & marks, params(records[i].fields), 0)
            except SqlError as e:
              raise apiError("line " & $records[i].line & ": " & (ref SqlError)(e).summary &
                             ". Nothing was imported.")
          raise bad
        at = stop
  except CatchableError as e:
    if create:
      try: await c.execSql(@["DROP TABLE " & name])
      except CatchableError: discard
    raise e
  return done(%*{"rows": records.len, "columns": columns})
