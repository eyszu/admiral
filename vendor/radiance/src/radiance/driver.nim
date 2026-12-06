## Behaviour shared by both database drivers: serialising access to a
## connection, deadlines, error enrichment, logging and transactions.

import std/[asyncdispatch, deques, monotimes, times, strutils]
import errors, values, result, config, sqltext, suggest, timers, transport

type
  RowHandler* = proc (row: Row): Future[void] {.closure, gcsafe.}

  AsyncLock = object
    held: bool
    queue: Deque[Future[void]]

  Connection* = ref object of RootObj
    config*: Config
    kind*: DbKind
    serverVersion*: string
    backendId*: int64          ## PostgreSQL backend pid / MySQL thread id
    closed*: bool              ## closed by you
    broken*: bool              ## unusable after a network or protocol failure
    inTransaction*: bool       ## as last reported by the server
    transactionFailed*: bool   ## the open transaction can only be rolled back
    txDepth*: int
    lock: AsyncLock
    activity: string           ## set while streaming or listening
    createdAt*, lastUsed*: MonoTime
    leased*: bool              ## handed out by a pool
    owner*: RootRef            ## the owning pool

  Mode* = enum
    mQuery, mStream

  TxHandle* = object
    depth*: int

method doQuery*(c: Connection, sql: string, params: seq[SqlValue],
                onRow: RowHandler): Future[ResultSet] {.base, gcsafe.} =
  raiseAssert "not implemented"
method doScript*(c: Connection, sql: string): Future[seq[ResultSet]] {.base, gcsafe.} =
  raiseAssert "not implemented"
method doCancel*(c: Connection): Future[void] {.base, gcsafe.} =
  raiseAssert "not implemented"
method doPing*(c: Connection): Future[void] {.base, gcsafe.} =
  raiseAssert "not implemented"
method doClose*(c: Connection): Future[void] {.base, gcsafe.} =
  raiseAssert "not implemented"
method finishedEarly*(c: Connection, r: ResultSet, sql: string): bool {.base, gcsafe.} =
  ## True when a statement that "succeeded" after being cancelled was in fact
  ## cut short, so its result must not be trusted.
  false
method abort*(c: Connection) {.base, gcsafe.} =
  raiseAssert "not implemented"
method dialect*(c: Connection): Dialect {.base, gcsafe.} =
  raiseAssert "not implemented"
method suggestNames*(c: Connection, e: ref SqlError): Future[string] {.base, gcsafe.} =
  raiseAssert "not implemented"

proc initConnection*(c: Connection, cfg: Config) =
  c.config = cfg
  c.kind = cfg.kind
  c.lock.queue = initDeque[Future[void]]()
  c.createdAt = getMonoTime()
  c.lastUsed = c.createdAt

proc usable*(c: Connection): bool = not (c.closed or c.broken)
proc busy*(c: Connection): bool =
  ## True while a statement, stream or notification wait is in progress.
  c.lock.held

proc acquireLock(c: Connection): Future[void] =
  let f = newFuture[void]("radiance.lock")
  if not c.lock.held:
    c.lock.held = true
    f.complete()
  else:
    c.lock.queue.addLast f
  f

proc releaseLock(c: Connection) =
  if c.lock.queue.len > 0:
    c.lock.queue.popFirst().complete()
  else:
    c.lock.held = false

proc unusable(c: Connection): ref ConnectionError =
  if c.closed:
    connectionError("the connection is closed", "Open a new connection or use a Pool.", $c.kind)
  else:
    connectionError("the connection is broken after an earlier failure",
      "Open a new connection. A Pool replaces broken connections automatically.", $c.kind)

proc checkReady(c: Connection) =
  if not c.usable: raise c.unusable
  if c.activity.len > 0:
    let e = usageError("this connection is busy " & c.activity,
      "Run the statement on another connection (a Pool makes this easy).")
    e.database = $c.kind
    finalize(e)
    raise e

proc renderParams*(c: Connection, params: seq[SqlValue]): string =
  if params.len == 0: return ""
  if not c.config.showParams: return $params.len & " value(s), hidden"
  var parts: seq[string]
  for i, p in params:
    if i == 20:
      parts.add "... " & $(params.len - 20) & " more"
      break
    let name = if c.kind == dkPostgres: "$" & $(i+1) else: "#" & $(i+1)
    parts.add name & " = " & shortRepr(p) &
      (if p.kind == vkNull: "" else: " (" & $p.kind & ")")
  parts.join(", ")

proc notify(c: Connection, sql, params: string, started: MonoTime, rows: int,
            error: string) =
  if c.config.onQuery == nil and not c.config.debug: return
  let ms = float((getMonoTime() - started).inMicroseconds) / 1000.0
  let ev = QueryEvent(sql: sql, params: params, durationMs: ms, rows: rows, error: error)
  if c.config.debug:
    var line = "[radiance " & $c.kind & " #" & $c.backendId & "] " &
      formatFloat(ms, ffDecimal, 2) & "ms " & sql.splitWhitespace.join(" ")
    if params.len > 0: line.add "  {" & params & "}"
    line.add(if error.len > 0: "  ERROR: " & error else: "  -> " & $rows & " row(s)")
    try: stderr.writeLine line
    except IOError: discard
  if c.config.onQuery != nil:
    try: c.config.onQuery(ev)
    except Exception as e:
      try: stderr.writeLine "[radiance] onQuery hook raised: " & e.msg
      except IOError: discard

proc fail(c: Connection, message: string): ref UsageError =
  result = usageError(message)
  result.database = $c.kind
  finalize(result)

proc withDeadline[T](c: Connection, work: Future[T], ms: int,
                     cutShort: proc (r: T): bool {.gcsafe.}): Future[T] {.async.} =
  if ms <= 0:
    return await work
  if (await finishedWithin(work, ms)) or work.finished:
    return await work
  # Deadline passed: ask the server to cancel, then wait for the reply so the
  # connection stays in step.
  let cancel = c.doCancel()
  discard await finishedWithin(cancel, 3000)
  # A cancel that may still be in flight could hit a later statement, so a
  # connection is only reused once the server has acknowledged it.
  let confirmed = cancel.finished and not cancel.failed
  if not (await finishedWithin(work, if confirmed: 3000 else: 500)) and not work.finished:
    c.broken = true
    c.abort()
    discard await finishedWithin(work, 1000)
  if not confirmed:
    c.broken = true
    c.abort()
  if work.finished:
    if not work.failed:
      let r = work.read
      # It completed anyway: any change has taken effect, so report success.
      if not cutShort(r): return r
    elif work.error of ConnectionError:
      c.broken = true
  raise timeoutError("the statement did not finish within " & $ms & " ms",
    (if c.broken: "Cancellation could not be confirmed, so the connection was dropped. " &
                  "A statement that changes data may or may not have taken effect."
     else: "It was cancelled on the server. Raise query_timeout, or make the query faster."),
    $c.kind)

proc enrich(c: Connection, e: ref SqlError, sql: string, prepared: Prepared,
            params: string) {.async.} =
  if e.database.len == 0: e.database = $c.kind
  if e.sql.len == 0: e.sql = sql
  if e.params.len == 0: e.params = params
  e.position = originalPosition(prepared, sql, e.position)
  if c.config.suggestions and e of QueryError and e.hint.len == 0 and
     c.usable and not c.inTransaction:
    try:
      let lookup = c.suggestNames(e)
      if (await finishedWithin(lookup, 2000)) or lookup.finished:
        e.hint = await lookup
      else:
        c.broken = true
        c.abort()
    except CatchableError: discard
  finalize(e)

proc run*(c: Connection, sql: string, params: seq[SqlValue], timeoutMs: int,
          onRow: RowHandler, raw = false): Future[ResultSet] {.async.} =
  ## The core entry point behind `query`, `exec` and `queryEach`.
  ## `timeoutMs`: -1 uses the configured default, 0 disables.
  c.checkReady()
  let d = c.dialect()
  # `raw` sends the text untouched, for SQL typed by a person.
  let prepared = if raw: Prepared(text: sql, count: -1) else: prepareSql(sql, d)
  let problem = paramProblem(sql, prepared, params.len, d)
  if problem != nil:
    problem.database = $c.kind
    problem.params = c.renderParams(params)
    finalize(problem)
    raise problem
  if sql.strip.len == 0: raise c.fail("the SQL statement is empty")
  await c.acquireLock()
  let started = getMonoTime()
  var rendered = ""
  try:
    c.checkReady()
    if c.transactionFailed and c.txDepth > 0 and c.kind != dkPostgres:
      raise c.fail("the server already rolled this transaction back " &
                   "(after a deadlock); leave the transaction block")
    var callbackError: ref Exception
    var seen = new int
    var wrapped: RowHandler
    if onRow != nil:
      c.activity = "streaming rows to queryEach"
      wrapped = proc (row: Row): Future[void] {.async.} =
        inc seen[]
        try:
          await onRow(row)
        except Exception as e:
          callbackError = e
          raise
    var ms = timeoutMs
    if ms < 0: ms = if onRow == nil: c.config.queryTimeoutMs else: 0
    try:
      let work = c.doQuery(prepared.text, params, wrapped)
      result = await withDeadline(c, work, ms,
        proc (r: ResultSet): bool = c.finishedEarly(r, prepared.text))
    except SqlError as e:
      if callbackError != nil and e.msg == callbackError.msg: raise
      if e of ConnectionError:
        c.broken = true
        c.abort()
      rendered = c.renderParams(params)
      c.activity = ""
      await enrich(c, e, sql, prepared, rendered)
      raise e
    except CatchableError as e:
      if callbackError == nil:
        # Anything unexpected leaves the protocol in an unknown state.
        c.broken = true
        c.abort()
        let wrappedError = connectionError("unexpected failure: " & cleanMessage(e),
                                           "", $c.kind)
        wrappedError.sql = sql
        finalize(wrappedError)
        raise wrappedError
      raise
    if c.config.onQuery != nil or c.config.debug:
      notify(c, sql, c.renderParams(params), started,
             (if onRow != nil: seen[] elif result.meta != nil: result.len
              else: int(result.affectedRows)), "")
  except CatchableError as e:
    if c.config.onQuery != nil or c.config.debug:
      let short = if e of SqlError: (ref SqlError)(e).summary else: cleanMessage(e)
      notify(c, sql, c.renderParams(params), started, 0, short)
    raise
  finally:
    c.activity = ""
    c.lastUsed = getMonoTime()
    c.releaseLock()

proc runScript*(c: Connection, sql: string, timeoutMs = -1): Future[seq[ResultSet]] {.async.} =
  c.checkReady()
  await c.acquireLock()
  let started = getMonoTime()
  try:
    c.checkReady()
    var ms = timeoutMs
    if ms < 0: ms = c.config.queryTimeoutMs
    try:
      result = await withDeadline(c, c.doScript(sql), ms,
        proc (r: seq[ResultSet]): bool = false)
    except SqlError as e:
      if e of ConnectionError:
        c.broken = true
        c.abort()
      await enrich(c, e, (if e.sql.len > 0: e.sql else: sql), Prepared(), "")
      notify(c, sql, "", started, 0, e.summary)
      raise e
    except CatchableError as e:
      c.broken = true
      c.abort()
      raise connectionError("unexpected failure: " & cleanMessage(e), "", $c.kind)
    notify(c, sql, "", started, result.len, "")
  finally:
    c.lastUsed = getMonoTime()
    c.releaseLock()

proc ping*(c: Connection) {.async.} =
  ## Round trip to the server; raises if the connection is not usable.
  c.checkReady()
  await c.acquireLock()
  try:
    c.checkReady()
    let work = c.doPing()
    if not (await finishedWithin(work, 5000)) and not work.finished:
      c.broken = true
      c.abort()
      raise timeoutError("ping got no reply within 5 s", "", $c.kind)
    await work
  except ConnectionError:
    c.broken = true
    raise
  finally:
    c.lastUsed = getMonoTime()
    c.releaseLock()

proc close*(c: Connection) {.async.} =
  ## Closes the connection. A statement still running on it fails.
  if c.closed: return
  c.closed = true
  if c.lock.held or c.broken:
    c.abort()
  else:
    c.lock.held = true
    try:
      let bye = c.doClose()
      discard await finishedWithin(bye, 1000)
    except CatchableError: discard
    c.abort()
    c.releaseLock()

proc claim*(c: Connection, activity: string) {.async.} =
  ## Takes exclusive use of the connection for a long running activity.
  c.checkReady()
  await c.acquireLock()
  if not c.usable:
    c.releaseLock()
    raise c.unusable
  c.activity = activity

proc unclaim*(c: Connection) =
  c.activity = ""
  c.releaseLock()

proc schemaHint*(c: Connection, wanted: string, wantColumn: bool, sql,
                 listing: string): Future[string] {.async.} =
  ## Suggests a similar table or column name. `listing` must select
  ## (table_name, column_name) pairs of the visible schema.
  let found = await c.doQuery(listing, @[], nil)
  var names, preferred: seq[string]
  let lowered = sql.toLowerAscii
  for row in found.rows:
    let table = $row.values[0]
    if wantColumn:
      let column = $row.values[1]
      names.add column
      if table.toLowerAscii in lowered: preferred.add column
    else:
      names.add table
  if preferred.len > 0:
    result = didYouMean(wanted, preferred)
  if result.len == 0:
    result = didYouMean(wanted, names)

# --- transactions -----------------------------------------------------------

proc plain(c: Connection, sql: string): Future[ResultSet] =
  c.run(sql, @[], -1, nil)

proc beginTransaction*(c: Connection, options = ""): Future[TxHandle] {.async.} =
  ## Starts a transaction, or a savepoint when already inside one. `options`
  ## is appended to the outermost BEGIN, e.g. "ISOLATION LEVEL SERIALIZABLE"
  ## (PostgreSQL) or "READ ONLY".
  let depth = c.txDepth
  if depth == 0:
    c.transactionFailed = false
    if c.kind == dkPostgres:
      discard await c.plain(if options.len > 0: "BEGIN " & options else: "BEGIN")
    else:
      if options.toUpperAscii.startsWith("ISOLATION"):
        discard await c.plain("SET TRANSACTION " & options)
        discard await c.plain("START TRANSACTION")
      else:
        discard await c.plain(if options.len > 0: "START TRANSACTION " & options
                              else: "START TRANSACTION")
  else:
    if options.len > 0:
      raise c.fail("transaction options are only allowed on the outermost transaction")
    discard await c.plain("SAVEPOINT radiance_sp_" & $depth)
  inc c.txDepth
  return TxHandle(depth: depth)

proc overlapped(c: Connection): ref UsageError =
  ## Two tasks ran transactions on one connection. Nothing can be trusted any
  ## more, so the connection is dropped and the server rolls everything back.
  c.broken = true
  c.abort()
  result = usageError("transactions on this connection overlapped; the connection " &
    "was dropped and the server rolls the work back",
    "Concurrent tasks must not share a transaction's connection. Use pool.transaction(tx).")
  result.database = $c.kind
  finalize(result)

proc rollbackTransaction*(c: Connection, tx: TxHandle) {.async.} =
  ## Never raises for a lost connection: the server rolls back by itself.
  if c.txDepth <= tx.depth: return
  if c.txDepth > tx.depth + 1:
    c.txDepth = tx.depth
    raise c.overlapped()
  c.txDepth = tx.depth
  if not c.usable: return
  try:
    if tx.depth == 0:
      discard await c.plain("ROLLBACK")
      c.transactionFailed = false
    elif not (c.transactionFailed and c.kind != dkPostgres):
      discard await c.plain("ROLLBACK TO SAVEPOINT radiance_sp_" & $tx.depth)
      discard await c.plain("RELEASE SAVEPOINT radiance_sp_" & $tx.depth)
  except CatchableError:
    # A connection whose rollback failed must not be reused.
    c.broken = true
    c.abort()

proc commitTransaction*(c: Connection, tx: TxHandle) {.async.} =
  if c.txDepth != tx.depth + 1:
    raise c.overlapped()
  if c.transactionFailed:
    await c.rollbackTransaction(tx)
    raise newSqlError(QueryError, ekQuery,
      "the transaction was rolled back because a statement inside it failed",
      "An error was caught inside the transaction block. Let it propagate, or wrap " &
      "the risky statement in a nested transaction (savepoint).", $c.kind)
  try:
    if tx.depth == 0:
      discard await c.plain("COMMIT")
    else:
      discard await c.plain("RELEASE SAVEPOINT radiance_sp_" & $tx.depth)
    c.txDepth = tx.depth
  except CatchableError:
    if c.txDepth == tx.depth + 1:
      await c.rollbackTransaction(tx)
    raise
