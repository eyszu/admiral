## Request, Response and friends.

import std/[asyncdispatch, json, strutils, uri, os, times, mimetypes]
import ./[conn, body]

export body.HttpError, body.newHttpError

type
  Params* = object
    ## Ordered key/value list. `p["missing"]` returns "".
    data: seq[(string, string)]

  Headers* = object
    ## Like `Params` but with case-insensitive names.
    data: seq[(string, string)]

  UploadedFile* = ref object
    ## One file of a `multipart/form-data` request.
    field*: string            ## form field name
    filename*: string         ## client's file name, made safe to use in a path
    originalName*: string     ## exactly what the client sent: untrusted
    contentType*: string      ## claimed by the client: untrusted
    size*: int
    path*: string             ## temporary file, "" when kept in memory
    data*: string             ## content when kept in memory
    saved: bool               ## `path` is now the caller's file

  Request* = ref object
    meth*: string             ## "GET", "POST", ...
    url*: string              ## raw request target
    path*: string             ## raw path without the query string
    segments*: seq[string]    ## percent-decoded path segments
    mountDepth*: int          ## segments eaten by the current `use` prefix
    queryString*: string
    version*: int             ## 10 or 11
    headers*: Headers
    params*: Params           ## `:name` route parameters
    body*: string             ## empty for multipart until `readBody` is called
    stream*: BodyReader       ## body that has not been read off the socket yet
    replayed: bool
    files*: seq[UploadedFile] ## filled by the `multipart` middleware
    fields: Params
    multipartParsed*: bool
    ip*: string
    locals*: Params           ## pass data from middleware to handlers
    context*: RootRef         ## pass typed data from middleware to handlers
    queryCache: Params
    queryParsed: bool

  Response* = ref object
    statusCode*: int
    headers: seq[(string, string)]
    conn: Conn
    pendingBody*: BodyReader  ## set by the server for unread request bodies
    isHead, http10: bool
    keepAlive*: bool
    sent*: bool               ## the response (or its headers) has been queued
    streaming: bool
    finished: bool
    holdOutput*: bool         ## more pipelined requests are waiting: batch writes
    bytesSent*: int           ## body bytes

  Next* = proc (): Future[void] {.closure.}
  Handler* = proc (req: Request, res: Response): Future[void] {.closure.}
  SyncHandler* = proc (req: Request, res: Response) {.closure.}
  Middleware* = proc (req: Request, res: Response, next: Next): Future[void] {.closure.}
  ErrorHandler* = proc (req: Request, res: Response,
                        err: ref Exception): Future[void] {.closure.}

# ---------------------------------------------------------------- Params

proc add*(p: var Params, key, value: string) = p.data.add (key, value)

proc getOrDefault*(p: Params, key: string, default = ""): string =
  for (k, v) in p.data:
    if k == key: return v
  default

proc `[]`*(p: Params, key: string): string = p.getOrDefault(key)

proc hasKey*(p: Params, key: string): bool =
  for (k, _) in p.data:
    if k == key: return true

proc contains*(p: Params, key: string): bool = p.hasKey(key)
proc len*(p: Params): int = p.data.len

proc `[]=`*(p: var Params, key, value: string) =
  for item in p.data.mitems:
    if item[0] == key:
      item[1] = value
      return
  p.data.add (key, value)

proc getAll*(p: Params, key: string): seq[string] =
  for (k, v) in p.data:
    if k == key: result.add v

iterator pairs*(p: Params): (string, string) =
  for item in p.data: yield item

# ---------------------------------------------------------------- Headers

proc add*(h: var Headers, name, value: string) =
  h.data.add (name.toLowerAscii, value)

proc getOrDefault*(h: Headers, name: string, default = ""): string =
  for (k, v) in h.data:
    if cmpIgnoreCase(k, name) == 0: return v
  default

proc `[]`*(h: Headers, name: string): string = h.getOrDefault(name)

proc hasKey*(h: Headers, name: string): bool =
  for (k, _) in h.data:
    if cmpIgnoreCase(k, name) == 0: return true

proc contains*(h: Headers, name: string): bool = h.hasKey(name)

proc getAll*(h: Headers, name: string): seq[string] =
  for (k, v) in h.data:
    if cmpIgnoreCase(k, name) == 0: result.add v

iterator pairs*(h: Headers): (string, string) =
  for item in h.data: yield item

# ---------------------------------------------------------------- errors

proc errorMessage*(e: ref Exception): string =
  ## `e.msg` without the traceback that `asyncdispatch` appends to it.
  e.msg.split("\nAsync traceback:")[0]

proc statusText*(code: int): string =
  case code
  of 100: "Continue"
  of 200: "OK"
  of 201: "Created"
  of 202: "Accepted"
  of 204: "No Content"
  of 206: "Partial Content"
  of 301: "Moved Permanently"
  of 302: "Found"
  of 303: "See Other"
  of 304: "Not Modified"
  of 307: "Temporary Redirect"
  of 308: "Permanent Redirect"
  of 400: "Bad Request"
  of 401: "Unauthorized"
  of 403: "Forbidden"
  of 404: "Not Found"
  of 405: "Method Not Allowed"
  of 408: "Request Timeout"
  of 409: "Conflict"
  of 413: "Content Too Large"
  of 415: "Unsupported Media Type"
  of 417: "Expectation Failed"
  of 422: "Unprocessable Content"
  of 429: "Too Many Requests"
  of 431: "Request Header Fields Too Large"
  of 500: "Internal Server Error"
  of 501: "Not Implemented"
  of 502: "Bad Gateway"
  of 503: "Service Unavailable"
  of 504: "Gateway Timeout"
  of 505: "HTTP Version Not Supported"
  else: "Status"

# ---------------------------------------------------------------- Request

proc parseUrlEncoded*(s: string): Params =
  var count = 0
  for part in s.split('&'):
    if part.len == 0: continue
    inc count
    if count > 1000: raise newHttpError(400, "too many parameters")
    let eq = part.find('=')
    if eq < 0: result.add(decodeUrl(part), "")
    else: result.add(decodeUrl(part[0 ..< eq]), decodeUrl(part[eq+1 .. ^1]))

proc query*(req: Request): Params =
  if not req.queryParsed:
    req.queryCache = parseUrlEncoded(req.queryString)
    req.queryParsed = true
  req.queryCache

proc get*(req: Request, header: string): string = req.headers[header]

proc paramInt*(req: Request, name: string): int =
  ## Route parameter as an integer, answering 400 when it is not one.
  try: parseInt(req.params[name])
  except ValueError: raise newHttpError(400, "parameter '" & name & "' must be an integer")

proc json*(req: Request): JsonNode =
  ## Parses the body as JSON, answering 400 when it is invalid.
  try: parseJson(req.body)
  except CatchableError: raise newHttpError(400, "invalid JSON body")

proc form*(req: Request): Params =
  ## The fields of a urlencoded body, or of a multipart one once the
  ## `multipart` middleware has parsed it.
  if req.multipartParsed: req.fields
  else: parseUrlEncoded(req.body)

# ---------------------------------------------------------------- bodies

proc isMultipart*(contentType: string): bool =
  let semi = contentType.find(';')
  let kind = if semi < 0: contentType else: contentType[0 ..< semi]
  cmpIgnoreCase(kind.strip, "multipart/form-data") == 0

proc limitBody*(req: Request, bytes, timeoutMs: int) =
  ## Size and time allowed for a body that is still on the socket.
  if req.stream != nil: req.stream.setLimits(bytes, timeoutMs)
  elif req.body.len > bytes: raise newHttpError(413, "body too large")

proc readChunk*(req: Request): Future[string] {.async.} =
  ## The next piece of the body, "" at the end.
  if req.stream != nil:
    return await req.stream.read()
  if req.replayed: return ""
  req.replayed = true
  return req.body

proc readBody*(req: Request): Future[string] {.async.} =
  ## The whole body. Only needed for `multipart/form-data` requests that you
  ## want raw: every other body is already in `req.body`.
  if req.stream != nil and not req.stream.done:
    req.body = await req.stream.readAll()
  return req.body

# ---------------------------------------------------------------- uploads

proc setUpload*(req: Request, fields: Params, files: seq[UploadedFile]) =
  ## Used by the `multipart` middleware.
  req.fields = fields
  req.files = files
  req.multipartParsed = true

proc file*(req: Request, field: string): UploadedFile =
  ## The first file uploaded under `field`, or nil.
  for f in req.files:
    if f.field == field: return f

proc filesFor*(req: Request, field: string): seq[UploadedFile] =
  for f in req.files:
    if f.field == field: result.add f

proc read*(f: UploadedFile): string =
  ## Loads the whole file into memory.
  if f.path.len > 0: readFile(f.path) else: f.data

proc saveTo*(f: UploadedFile, destination: string) =
  ## Keeps the upload as `destination`, replacing a file that is there. Build
  ## the path from `f.filename`, never from `f.originalName`. Moving across
  ## filesystems copies, which blocks the worker for large files.
  if f.path.len == 0:
    writeFile(destination, f.data)
  elif f.saved:
    copyFile(f.path, destination)
  else:
    moveFile(f.path, destination)
    f.path = destination
    f.saved = true
    setFilePermissions(destination,
      {fpUserRead, fpUserWrite, fpGroupRead, fpOthersRead})

proc discardTemp*(f: UploadedFile) =
  if f.path.len > 0 and not f.saved:
    discard tryRemoveFile(f.path)
    f.path = ""

proc cookies*(req: Request): Params =
  for header in req.headers.getAll("cookie"):
    for part in header.split(';'):
      let eq = part.find('=')
      if eq > 0:
        result.add(part[0 ..< eq].strip, part[eq+1 .. ^1].strip.strip(chars = {'"'}))

# ---------------------------------------------------------------- Response

var
  dateSecond = 0'i64
  dateValue = ""

proc httpDate*(t: Time): string =
  t.utc.format("ddd, dd MMM yyyy HH:mm:ss 'GMT'")

proc currentDate(): string =
  let t = getTime()
  if t.toUnix != dateSecond:
    dateSecond = t.toUnix
    dateValue = httpDate(t)
  dateValue

proc newResponse*(conn: Conn, isHead, http10, keepAlive: bool): Response =
  Response(statusCode: 200, conn: conn, isHead: isHead, http10: http10,
           keepAlive: keepAlive)

proc checkHeader(name, value: string) =
  if name.len == 0: raise newException(ValueError, "empty header name")
  for ch in name:
    if ch <= ' ' or ch == ':' or ch >= '\x7f':
      raise newException(ValueError, "invalid character in header name")
  for ch in value:
    if ch in {'\r', '\n', '\0'}:
      raise newException(ValueError, "invalid character in header value")

proc disconnected*(res: Response): bool =
  ## True once the client has gone away. Handy to stop long running streams.
  res.conn.broken or res.conn.closed

proc ensureUnsent(res: Response) =
  if res.sent: raise newException(ValueError, "response already sent")

proc status*(res: Response, code: int): Response {.discardable.} =
  res.ensureUnsent()
  if code < 100 or code > 999: raise newException(ValueError, "invalid status code")
  res.statusCode = code
  res

proc append*(res: Response, name, value: string): Response {.discardable.} =
  ## Adds a header, keeping existing ones with the same name.
  res.ensureUnsent()
  checkHeader(name, value)
  res.headers.add (name, value)
  res

proc set*(res: Response, name, value: string): Response {.discardable.} =
  ## Sets a header, replacing existing ones with the same name.
  res.ensureUnsent()
  checkHeader(name, value)
  var i = 0
  while i < res.headers.len:
    if cmpIgnoreCase(res.headers[i][0], name) == 0: res.headers.delete(i)
    else: inc i
  res.headers.add (name, value)
  res

proc getHeader*(res: Response, name: string): string =
  for (k, v) in res.headers:
    if cmpIgnoreCase(k, name) == 0: return v

proc contentType*(res: Response, value: string): Response {.discardable.} =
  res.set("Content-Type", value)

proc defaultType(res: Response, value: string) =
  if res.getHeader("Content-Type").len == 0:
    res.headers.add ("Content-Type", value)

proc hasNoBody(code: int): bool = code < 200 or code == 204 or code == 304

proc serializeHead(res: Response, contentLength: int, chunked: bool): string =
  if res.pendingBody != nil:
    res.pendingBody.answered = true
    # too much left unread to skip: this connection ends with this response
    if not res.pendingBody.drainable: res.keepAlive = false
  result = newStringOfCap(256)
  result.add "HTTP/1.1 "
  result.addInt res.statusCode
  result.add ' '
  result.add statusText(res.statusCode)
  result.add "\r\nDate: "
  result.add currentDate()
  result.add "\r\n"
  for (k, v) in res.headers:
    if cmpIgnoreCase(k, "content-length") == 0 or
       cmpIgnoreCase(k, "transfer-encoding") == 0: continue
    if cmpIgnoreCase(k, "connection") == 0:
      if cmpIgnoreCase(v, "close") == 0: res.keepAlive = false
      continue
    result.add k
    result.add ": "
    result.add v
    result.add "\r\n"
  if chunked:
    result.add "Transfer-Encoding: chunked\r\n"
  elif contentLength >= 0 and not hasNoBody(res.statusCode):
    result.add "Content-Length: "
    result.addInt contentLength
    result.add "\r\n"
  if not res.keepAlive:
    result.add "Connection: close\r\n"
  elif res.http10:
    result.add "Connection: keep-alive\r\n"
  result.add "\r\n"

proc push(res: Response) =
  if not res.holdOutput: discard res.conn.flush()

proc send*(res: Response, body: string) =
  ## Sends a complete response. Defaults to `text/html` like Express.
  res.ensureUnsent()
  if body.len > 0: res.defaultType("text/html; charset=utf-8")
  var output = res.serializeHead(body.len, false)
  if not res.isHead and not hasNoBody(res.statusCode):
    output.add body
    res.bytesSent = body.len
  res.sent = true
  res.finished = true
  res.conn.queue(output)
  res.push()

proc json*(res: Response, node: JsonNode) =
  res.defaultType("application/json; charset=utf-8")
  res.send($node)

proc json*[T: not JsonNode](res: Response, value: T) =
  ## Serializes any object, seq, table, ... through `std/json`.
  res.json(%value)

proc send*(res: Response, node: JsonNode) = res.json(node)

proc text*(res: Response, body: string) =
  res.defaultType("text/plain; charset=utf-8")
  res.send(body)

proc html*(res: Response, body: string) =
  res.defaultType("text/html; charset=utf-8")
  res.send(body)

proc sendStatus*(res: Response, code: int) =
  res.status(code)
  res.text(statusText(code))

proc finish*(res: Response) =
  ## Sends the response with an empty body (Express `res.end()`).
  res.send("")

proc redirect*(res: Response, location: string, code = 302) =
  res.status(code)
  res.set("Location", location)
  res.send("")

proc cookie*(res: Response, name, value: string, path = "/", domain = "",
             maxAge = -1, httpOnly = true, secure = false,
             sameSite = "Lax"): Response {.discardable.} =
  ## Sets a cookie. `value` is written verbatim, so encode it if needed.
  for s in [name, value, path, domain, sameSite]:
    if ';' in s: raise newException(ValueError, "';' is not allowed in cookie fields")
  var c = name & "=" & value
  if path.len > 0: c.add "; Path=" & path
  if domain.len > 0: c.add "; Domain=" & domain
  if maxAge >= 0: c.add "; Max-Age=" & $maxAge
  if httpOnly: c.add "; HttpOnly"
  if secure: c.add "; Secure"
  if sameSite.len > 0: c.add "; SameSite=" & sameSite
  res.append("Set-Cookie", c)

proc clearCookie*(res: Response, name: string, path = "/"): Response {.discardable.} =
  res.cookie(name, "", path = path, maxAge = 0)

# ---------------------------------------------------------------- streaming

proc drained(res: Response): Future[void] {.async.} =
  let f = res.conn.flush()
  if f != nil: await f
  if res.conn.broken or res.conn.closed:
    raise newException(IOError, "client disconnected")

proc beginStream(res: Response, length = -1) =
  res.ensureUnsent()
  let chunked = length < 0 and not res.http10
  if length < 0 and res.http10: res.keepAlive = false
  res.defaultType("application/octet-stream")
  let head = res.serializeHead(length, chunked)
  res.streaming = chunked
  res.sent = true
  res.holdOutput = false
  res.conn.queue(head)

proc write*(res: Response, chunk: string): Future[void] =
  ## Streams a piece of the body (chunked encoding). Always `await` it: the
  ## future completes once the client has taken the data (backpressure), and
  ## fails with `IOError` if the client went away.
  if res.finished: raise newException(ValueError, "response already finished")
  if not res.sent: res.beginStream()
  if chunk.len > 0 and not res.isHead and not hasNoBody(res.statusCode):
    if res.streaming:
      res.conn.queue(toHex(chunk.len).strip(trailing = false, chars = {'0'}) & "\r\n")
      res.conn.queue(chunk)
      res.conn.queue("\r\n")
    else:
      res.conn.queue(chunk)
    res.bytesSent += chunk.len
  res.drained()

proc isTruncated*(res: Response): bool =
  ## A stream that was started but not terminated yet.
  res.sent and not res.finished

proc complete*(res: Response) =
  ## Used by the server: terminates a streamed response.
  if res.sent and not res.finished:
    res.finished = true
    if res.streaming and not res.isHead and not hasNoBody(res.statusCode):
      res.conn.queue("0\r\n\r\n")

# ---------------------------------------------------------------- files

let mimeDb = newMimetypes()
const
  SmallFile = 256 * 1024
  FileChunk = 64 * 1024

proc sendFile*(res: Response, path: string) {.async.} =
  ## Sends a file. The path is trusted: never build it from user input without
  ## validating it (use the `serveStatic` middleware for public directories).
  ## Note that disk reads are synchronous; large files are read in 64 KiB steps.
  res.ensureUnsent()
  if not fileExists(path): raise newHttpError(404, "file not found")
  var ext = splitFile(path).ext.toLowerAscii
  if ext.len > 0: ext = ext[1 .. ^1]
  var kind = mimeDb.getMimetype(ext, "application/octet-stream")
  if kind.startsWith("text/") or kind in ["application/javascript", "application/json"]:
    kind.add "; charset=utf-8"
  res.defaultType(kind)
  let size = getFileSize(path).int
  if size <= SmallFile:
    res.send(readFile(path))
    return
  var f = open(path, fmRead)
  try:
    res.beginStream(size)
    if res.isHead or hasNoBody(res.statusCode):
      res.finished = true
      await res.drained()
      return
    var remaining = size
    var buf = newString(FileChunk)
    while remaining > 0:
      buf.setLen(min(FileChunk, remaining))
      let n = f.readBuffer(addr buf[0], buf.len)
      if n <= 0:
        res.conn.abort() # file shrank: the framing can't be honoured any more
        raise newException(IOError, "file truncated while sending")
      buf.setLen(n)
      res.conn.queue(buf)
      remaining -= n
      res.bytesSent += n
      await res.drained()
    res.finished = true
  finally:
    f.close()
