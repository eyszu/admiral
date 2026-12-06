## A connection pool.

import std/[asyncdispatch, deques, monotimes, times]
import errors, config, driver, postgres, mysql, timers, transport

proc open(cfg: Config): tuple[conn: Connection, ready: Future[void]] =
  if cfg.kind == dkPostgres:
    let (c, ready) = newPgConnection(cfg)
    (Connection(c), ready)
  else:
    let (c, ready) = newMyConnection(cfg)
    (Connection(c), ready)

proc connect*(cfg: Config): Future[Connection] {.async.} =
  ## Opens one connection, honouring `connectTimeoutMs`.
  let (conn, ready) = open(cfg)
  try:
    if not (await finishedWithin(ready, cfg.connectTimeoutMs)) and not ready.finished:
      conn.abort()
      raise timeoutError("could not connect to " & cfg.endpoint & " within " &
        $cfg.connectTimeoutMs & " ms",
        "Check the host, port and firewall, or raise connect_timeout.", $cfg.kind)
    await ready
  except SqlError as e:
    conn.abort()
    if e.database.len == 0:
      e.database = $cfg.kind
      finalize(e)
    raise e
  except CatchableError as e:
    conn.abort()
    raise connectionError("cannot connect to " & cfg.endpoint & ": " & cleanMessage(e),
                          "", $cfg.kind)
  return conn

proc connect*(url: string): Future[Connection] =
  ## `await connect("postgres://user:pass@localhost/db")`
  try:
    result = connect(parseConfig(url))
  except SqlError as e:
    result = newFuture[Connection]("radiance.connect")
    result.fail(e)

type
  PoolOptions* = object
    maxSize*: int              ## most connections open at once
    acquireTimeoutMs*: int     ## how long to wait for a free connection, 0 = forever
    maxIdleMs*: int            ## close connections idle longer than this, 0 = never
    maxLifetimeMs*: int        ## replace connections older than this, 0 = never
    pingAfterIdleMs*: int      ## check a connection that sat idle this long, 0 = never

  PoolStats* = object
    open*, idle*, inUse*, waiting*: int

  Pool* = ref object of RootObj
    config*: Config
    options*: PoolOptions
    idle: Deque[Connection]
    size: int                  # open or opening
    waiters: Deque[Future[Connection]]
    closed: bool

const defaultPoolOptions* = PoolOptions(maxSize: 10, acquireTimeoutMs: 30_000,
  maxIdleMs: 600_000, maxLifetimeMs: 1_800_000, pingAfterIdleMs: 30_000)

proc newPool*(cfg: Config, options = defaultPoolOptions): Pool =
  ## Connections are opened on demand.
  if options.maxSize < 1: raise usageError("pool maxSize must be at least 1")
  Pool(config: cfg, options: options, idle: initDeque[Connection](),
       waiters: initDeque[Future[Connection]]())

proc newPool*(url: string, maxSize = 10): Pool =
  var options = defaultPoolOptions
  options.maxSize = maxSize
  newPool(parseConfig(url), options)

proc stats*(p: Pool): PoolStats =
  var waiting = 0
  for w in p.waiters:
    if not w.finished: inc waiting
  PoolStats(open: p.size, idle: p.idle.len, inUse: p.size - p.idle.len, waiting: waiting)

proc age(since: MonoTime): int = int((getMonoTime() - since).inMilliseconds)

proc expired(p: Pool, c: Connection): bool =
  not c.usable or
    (p.options.maxLifetimeMs > 0 and age(c.createdAt) > p.options.maxLifetimeMs) or
    (p.options.maxIdleMs > 0 and age(c.lastUsed) > p.options.maxIdleMs)

proc wakeOne(p: Pool, c: Connection): bool =
  ## Gives `c` (or, if nil, a free slot) to the longest waiting caller.
  while p.waiters.len > 0:
    let w = p.waiters.popFirst()
    if not w.finished:
      w.complete(c)
      return true
  false

proc drop(p: Pool, c: Connection) =
  dec p.size
  c.leased = false
  asyncCheck c.close()
  discard p.wakeOne(nil)

proc closedError(p: Pool): ref UsageError =
  result = usageError("the pool is closed")
  result.database = $p.config.kind
  finalize(result)

proc acquire*(p: Pool): Future[Connection] {.async.} =
  ## Borrows a connection. Give it back with `release`, or use `withConnection`.
  let started = getMonoTime()
  while true:
    if p.closed: raise p.closedError
    while p.idle.len > 0:
      let c = p.idle.popLast()
      if p.expired(c):
        p.drop(c)
        continue
      if p.options.pingAfterIdleMs > 0 and age(c.lastUsed) > p.options.pingAfterIdleMs:
        try: await c.ping()
        except CatchableError:
          p.drop(c)
          continue
      c.leased = true
      return c
    if p.size < p.options.maxSize:
      inc p.size
      var c: Connection
      try:
        c = await connect(p.config)
      except CatchableError as e:
        dec p.size
        discard p.wakeOne(nil)
        raise e
      if p.closed:
        p.drop(c)
        raise p.closedError
      c.leased = true
      c.owner = p
      return c
    let waiter = newFuture[Connection]("radiance.pool.acquire")
    p.waiters.addLast waiter
    var left = 0
    if p.options.acquireTimeoutMs > 0:
      left = max(1, p.options.acquireTimeoutMs - age(started))
    if not (await finishedWithin(waiter, left)) and not waiter.finished:
      waiter.complete(nil)
      raise timeoutError("no pooled connection became free within " &
        $p.options.acquireTimeoutMs & " ms (all " & $p.options.maxSize & " are in use)",
        "A connection may not be released, or the pool is too small. Do not acquire a " &
        "second connection while holding one inside a transaction.", $p.config.kind)
    let handed = waiter.read
    if handed != nil:
      handed.leased = true
      return handed

proc release*(p: Pool, c: Connection) {.async.} =
  ## Returns a borrowed connection. An open transaction is rolled back.
  if c.owner != RootRef(p) or not c.leased:
    raise usageError("release: this connection is not currently borrowed from this pool",
                     "Release each acquired connection exactly once.")
  c.leased = false
  if c.usable and c.busy:
    # Still running something: it cannot be handed to anyone else.
    p.drop(c)
    return
  if c.usable and (c.txDepth > 0 or c.inTransaction):
    c.txDepth = 1
    await c.rollbackTransaction(TxHandle(depth: 0))
  if p.closed or p.expired(c) and (not c.usable or
      p.options.maxLifetimeMs > 0 and age(c.createdAt) > p.options.maxLifetimeMs):
    p.drop(c)
    return
  c.transactionFailed = false
  c.lastUsed = getMonoTime()
  if not p.wakeOne(c):
    p.idle.addLast c

proc warmUp*(p: Pool, n = 1) {.async.} =
  ## Opens up to `n` connections now, so configuration mistakes surface early.
  var held: seq[Connection]
  try:
    for _ in 0 ..< min(n, p.options.maxSize): held.add await p.acquire()
  finally:
    for c in held: asyncCheck p.release(c)

proc close*(p: Pool) {.async.} =
  ## Closes idle connections now and borrowed ones when they are released.
  if p.closed: return
  p.closed = true
  while p.waiters.len > 0:
    let w = p.waiters.popFirst()
    if not w.finished: w.fail(p.closedError)
  while p.idle.len > 0:
    dec p.size
    await p.idle.popFirst().close()
