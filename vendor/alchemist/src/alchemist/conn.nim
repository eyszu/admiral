## Low level non-blocking connection I/O on top of `std/asyncdispatch`
## (epoll on Linux). Anything else on the same dispatcher, such as an async
## database driver, is multiplexed by the very same event loop.

import std/[asyncdispatch, posix, monotimes]

type
  Conn* = ref object
    fd*: AsyncFD
    ip*: string
    inbuf*: string        ## received, not yet consumed bytes start at `inpos`
    inpos*: int
    outbuf: string        ## queued, not yet sent bytes start at `outpos`
    outpos: int
    flushing: Future[void]
    waiter: Future[void]
    watching: bool        ## is our read callback registered with epoll?
    closed*: bool
    broken*: bool         ## the peer is gone or a send failed
    idle*: bool           ## waiting for the first byte of the next request
    readDeadline*: int64  ## ms, 0 = none
    writeDeadline*: int64
    writeTimeout*: int

const
  RecvChunk = 16 * 1024
  MaxIdleBuffer = 64 * 1024

var scratch: array[RecvChunk, char]

proc nowMs*(): int64 {.inline.} =
  (getMonoTime().ticks) div 1_000_000

proc newConn*(fd: AsyncFD, ip: string, writeTimeout: int): Conn =
  Conn(fd: fd, ip: ip, writeTimeout: writeTimeout)

proc buffered*(c: Conn): int {.inline.} = c.inbuf.len - c.inpos

proc consume*(c: Conn, n: int) =
  c.inpos += n
  if c.inpos >= c.inbuf.len:
    if c.inbuf.len > MaxIdleBuffer: c.inbuf = ""
    else: c.inbuf.setLen(0)
    c.inpos = 0
  elif c.inpos > MaxIdleBuffer:
    c.inbuf = c.inbuf.substr(c.inpos)
    c.inpos = 0

type RecvResult* = enum rrData, rrWouldBlock, rrClosed

proc tryRecv*(c: Conn): RecvResult =
  ## One non-blocking recv, appended to the input buffer.
  if c.closed or c.broken: return rrClosed
  while true:
    let n = recv(c.fd.SocketHandle, addr scratch[0], RecvChunk, 0.cint)
    if n > 0:
      let old = c.inbuf.len
      c.inbuf.setLen(old + n)
      copyMem(addr c.inbuf[old], addr scratch[0], n)
      return rrData
    if n == 0: return rrClosed
    if errno == EINTR: continue
    if errno == EAGAIN or errno == EWOULDBLOCK: return rrWouldBlock
    return rrClosed

proc waitReadable*(c: Conn): Future[void] =
  ## The read callback stays registered between keep-alive requests, so a busy
  ## connection costs no extra `epoll_ctl` calls. It removes itself as soon as
  ## it fires while nobody is waiting (e.g. while a handler awaits a database).
  let fut = newFuture[void]("alchemist.waitReadable")
  c.waiter = fut
  if not c.watching:
    c.watching = true
    addRead(c.fd, proc (fd: AsyncFD): bool =
      if c.closed or c.waiter.isNil:
        c.watching = false
        return true
      let w = c.waiter
      c.waiter = nil
      w.complete()
      return false)
  return fut

proc waitWritable(c: Conn): Future[void] =
  let fut = newFuture[void]("alchemist.waitWritable")
  addWrite(c.fd, proc (fd: AsyncFD): bool =
    fut.complete()
    true)
  return fut

proc pending*(c: Conn): int {.inline.} = c.outbuf.len - c.outpos

proc queue*(c: Conn, data: string) {.inline.} =
  if not c.broken and not c.closed: c.outbuf.add data

proc pump(c: Conn): bool =
  ## Sends as much as the kernel accepts. True when nothing is left to do.
  while c.pending > 0:
    if c.closed or c.broken: break
    let n = send(c.fd.SocketHandle, addr c.outbuf[c.outpos], c.pending, MSG_NOSIGNAL)
    if n >= 0:
      c.outpos += n
      if c.writeDeadline != 0: c.writeDeadline = nowMs() + c.writeTimeout
    elif errno == EINTR: continue
    elif errno == EAGAIN or errno == EWOULDBLOCK:
      if c.outpos > MaxIdleBuffer and c.outpos > c.outbuf.len div 2:
        c.outbuf = c.outbuf.substr(c.outpos)
        c.outpos = 0
      return false
    else:
      c.broken = true
  if c.outbuf.len > MaxIdleBuffer: c.outbuf = ""
  else: c.outbuf.setLen(0)
  c.outpos = 0
  c.writeDeadline = 0
  true

proc drain(c: Conn) {.async.} =
  c.writeDeadline = nowMs() + c.writeTimeout
  while not c.pump():
    await c.waitWritable()

proc flush*(c: Conn): Future[void] =
  ## Starts (or joins) the single writer of this connection. Returns nil when
  ## everything was written synchronously, which is the common case.
  if c.flushing != nil:
    if not c.flushing.finished: return c.flushing
    c.flushing = nil
  if c.pump(): return nil
  c.flushing = c.drain()
  return c.flushing

proc abort*(c: Conn) =
  ## Wakes up whoever waits on this socket; the owning coroutine then closes it.
  if not c.closed:
    c.broken = true
    discard shutdown(c.fd.SocketHandle, SHUT_RDWR)

proc close*(c: Conn) =
  if not c.closed:
    c.closed = true
    try: closeSocket(c.fd)
    except CatchableError: discard
