## The SQL editor: runs a script one statement at a time and reports each.

import std/[asyncdispatch, json, strutils, tables, monotimes, times, unicode]
import radiance
import radiance/driver
import core, splitter

const readWords = ["select", "show", "explain", "describe", "desc", "with", "table", "values"]

proc errorJson*(e: ref SqlError): JsonNode =
  %*{"type": $e.kind, "message": safeText(e.summary), "report": safeText(e.report),
     "hint": safeText(e.hint), "detail": safeText(e.detail), "sqlState": e.sqlState,
     "code": e.vendorCode, "table": e.table, "column": e.column, "constraint": e.constraint}

proc location(script: string, st: Statement, position: int): (int, int) =
  ## Line and column in the whole script for a character position in a statement.
  var line = st.line
  var col = 1
  var before = st.offset
  var lineStart = script.rfind('\n', 0, max(0, before - 1))
  if before > 0 and lineStart >= 0: col = script[lineStart + 1 ..< before].runeLen + 1
  else: col = script[0 ..< before].runeLen + 1
  if position > 0:
    var n = 1
    for r in st.sql.runes:
      if n >= position: break
      if r == Rune('\n'):
        inc line
        col = 1
      else: inc col
      inc n
  (line, col)

proc checkReadOnly*(c: Ctx, sql: string) =
  let word = firstWord(sql, not c.s.isPg)
  let low = sql.toLowerAscii
  if word notin readWords or (not c.s.isPg and ("outfile" in low or "dumpfile" in low)):
    raise apiError("read-only mode: only " & readWords.join(", ").toUpperAscii &
                   " statements may run", 403)

proc editorConnection*(c: Ctx): Future[Connection] {.async.} =
  ## A fresh session, so SET statements and temporary tables never leak into
  ## other requests.
  if not c.s.connected: raise apiError("not connected to a database server", 409)
  var cfg = c.s.config
  cfg.database = c.dbArg
  if c.s.isPg:
    let schema = c.str("schema")
    if schema.len > 0:
      cfg.searchPath = c.s.ident(schema) & (if schema == "public": "" else: ", public")
  return await connect(cfg)

proc run*(c: Ctx): Future[JsonNode] {.async.} =
  let script = c.need("sql")
  let mysql = not c.s.isPg
  let statements = split(script, mysql)
  if statements.len == 0: raise apiError("there is no statement to run")
  let readOnly = c.app.options.readOnly
  if readOnly:
    for st in statements: c.checkReadOnly(st.sql)
  let keepGoing = c.flag("continueOnError")
  let maxRows = c.app.options.maxRows
  let timeout = c.app.options.queryTimeout * 1000
  let runId = c.str("runId")
  var results = newJArray()
  let conn = await c.editorConnection()
  if runId.len > 0: c.s.running[runId] = conn
  var failed = 0
  var ran = 0
  var shown = 0
  var note = ""
  let started = getMonoTime()
  try:
    for index, st in statements:
      if not conn.usable:
        note = "The connection was lost; the remaining statements were not run."
        break
      let t = getMonoTime()
      var rows = newJArray()
      var columns: JsonNode = nil
      let count = new int
      let keep = proc (row: Row): Future[void] {.async.} =
        if columns == nil: columns = columnsJson(row.meta)
        if count[] < maxRows and shown < 4_000_000:
          let j = rowJson(row)
          rows.add j
          shown += row.len * 16
        inc count[]
      var entry = %*{"index": index, "sql": safeText(st.sql), "line": st.line}
      try:
        if readOnly:
          discard await conn.queryRaw(if mysql: "START TRANSACTION READ ONLY" else: "BEGIN READ ONLY")
          # After the first query PostgreSQL no longer lets the mode change.
          discard await conn.queryRaw("SELECT 1")
        var res: ResultSet
        var problem: ref SqlError
        try:
          res = await conn.queryRaw(st.sql, keep, timeout)
        except SqlError as e:
          problem = (ref SqlError)(e)
        if readOnly and conn.usable:
          try: discard await conn.queryRaw("ROLLBACK")
          except SqlError: discard
        if problem != nil: raise problem
        if columns == nil and res.meta != nil: columns = columnsJson(res.meta)
        entry["ok"] = %true
        if columns != nil:
          entry["columns"] = columns
          entry["rows"] = rows
          entry["total"] = %count[]
          entry["truncated"] = %(count[] > rows.len)
        else:
          entry["affected"] = %res.affectedRows
          if res.lastInsertId > 0: entry["lastInsertId"] = %res.lastInsertId
          entry["command"] = %res.command
      except SqlError as e:
        inc failed
        entry["ok"] = %false
        var err = errorJson((ref SqlError)(e))
        let (line, col) = location(script, st, (ref SqlError)(e).position)
        err["line"] = %line
        err["column"] = %col
        entry["error"] = err
      entry["ms"] = %((getMonoTime() - t).inMicroseconds.float / 1000)
      inc ran
      if results.len < 300 or not entry["ok"].getBool: results.add entry
      if not entry["ok"].getBool and not keepGoing: break
    if conn.usable and conn.inTransaction and note.len == 0 and not readOnly:
      note = "The script left a transaction open. It was rolled back."
  finally:
    c.s.running.del(runId)
    await conn.close()
  return %*{"results": results, "statements": statements.len, "ran": ran, "failed": failed,
            "note": note, "ms": (getMonoTime() - started).inMicroseconds.float / 1000}

proc cancel*(c: Ctx): Future[JsonNode] {.async.} =
  let id = c.need("runId")
  if id notin c.s.running: return %*{"ok": false}
  await c.s.running[id].doCancel()
  return done()
