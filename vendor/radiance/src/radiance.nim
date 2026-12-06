## Radiance: a fully asynchronous PostgreSQL, MySQL and MariaDB driver.
##
## .. code-block:: nim
##   import std/asyncdispatch, radiance
##
##   proc main() {.async.} =
##     let db = newPool("postgres://app:secret@localhost/shop")
##     let users = await db.query("SELECT id, name FROM users WHERE age > ?", 18)
##     for row in users:
##       echo row["id"].asInt, " ", row["name"].asString
##     await db.close()
##
##   waitFor main()

import std/[asyncdispatch, options, macros]
import radiance/[errors, values, result, mapping, config, driver, postgres, pool]

export errors, values, result, mapping, config, options
export pool
export driver.Connection, driver.RowHandler, driver.TxHandle, driver.ping,
  driver.close, driver.usable, driver.beginTransaction, driver.commitTransaction,
  driver.rollbackTransaction
export postgres.PgConnection, postgres.Notification, postgres.listen,
  postgres.unlisten, postgres.waitForNotification

type Database* = Connection | Pool
  ## Everything that can run statements.

proc run*(c: Connection, sql: string, params: seq[SqlValue] = @[],
          timeoutMs = -1): Future[ResultSet] =
  ## Runs a statement with a parameter list built at run time.
  ## `timeoutMs`: -1 uses the configured `query_timeout`, 0 disables it.
  driver.run(c, sql, params, timeoutMs, nil)

proc run*(p: Pool, sql: string, params: seq[SqlValue] = @[],
          timeoutMs = -1): Future[ResultSet] {.async.} =
  let c = await p.acquire()
  try:
    result = await driver.run(c, sql, params, timeoutMs, nil)
  finally:
    await p.release(c)

proc script*(c: Connection, sql: string, timeoutMs = -1): Future[seq[ResultSet]] =
  ## Runs several `;` separated statements without parameters, e.g. a migration.
  ## Never build `sql` from user input.
  runScript(c, sql, timeoutMs)

proc script*(p: Pool, sql: string, timeoutMs = -1): Future[seq[ResultSet]] {.async.} =
  let c = await p.acquire()
  try:
    result = await runScript(c, sql, timeoutMs)
  finally:
    await p.release(c)

proc query*(db: Database, sql: string,
            params: varargs[SqlValue, toSql]): Future[ResultSet] =
  ## Runs a statement. `?` marks a parameter (PostgreSQL also accepts `$1`).
  db.run(sql, @params)

proc exec*(db: Database, sql: string,
           params: varargs[SqlValue, toSql]): Future[int64] =
  ## Runs a statement and returns the number of affected rows.
  proc impl(work: Future[ResultSet]): Future[int64] {.async.} =
    return (await work).affectedRows
  impl(db.run(sql, @params))

proc firstRow(work: Future[ResultSet]): Future[Option[Row]] {.async.} =
  let res = await work
  if res.len > 0: return some(res.rows[0])
  return none(Row)

proc queryOne*(db: Database, sql: string,
               params: varargs[SqlValue, toSql]): Future[Option[Row]] =
  ## The first row, or none.
  firstRow(db.run(sql, @params))

proc firstValue(work: Future[ResultSet], sql: string): Future[Cell] {.async.} =
  let res = await work
  if res.len == 0 or res.rows[0].len == 0:
    let e = usageError("queryValue: the statement returned no rows",
                       "Use queryOne when a missing row is expected.")
    e.sql = sql
    finalize(e)
    raise e
  return res.rows[0][0]

proc queryValue*(db: Database, sql: string,
                 params: varargs[SqlValue, toSql]): Future[Cell] =
  ## The first column of the first row.
  firstValue(db.run(sql, @params), sql)

proc mapRows[T](work: Future[ResultSet], t: typedesc[T]): Future[seq[T]] {.async.} =
  mixin to
  let res = await work
  return res.to(T)

proc queryAs*[T](db: Database, t: typedesc[T], sql: string,
                 params: varargs[SqlValue, toSql]): Future[seq[T]] =
  ## Rows mapped onto objects: `await db.queryAs(User, "SELECT * FROM users")`.
  mapRows(db.run(sql, @params), T)

proc queryEach*(c: Connection, sql: string, params: seq[SqlValue],
                onRow: RowHandler, timeoutMs = 0): Future[void] {.async.} =
  ## Streams rows to `onRow` one at a time without holding them all in memory.
  ## The next row is read only after the callback's future completes.
  discard await driver.run(c, sql, params, timeoutMs, onRow)

proc queryEach*(p: Pool, sql: string, params: seq[SqlValue],
                onRow: RowHandler, timeoutMs = 0): Future[void] {.async.} =
  let c = await p.acquire()
  try:
    await queryEach(c, sql, params, onRow, timeoutMs)
  finally:
    await p.release(c)

proc queryEach*(db: Database, sql: string, onRow: RowHandler): Future[void] =
  db.queryEach(sql, @[], onRow)

proc queryRaw*(c: Connection, sql: string, onRow: RowHandler = nil,
               timeoutMs = -1): Future[ResultSet] =
  ## Runs one statement exactly as written: no `?` rewriting or counting. Rows
  ## go to `onRow` when given. For SQL typed by a person, e.g. an editor.
  driver.run(c, sql, @[], timeoutMs, onRow, raw = true)

# --- scoped helpers ----------------------------------------------------------

proc checkEscapes(n: NimNode, inLoop: bool) =
  case n.kind
  of nnkReturnStmt:
    error("`return` would skip commit or release; set a variable instead and " &
          "return after the block", n)
  of nnkBreakStmt, nnkContinueStmt:
    if not inLoop:
      error("`break`/`continue` cannot leave a transaction or withConnection block", n)
  of nnkProcDef, nnkFuncDef, nnkLambda, nnkDo, nnkIteratorDef, nnkMethodDef,
     nnkTemplateDef, nnkMacroDef:
    return
  else: discard
  let loop = inLoop or n.kind in {nnkForStmt, nnkWhileStmt}
  for child in n: checkEscapes(child, loop)

macro noEscape(body: untyped): untyped =
  checkEscapes(body, false)
  body

template transactionBody(conn: Connection, options: string, body: untyped) =
  let handle = await beginTransaction(conn, options)
  var failure: ref Exception = nil
  try:
    noEscape(body)
  except Exception as caught:
    failure = caught
  if failure == nil:
    await commitTransaction(conn, handle)
  else:
    try:
      await rollbackTransaction(conn, handle)
    except UsageError:
      discard          # overlap: the connection is gone; report the first error
    raise failure

template transaction*(conn: Connection, body: untyped) =
  ## Commits when the block finishes, rolls back when it raises. Nesting uses
  ## savepoints. Use inside an async proc.
  block:
    let target = conn
    transactionBody(target, "", body)

template transactionWith*(conn: Connection, options: string, body: untyped) =
  ## `conn.transactionWith("ISOLATION LEVEL SERIALIZABLE"):`
  block:
    let target = conn
    transactionBody(target, options, body)

template withConnection*(pool: Pool, name: untyped, body: untyped) =
  ## Borrows a connection for the block and always releases it.
  block:
    let source = pool
    let name = await source.acquire()
    var failure: ref Exception = nil
    try:
      noEscape(body)
    except Exception as caught:
      failure = caught
    await source.release(name)
    if failure != nil: raise failure

template transaction*(pool: Pool, name: untyped, body: untyped) =
  ## `pool.transaction(tx): await tx.exec(...)`
  pool.withConnection(name):
    transactionBody(name, "", body)

proc postgres*(c: Connection): PgConnection =
  ## Access to PostgreSQL-only features such as `listen`.
  if not (c of PgConnection):
    raise usageError("this is a " & $c.kind & " connection, not PostgreSQL")
  PgConnection(c)
