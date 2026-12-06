## The application object, the connection loop and the multi-process runner.

import std/[asyncdispatch, nativesockets, net, posix, strutils, sets, hashes, cpuinfo, json, oserrors]
import ./[conn, body, types, router, parser]

type
  Settings* = object
    maxHeaderSize*: int       ## bytes
    maxBodySize*: int         ## bytes
    maxConnections*: int      ## per worker
    keepAliveTimeout*: int    ## ms, idle time between requests
    headerTimeout*: int       ## ms, to receive a complete request head
    bodyTimeout*: int         ## ms, to receive a complete request body
    writeTimeout*: int        ## ms, without any progress while sending
    shutdownTimeout*: int     ## ms, grace period for in-flight requests
    exposeErrors*: bool       ## put exception messages in 500 responses (dev only)
    quiet*: bool              ## no start-up banner

  Hook* = proc (): Future[void] {.closure.}

  App* = ref object of Router
    settings*: Settings
    errorHandler: ErrorHandler
    startHooks, stopHooks: seq[Hook]

  Server* = ref object
    app: App
    routes: Compiled
    listener: AsyncFD
    conns: HashSet[Conn]
    port*: Port               ## actual port, useful with `Port(0)`
    stopping: bool
    accepting, paused: bool

proc hash(c: Conn): Hash = hash(cast[pointer](c))

proc defaultSettings*(): Settings =
  Settings(maxHeaderSize: 16 * 1024, maxBodySize: 1024 * 1024,
           maxConnections: 10_000, keepAliveTimeout: 30_000,
           headerTimeout: 10_000, bodyTimeout: 30_000, writeTimeout: 30_000,
           shutdownTimeout: 10_000)

proc newApp*(settings = defaultSettings()): App = App(settings: settings)

proc onError*(app: App, handler: ErrorHandler) =
  ## Replaces the default error response, including 404 and 405.
  app.errorHandler = handler

proc onStart*(app: App, hook: Hook) =
  ## Runs inside every worker before it accepts traffic. Open database pools
  ## here: connections must not be shared between worker processes.
  app.startHooks.add hook

proc onStop*(app: App, hook: Hook) = app.stopHooks.add hook

# ---------------------------------------------------------------- requests

proc logError(msg: string) =
  try: stderr.writeLine "[alchemist] " & msg
  except IOError: discard

proc statusOf(e: ref Exception): int =
  if e of HttpError: (ref HttpError)(e).status else: 500

proc defaultError(srv: Server, req: Request, res: Response, e: ref Exception) =
  let code = statusOf(e)
  var message = statusText(code)
  if e of HttpError:
    if e.msg.len > 0: message = e.errorMessage
  elif srv.app.settings.exposeErrors:
    message = e.msg
  res.status(code)
  res.contentType("application/json; charset=utf-8")
  res.send($(%*{"error": message}))

proc handleFailure(srv: Server, req: Request, res: Response,
                   e: ref Exception) {.async.} =
  if statusOf(e) >= 500 and not (e of IOError and res.disconnected):
    logError(req.meth & " " & req.path & " failed: " & $e.name & ": " &
             e.errorMessage)
  if res.sent:
    return
  if srv.app.errorHandler != nil:
    try:
      await srv.app.errorHandler(req, res, e)
    except Exception as inner:
      logError("error handler failed: " & inner.msg)
  if not res.sent:
    srv.defaultError(req, res, e)

# ---------------------------------------------------------------- connection

const
  HighWater = 64 * 1024     ## flush batched pipelined responses beyond this
  YieldEvery = 32           ## pipelined requests served before yielding
  UnreadBudget = 16 * 1024 * 1024  ## discarded after rejecting an upload

proc linger(c: Conn, budget = 1024 * 1024, ms = 1000) {.async.} =
  ## Lets the client read our last response before the socket goes away:
  ## closing with unread input would send a TCP reset instead.
  await c.flushAll()
  if c.broken: return
  discard shutdown(c.fd.SocketHandle, SHUT_WR)
  c.readDeadline = nowMs() + ms
  var discarded = 0
  while discarded < budget:
    c.consume(c.buffered)
    if not await c.more(): break
    discarded += c.buffered

proc reject(c: Conn, status: int, message: string) {.async.} =
  let res = newResponse(c, false, false, false)
  res.status(status)
  res.contentType("application/json; charset=utf-8")
  res.send($(%*{"error": message}))
  await c.linger()

proc serve(srv: Server, c: Conn) {.async.} =
  let cfg = srv.app.settings
  var served = 0
  try:
    block connection:
      while not c.broken:
        # ---- request head
        var scanned = 0
        var headEnd = -1
        c.idle = c.buffered == 0
        c.readDeadline = nowMs() +
          (if c.idle and served > 0: cfg.keepAliveTimeout else: cfg.headerTimeout)
        while true:
          while c.buffered >= 2 and c.inbuf[c.inpos] == '\r' and c.inbuf[c.inpos+1] == '\n':
            c.consume(2) # tolerate blank lines between requests
            scanned = 0
          headEnd = c.inbuf.find("\r\n\r\n", c.inpos + scanned)
          if headEnd >= 0 or c.buffered > cfg.maxHeaderSize: break
          scanned = max(0, c.buffered - 3)
          case c.tryRecv()
          of rrData:
            if c.idle:
              c.idle = false
              c.readDeadline = nowMs() + cfg.headerTimeout
          of rrClosed: break connection
          of rrWouldBlock:
            await c.flushAll()
            if srv.stopping and c.idle: break connection
            await c.waitReadable()
        if headEnd < 0 or headEnd - c.inpos > cfg.maxHeaderSize:
          await c.reject(431, "request header too large")
          break connection
        c.idle = false

        # ---- parse and read the body
        var head: Head
        var reader: BodyReader = nil
        var failure: ref HttpError = nil
        try:
          head = parseHead(c.inbuf[c.inpos ..< headEnd], cfg.maxBodySize)
          c.consume(headEnd + 4 - c.inpos)
          if head.chunked or head.contentLength > 0:
            reader = newBodyReader(c, head.contentLength, head.chunked,
              head.expectContinue, cfg.maxBodySize, cfg.bodyTimeout,
              cfg.bodyTimeout, cfg.maxHeaderSize)
            if head.multipart:
              head.req.stream = reader # read only if the application asks
            else:
              head.req.body = await reader.readAll()
              reader = nil
        except HttpError as e:
          failure = e
        if failure != nil:
          await c.reject(failure.status, failure.errorMessage)
          break connection
        c.readDeadline = 0

        # ---- run the application
        let req = head.req
        req.ip = c.ip
        let res = newResponse(c, req.meth == "HEAD", req.version == 10,
                              head.keepAlive and not srv.stopping)
        res.pendingBody = reader
        res.holdOutput = reader == nil and c.buffered > 0 and c.pending < HighWater
        var error: ref Exception = nil
        try:
          let fut = srv.routes.dispatch(req, res)
          if fut.finished:
            if fut.failed: error = fut.readError()
          else:
            # the handler is waiting (database, timer, ...): don't sit on output
            res.holdOutput = false
            discard c.flush()
            await fut
        except Exception as e:
          error = e
        if error != nil:
          await srv.handleFailure(req, res, error)
        if not res.sent:
          logError(req.meth & " " & req.path & ": handler finished without sending a response")
          res.status(500)
          res.text(statusText(500))
        if error != nil and res.isTruncated:
          # never terminate a stream that failed half way: the client must notice
          await c.flushAll()
          break connection
        res.complete()

        if reader != nil:
          if reader.busy:
            logError(req.meth & " " & req.path & ": body read was never awaited")
            await c.flushAll()
            break connection
          if res.keepAlive and not srv.stopping and reader.drainable:
            await c.flushAll()
            await reader.drain()
          elif not reader.done:
            # give a client that is still sending the chance to see the answer
            await c.linger(UnreadBudget, 5000)
            break connection

        if not res.keepAlive or srv.stopping:
          await c.linger()
          break connection
        if c.buffered == 0 or c.pending >= HighWater:
          await c.flushAll()
        inc served
        if c.buffered > 0 and served mod YieldEvery == 0:
          await sleepAsync(0) # a pipelining client must not starve the others
    # a client may half-close while batched responses are still queued
    await c.flushAll()
  except IOError, OSError, HttpError:
    discard # the client went away, or broke off an unread body
  except Exception as e:
    logError("connection failed: " & $e.name & ": " & e.msg)
  finally:
    srv.conns.excl c
    c.close()

# ---------------------------------------------------------------- listener

var
  SO_REUSEPORT {.importc, header: "<sys/socket.h>".}: cint
  SOCK_CLOEXEC_F {.importc: "SOCK_CLOEXEC", header: "<sys/socket.h>".}: cint
  SOCK_NONBLOCK_F {.importc: "SOCK_NONBLOCK", header: "<sys/socket.h>".}: cint

proc accept4(fd: SocketHandle, address: ptr SockAddr, len: ptr SockLen,
             flags: cint): SocketHandle {.importc, header: "<sys/socket.h>".}

proc bindListener(host: string, port: Port, reusePort: bool): (SocketHandle, Port) =
  let domain = if ':' in host: Domain.AF_INET6 else: Domain.AF_INET
  let fd = createNativeSocket(domain, SOCK_STREAM, IPPROTO_TCP)
  if fd == osInvalidSocket: raiseOSError(osLastError())
  try:
    fd.setSockOptInt(posix.SOL_SOCKET.int, posix.SO_REUSEADDR.int, 1)
    if reusePort: fd.setSockOptInt(posix.SOL_SOCKET.int, SO_REUSEPORT.int, 1)
    var info = getAddrInfo(host, port, domain)
    let rc = bindAddr(fd, info.ai_addr, info.ai_addrlen.SockLen)
    freeAddrInfo(info)
    if rc < 0: raiseOSError(osLastError(), "cannot bind " & host & ":" & $port.int)
    if nativesockets.listen(fd, 4096) < 0: raiseOSError(osLastError())
    fd.setBlocking(false)
    result = (fd, getLocalAddr(fd, domain)[1])
  except CatchableError:
    fd.close()
    raise

proc peerAddress(storage: var Sockaddr_storage, len: SockLen): string =
  try: getAddrString(cast[ptr SockAddr](addr storage))
  except CatchableError: ""

proc acceptPending(srv: Server, listener: AsyncFD): bool =
  if not srv.accepting: return true
  for _ in 0 ..< 256:
    var storage: Sockaddr_storage
    var size = sizeof(storage).SockLen
    let fd = accept4(listener.SocketHandle, cast[ptr SockAddr](addr storage),
                     addr size, SOCK_NONBLOCK_F or SOCK_CLOEXEC_F)
    if fd == osInvalidSocket:
      if errno == EINTR or errno == ECONNABORTED: continue
      if errno == EAGAIN or errno == EWOULDBLOCK: return false
      # out of descriptors or memory: back off instead of spinning
      logError("accept failed: " & osErrorMsg(osLastError()))
      srv.paused = true # the sweeper resumes accepting shortly
      return true
    if srv.conns.len >= srv.app.settings.maxConnections:
      fd.close()
      continue
    var one: cint = 1
    discard setsockopt(fd, posix.IPPROTO_TCP.cint, TCP_NODELAY.cint,
                       addr one, sizeof(one).SockLen)
    try:
      register(fd.AsyncFD)
    except CatchableError as e:
      # std/selectors refuses the very last descriptor below the rlimit
      logError("cannot watch a new connection: " & e.msg.strip)
      fd.close()
      srv.paused = true
      return true
    let c = newConn(fd.AsyncFD, peerAddress(storage, size),
                    srv.app.settings.writeTimeout)
    srv.conns.incl c
    asyncCheck srv.serve(c)
  return false

proc watchAccept(srv: Server) =
  addRead(srv.listener, proc (listener: AsyncFD): bool {.gcsafe.} =
    # Workers are processes and each runs one thread, so the module level
    # caches reached from here are never shared between threads.
    {.cast(gcsafe).}:
      return srv.acceptPending(listener))

proc sweep(srv: Server) {.async.} =
  ## One timer for all connections instead of one per request.
  while srv.accepting or srv.conns.len > 0:
    await sleepAsync(250)
    if srv.paused and srv.accepting:
      srv.paused = false
      srv.watchAccept()
    let now = nowMs()
    for c in srv.conns:
      if (c.readDeadline != 0 and now > c.readDeadline) or
         (c.writeDeadline != 0 and now > c.writeDeadline):
        c.abort()

proc start*(app: App, port = Port(3000), host = "0.0.0.0",
            reusePort = false): Future[Server] {.async.} =
  ## Starts serving on the current async dispatcher and returns immediately.
  ## Use `listen` instead unless you embed the server or write tests.
  discard posix.signal(SIGPIPE, SIG_IGN)
  let routes = app.compile()
  app.frozen = true
  for hook in app.startHooks: await hook()
  let (fd, actual) = bindListener(host, port, reusePort)
  register(fd.AsyncFD)
  let srv = Server(app: app, routes: routes, listener: fd.AsyncFD, port: actual,
                   accepting: true)
  srv.watchAccept()
  asyncCheck srv.sweep()
  return srv

proc connectionCount*(srv: Server): int = srv.conns.len

proc close*(srv: Server) {.async.} =
  ## Graceful shutdown: stop accepting, let in-flight requests finish.
  if srv.stopping: return
  srv.stopping = true
  srv.accepting = false
  closeSocket(srv.listener)
  for c in srv.conns:
    if c.idle and c.pending == 0: c.abort()
  let deadline = nowMs() + srv.app.settings.shutdownTimeout
  while srv.conns.len > 0 and nowMs() < deadline:
    await sleepAsync(20)
  for c in srv.conns: c.abort()
  for hook in srv.app.stopHooks: await hook()

# ---------------------------------------------------------------- processes

var stopSignal {.volatile.}: cint

proc onSignal(sig: cint) {.noconv.} = stopSignal = sig

proc trapSignals() =
  var action: Sigaction
  action.sa_handler = onSignal
  discard sigemptyset(action.sa_mask)
  action.sa_flags = 0
  discard sigaction(SIGINT, action)
  discard sigaction(SIGTERM, action)

proc runWorker(app: App, port: Port, host: string, reusePort: bool) =
  let srv = waitFor app.start(port, host, reusePort)
  while stopSignal == 0:
    poll(250)
  waitFor srv.close()

proc prctl(option: cint, arg: culong): cint {.importc, header: "<sys/prctl.h>", varargs.}
var PR_SET_PDEATHSIG {.importc, header: "<sys/prctl.h>".}: cint

proc spawnWorker(app: App, port: Port, host: string): Pid =
  stdout.flushFile()
  let master = getpid()
  result = fork()
  if result < 0: raiseOSError(osLastError(), "fork failed")
  if result == 0:
    discard prctl(PR_SET_PDEATHSIG, SIGTERM.culong)
    if getppid() != master: quit(0)
    var code = 0
    try:
      setGlobalDispatcher(newDispatcher()) # never share an epoll instance
      app.runWorker(port, host, reusePort = true)
    except Exception as e:
      logError("worker " & $getpid() & " crashed: " & e.msg)
      code = 1
    quit(code)

proc supervise(app: App, port: Port, host: string, workers: int) =
  var alive: HashSet[int]
  for _ in 1 .. workers: alive.incl app.spawnWorker(port, host).int
  var crashes = 0
  var windowStart = nowMs()
  while stopSignal == 0:
    var status: cint
    let pid = waitpid(Pid(-1), status, WNOHANG)
    if pid > 0:
      alive.excl pid.int
      if stopSignal != 0: break
      if nowMs() - windowStart > 10_000:
        windowStart = nowMs()
        crashes = 0
      inc crashes
      if crashes > workers * 3:
        logError("workers keep dying, giving up")
        for p in alive: discard posix.kill(Pid(p), SIGTERM)
        quit(1)
      logError("worker " & $pid & " exited, starting a new one")
      alive.incl app.spawnWorker(port, host).int
    else:
      discard posix.usleep(100_000)
  for p in alive: discard posix.kill(Pid(p), SIGTERM)
  let deadline = nowMs() + app.settings.shutdownTimeout + 2000
  while alive.len > 0 and nowMs() < deadline:
    var status: cint
    let pid = waitpid(Pid(-1), status, WNOHANG)
    if pid > 0: alive.excl pid.int
    else: discard posix.usleep(20_000)
  for p in alive: discard posix.kill(Pid(p), SIGKILL)

proc listen*(app: App, port = 3000, host = "0.0.0.0", workers = 1,
             callback: proc () = nil) =
  ## Blocks until SIGINT/SIGTERM. `workers = 0` means one process per CPU core,
  ## each with its own event loop, sharing the port through SO_REUSEPORT.
  let count = if workers <= 0: countProcessors() else: workers
  stopSignal = 0
  trapSignals()
  # fail fast, in the parent, on a bad route table or a port that is taken
  discard app.compile()
  let (probe, actual) = bindListener(host, Port(port), false)
  probe.close()
  if not app.settings.quiet:
    echo "Alchemist listening on http://", host, ":", actual.int,
         " (", count, (if count == 1: " worker)" else: " workers)")
  if callback != nil: callback()
  if count == 1: app.runWorker(actual, host, reusePort = false)
  else: app.supervise(actual, host, count)
