## Error types. Every failure raised by Radiance is a `SqlError` subclass that
## carries structured fields and renders as a readable, multi-line report.

import std/[strutils, unicode]

type
  DbKind* = enum
    dkPostgres = "PostgreSQL"
    dkMySql = "MySQL"
    dkMariaDb = "MariaDB"

  ErrorKind* = enum
    ekConnection = "connection error"
    ekAuth = "authentication failed"
    ekQuery = "query failed"
    ekIntegrity = "constraint violated"
    ekTimeout = "timed out"
    ekUsage = "invalid use"
    ekDecode = "could not decode value"

  Violation* = enum
    vNone = "none"
    vUnique = "unique"
    vForeignKey = "foreign key"
    vNotNull = "not null"
    vCheck = "check"
    vExclusion = "exclusion"
    vOther = "integrity"

  SqlError* = object of CatchableError
    kind*: ErrorKind
    database*: string        ## "PostgreSQL", "MySQL", "MariaDB" or "" if unknown
    summary*: string         ## one-line headline, without any decoration
    sqlState*: string        ## five character SQLSTATE, if the server sent one
    vendorCode*: int         ## MySQL/MariaDB error number
    serverMessage*: string   ## the server's message, untouched
    detail*: string
    hint*: string
    sql*: string             ## the statement as you wrote it
    position*: int           ## 1-based character offset into `sql`, 0 if unknown
    params*: string          ## rendered parameter list
    table*, column*, constraint*: string
    retryable*: bool         ## true for deadlocks and serialization failures

  ConnectionError* = object of SqlError
    ## The server could not be reached, or an open connection was lost.
  AuthError* = object of SqlError
    ## The server rejected the credentials or the authentication method.
  QueryError* = object of SqlError
    ## The server rejected a statement.
  IntegrityError* = object of QueryError
    ## A unique, foreign key, not-null or check constraint was violated.
    violation*: Violation
  SqlTimeoutError* = object of SqlError
    ## A connect, query or pool-acquire deadline passed.
  UsageError* = object of SqlError
    ## The library was called incorrectly. Usually a bug in the calling code.
  DecodeError* = object of SqlError
    ## A value could not be converted to the requested Nim type.

proc codeText(e: ref SqlError): string =
  var parts: seq[string]
  if e.sqlState.len > 0: parts.add "SQLSTATE " & e.sqlState
  if e.vendorCode != 0: parts.add "error " & $e.vendorCode
  if parts.len > 0: " (" & parts.join(", ") & ")" else: ""

proc sourceExcerpt(sql: string, position: int): string =
  ## Shows the statement with a caret under `position` (1-based, in characters).
  const context = 3
  const width = 100
  let lines = sql.strip(leading = false).split('\n')
  var errLine = -1
  var errCol = 0
  if position > 0:
    var seen = 0
    for i, line in lines:
      let n = line.runeLen + 1
      if position <= seen + n:
        errLine = i
        errCol = position - seen - 1
        break
      seen += n
  var first = 0
  var last = lines.high
  if errLine >= 0:
    first = max(0, errLine - context)
    last = min(lines.high, errLine + context)
  elif lines.len > 12:
    last = 11
  var o: seq[string]
  let gutter = len($(last + 1))
  for i in first .. last:
    var line = lines[i].replace("\t", " ").replace("\r", "")
    var col = errCol
    # Keep very long lines readable by showing a window around the caret.
    if line.runeLen > width:
      var start = 0
      if i == errLine and col > width div 2: start = col - width div 2
      let cut = line.runeSubStr(start, width)
      line = (if start > 0: "..." else: "") & cut &
             (if start + width < line.runeLen: "..." else: "")
      if start > 0: col = col - start + 3
    let prefix =
      if lines.len > 1: "  " & align($(i + 1), gutter) & " | "
      else: "  "
    o.add prefix & line
    if i == errLine:
      let pad =
        if lines.len > 1: "  " & repeat(' ', gutter) & " | "
        else: "  "
      o.add pad & repeat(' ', max(col, 0)) & "^"
  if last < lines.high: o.add "  ..."
  o.join("\n")

proc report*(e: ref SqlError): string =
  ## The full human readable report, built from the error's fields. Unlike
  ## `e.msg`, it never contains Nim's async traceback.
  result = "[radiance] "
  if e.database.len > 0: result.add e.database & " "
  result.add $e.kind & ": " & e.summary & codeText(e)
  if e.sql.len > 0:
    result.add "\n\n" & sourceExcerpt(e.sql, e.position) & "\n"
  var facts: seq[(string, string)]
  if e.params.len > 0: facts.add ("Params", e.params)
  if e.detail.len > 0: facts.add ("Detail", e.detail)
  var where: seq[string]
  if e.table.len > 0: where.add "table " & e.table
  if e.column.len > 0: where.add "column " & e.column
  if e.constraint.len > 0: where.add "constraint " & e.constraint
  if where.len > 0: facts.add ("Where", where.join(", "))
  if e.hint.len > 0: facts.add ("Hint", e.hint)
  for (label, text) in facts:
    result.add "\n  " & label & ": " & text.replace("\n", "\n    ")

proc finalize*(e: ref SqlError) =
  ## Refreshes `e.msg` after fields have changed.
  e.msg = report(e)

template newSqlError*(T: typedesc, errKind: ErrorKind, headline: string,
                      hintText = "", db = ""): untyped =
  block:
    let err = (ref T)(kind: errKind, summary: headline, hint: hintText,
                      database: db)
    err.msg = report(err)
    err

proc usageError*(headline: string, hint = ""): ref UsageError =
  newSqlError(UsageError, ekUsage, headline, hint)

proc decodeError*(headline: string, hint = ""): ref DecodeError =
  newSqlError(DecodeError, ekDecode, headline, hint)

proc connectionError*(headline: string, hint = "", db = ""): ref ConnectionError =
  newSqlError(ConnectionError, ekConnection, headline, hint, db)

proc authError*(headline: string, hint = "", db = ""): ref AuthError =
  newSqlError(AuthError, ekAuth, headline, hint, db)

proc timeoutError*(headline: string, hint = "", db = ""): ref SqlTimeoutError =
  newSqlError(SqlTimeoutError, ekTimeout, headline, hint, db)
