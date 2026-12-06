## Incremental request body reader (Content-Length and chunked), shared by the
## buffered and the streaming (upload) paths so there is one framing parser.

import std/[asyncdispatch, strutils]
import ./conn

type
  HttpError* = object of CatchableError
    ## Raise it anywhere in a handler to answer with that status.
    status*: int

  BodyReader* = ref object
    conn: Conn
    chunked: bool
    left: int                 ## bytes left in the body, or in the current chunk
    received: int
    limit: int                ## most body bytes accepted
    expectContinue: bool      ## "100 Continue" is still owed
    idleTimeout: int          ## ms without any data
    totalTimeout: int         ## ms for the whole body
    deadline: int64           ## 0 until the first read
    needCrlf: bool            ## a chunk's data was read, not its terminator
    overhead, maxOverhead: int
    burst: int                ## bytes taken since we last yielded
    done*: bool
    busy*: bool
    answered*: bool           ## the response is already on its way

const
  MaxPiece = 64 * 1024
  YieldAfter = 256 * 1024
  Drainable = 64 * 1024       ## unread bodies up to this size keep keep-alive
  ContinueLine = "HTTP/1.1 100 Continue\r\n\r\n"

proc newHttpError*(status: int, msg = ""): ref HttpError =
  result = newException(HttpError, msg)
  result.status = status

proc flushAll*(c: Conn) {.async.} =
  let f = c.flush()
  if f != nil: await f

proc more*(c: Conn): Future[bool] {.async.} =
  ## Reads at least one more byte. False on EOF, error or timeout.
  while true:
    case c.tryRecv()
    of rrData: return true
    of rrClosed: return false
    of rrWouldBlock:
      await c.flushAll()
      await c.waitReadable()

proc take(c: Conn, n: int): string =
  result = newString(n)
  if n > 0:
    copyMem(addr result[0], addr c.inbuf[c.inpos], n)
    c.consume(n)

proc newBodyReader*(c: Conn, contentLength: int, chunked, expectContinue: bool,
                    limit, idleTimeout, totalTimeout, maxOverhead: int): BodyReader =
  BodyReader(conn: c, chunked: chunked,
             left: (if chunked: 0 else: max(contentLength, 0)),
             done: not chunked and contentLength <= 0,
             expectContinue: expectContinue, limit: limit,
             idleTimeout: idleTimeout, totalTimeout: totalTimeout,
             maxOverhead: maxOverhead)

proc setLimits*(r: BodyReader, limit, totalTimeout: int) =
  ## Changes the size and time allowed. Call it before the first read.
  r.limit = limit
  r.totalTimeout = totalTimeout

proc drainable*(r: BodyReader): bool =
  ## True when what is left unread is cheap to skip.
  r.done or (not r.chunked and not r.expectContinue and r.left <= Drainable)

proc incomplete(): ref HttpError = newHttpError(400, "incomplete request body")

proc wait(r: BodyReader) {.async.} =
  ## Blocks until more bytes arrived.
  let c = r.conn
  while true:
    case c.tryRecv()
    of rrData: return
    of rrClosed: raise incomplete()
    of rrWouldBlock:
      await c.flushAll()
      c.readDeadline = min(r.deadline, nowMs() + r.idleTimeout)
      await c.waitReadable()
      r.burst = 0

proc readLine(r: BodyReader, limit: int): Future[string] {.async.} =
  ## A CRLF terminated line, without the CRLF.
  let c = r.conn
  var scanned = 0
  while true:
    let at = c.inbuf.find("\r\n", c.inpos + scanned)
    if at >= 0:
      if at - c.inpos > limit: raise newHttpError(400, "line too long")
      result = c.inbuf[c.inpos ..< at]
      c.consume(at + 2 - c.inpos)
      return
    if c.buffered > limit: raise newHttpError(400, "line too long")
    scanned = max(0, c.buffered - 1)
    await r.wait()

proc nextChunk(r: BodyReader) {.async.} =
  ## Reads chunk framing up to the data of the next chunk, or to the end.
  let c = r.conn
  if r.needCrlf:
    while c.buffered < 2: await r.wait()
    if c.inbuf[c.inpos] != '\r' or c.inbuf[c.inpos + 1] != '\n':
      raise newHttpError(400, "bad chunk terminator")
    c.consume(2)
    r.needCrlf = false
  let line = await r.readLine(1024)
  let semi = line.find(';')
  let digits = if semi < 0: line else: line[0 ..< semi]
  if digits.len == 0 or not digits.allCharsInSet(HexDigits):
    raise newHttpError(400, "bad chunk size")
  var zeros = 0 # leading zeros are legal and don't make the number any bigger
  while zeros < digits.len - 1 and digits[zeros] == '0': inc zeros
  if digits.len - zeros > 12: raise newHttpError(413, "body too large")
  let size = fromHex[int](digits)
  if size == 0:
    var trailers = 0
    while true:
      let trailer = await r.readLine(r.maxOverhead)
      if trailer.len == 0: break
      trailers += trailer.len + 2
      if trailers > r.maxOverhead: raise newHttpError(431, "trailers too large")
    r.done = true
    return
  if size > r.limit - r.received: raise newHttpError(413, "body too large")
  # bound the framing bytes too, so tiny chunks with huge extensions don't pay off
  r.overhead += max(0, line.len - 16)
  if r.overhead > r.maxOverhead: raise newHttpError(400, "chunk extensions too large")
  r.left = size

proc readPiece(r: BodyReader): Future[string] {.async.} =
  let c = r.conn
  if not r.chunked and r.left > r.limit - r.received:
    raise newHttpError(413, "body too large") # before asking the client for it
  if r.deadline == 0: r.deadline = nowMs() + r.totalTimeout
  if r.expectContinue:
    r.expectContinue = false
    if not r.answered and c.buffered == 0:
      c.queue(ContinueLine)
      await c.flushAll()
  if nowMs() > r.deadline: raise newHttpError(408, "request body timeout")
  if r.chunked and r.left == 0:
    await r.nextChunk()
    if r.done: return ""
  if c.buffered == 0: await r.wait()
  let n = min(min(c.buffered, r.left), MaxPiece)
  result = c.take(n)
  r.left -= n
  r.received += n
  if r.left == 0:
    if r.chunked: r.needCrlf = true
    else: r.done = true
  r.burst += n
  if r.burst >= YieldAfter:
    r.burst = 0
    await sleepAsync(0) # a fast uploader must not starve the other requests

proc read*(r: BodyReader): Future[string] {.async.} =
  ## The next piece of the body, or "" once it has all been read.
  if r.done: return ""
  if r.busy: raise newException(ValueError, "the request body is already being read")
  r.busy = true
  try:
    result = await r.readPiece()
  finally:
    r.busy = false
    r.conn.readDeadline = 0 # no clock while the application works on a piece

proc readAll*(r: BodyReader): Future[string] {.async.} =
  var body = ""
  while not r.done:
    let piece = await r.read()
    if body.len == 0: body = piece
    else: body.add piece
  return body

proc drain*(r: BodyReader) {.async.} =
  ## Skips whatever the application did not read.
  r.limit = high(int)
  r.deadline = 0
  while not r.done:
    discard await r.read()
