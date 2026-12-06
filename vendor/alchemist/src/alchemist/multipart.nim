## `multipart/form-data` (RFC 7578): a streaming parser and the upload
## middleware. File parts go straight to temporary files, so memory use does not
## grow with the size of an upload.

import std/[asyncdispatch, strutils, os, oserrors, posix]
import ./[types, body]

type
  MultipartLimits* = object
    maxFileSize*: int         ## bytes, per file
    maxFiles*: int
    maxFields*: int           ## non-file parts
    maxFieldSize*: int        ## bytes, per field
    maxTotalSize*: int        ## bytes, the whole request body
    inMemory*: bool           ## keep files in memory instead of temp files
    tmpDir*: string           ## "" = the system temp directory

  State = enum stPreamble, stDelimiter, stHeaders, stBody, stEpilogue

  MultipartParser* = ref object
    limits: MultipartLimits
    delimiter: string         ## CRLF "--" boundary
    buf: string
    state: State
    parts, fileCount, fieldCount: int
    # the part being read
    isFile: bool
    name, value: string
    file: UploadedFile
    fd: cint
    fields*: Params
    files*: seq[UploadedFile]

const MaxPartHeader = 8 * 1024

proc defaultLimits*(): MultipartLimits =
  MultipartLimits(maxFileSize: 10 * 1024 * 1024, maxFiles: 10, maxFields: 100,
                  maxFieldSize: 64 * 1024, maxTotalSize: 50 * 1024 * 1024)

proc bad(msg: string) = raise newHttpError(400, "bad multipart body: " & msg)
proc tooBig(msg: string) = raise newHttpError(413, msg)

# ---------------------------------------------------------------- header values

proc parseHeaderValue*(s: string): (string, Params) =
  ## `form-data; name="a"; filename="b.txt"` -> type and parameters.
  var i = s.find(';')
  if i < 0: return (s.strip.toLowerAscii, Params())
  result[0] = s[0 ..< i].strip.toLowerAscii
  while i < s.len:
    while i < s.len and s[i] in {';', ' ', '\t'}: inc i
    let start = i
    while i < s.len and s[i] notin {'=', ';'}: inc i
    let key = s[start ..< i].strip.toLowerAscii
    if i >= s.len or s[i] == ';': continue
    inc i # '='
    var value = ""
    if i < s.len and s[i] == '"':
      inc i
      var closed = false
      while i < s.len:
        # `\"` is an escaped quote, unless that quote clearly ends the value
        # (browsers send backslashes in file names as they are)
        if s[i] == '\\' and i + 2 < s.len and s[i+1] in {'"', '\\'} and
           not (s[i+1] == '"' and s[i+2] == ';'):
          value.add s[i+1]
          i += 2
        elif s[i] == '"':
          closed = true
          inc i
          break
        else:
          value.add s[i]
          inc i
      if not closed: bad("unterminated quoted value")
      while i < s.len and s[i] != ';': inc i
    else:
      let valueStart = i
      while i < s.len and s[i] != ';': inc i
      value = s[valueStart ..< i].strip
    if key.len > 0:
      if key in result[1]: bad("repeated parameter " & key)
      result[1].add(key, value)

proc boundaryOf*(contentType: string): string =
  result = parseHeaderValue(contentType)[1]["boundary"]
  if result.len == 0 or result.len > 70: bad("missing or invalid boundary")
  for ch in result:
    if ch < ' ' or ch >= '\x7f': bad("missing or invalid boundary")

proc safeFilename*(name: string): string =
  ## The last path component without control characters or leading dots.
  let cut = max(name.rfind('/'), name.rfind('\\'))
  for ch in name.substr(cut + 1):
    if ch >= ' ' and ch != '\x7f' and ch notin {':', '*', '?', '"', '<', '>', '|'}:
      result.add ch
  result = result.strip(trailing = false, chars = {'.', ' '}).strip(leading = false)
  if result.len > 200:
    var ext = splitFile(result).ext
    if ext.len > 20: ext = ""
    var keep = 200 - ext.len
    while keep > 0 and (ord(result[keep]) and 0xC0) == 0x80: dec keep # UTF-8
    result = result[0 ..< keep] & ext
  if result.len == 0: result = "upload"

# ---------------------------------------------------------------- parser

proc newMultipartParser*(boundary: string,
                         limits = defaultLimits()): MultipartParser =
  # the leading CRLF lets the very first boundary match like all the others
  MultipartParser(limits: limits, delimiter: "\r\n--" & boundary, buf: "\r\n",
                  fd: -1)

proc openTemp(p: MultipartParser) =
  let dir = if p.limits.tmpDir.len > 0: p.limits.tmpDir else: getTempDir()
  var path = dir / "alchemist-upload-XXXXXX"
  p.fd = mkstemp(path.cstring) # unique name, mode 0600
  if p.fd < 0: raiseOSError(osLastError(), "cannot create a temporary file in " & dir)
  p.file.path = path

proc closeTemp(p: MultipartParser) =
  if p.fd >= 0:
    let rc = posix.close(p.fd)
    p.fd = -1
    if rc != 0: raiseOSError(osLastError(), "cannot write upload")

proc startPart(p: MultipartParser, head: string) =
  var disposition, contentType = ""
  for line in head.split("\r\n"):
    let colon = line.find(':')
    if colon <= 0: bad("malformed part header")
    let value = line.substr(colon + 1).strip
    case line[0 ..< colon].toLowerAscii
    of "content-disposition":
      if disposition.len > 0: bad("repeated Content-Disposition")
      disposition = value
    of "content-type": contentType = value
    else: discard
  let (kind, params) = parseHeaderValue(disposition)
  if kind != "form-data" or "name" notin params: bad("part without a name")
  inc p.parts
  if p.parts > p.limits.maxFiles + p.limits.maxFields: tooBig("too many parts")
  p.name = params["name"]
  p.isFile = "filename" in params
  if p.isFile:
    # the escapes browsers apply to names (WHATWG form encoding)
    let original = params["filename"].multiReplace(
      ("%22", "\""), ("%0D", "\r"), ("%0A", "\n"))
    p.file = UploadedFile(field: p.name, originalName: original,
      filename: safeFilename(original),
      contentType: (if contentType.len > 0: contentType
                    else: "application/octet-stream"))
  else:
    inc p.fieldCount
    if p.fieldCount > p.limits.maxFields: tooBig("too many fields")
    p.value = ""

proc countFile(p: MultipartParser) =
  inc p.fileCount
  if p.fileCount > p.limits.maxFiles: tooBig("too many files")

proc writePart(p: MultipartParser, n: int) =
  ## Hands the first `n` buffered bytes to the current part.
  if n <= 0: return
  if not p.isFile:
    if p.value.len + n > p.limits.maxFieldSize: tooBig("field too large: " & p.name)
    p.value.add p.buf.substr(0, n - 1)
    return
  if p.file.size == 0: p.countFile()
  if p.file.size + n > p.limits.maxFileSize:
    tooBig("file too large: " & p.file.field)
  p.file.size += n
  if p.limits.inMemory:
    p.file.data.add p.buf.substr(0, n - 1)
  else:
    if p.fd < 0: p.openTemp()
    var done = 0
    while done < n:
      let w = posix.write(p.fd, addr p.buf[done], n - done)
      if w >= 0: done += w
      elif errno != EINTR: raiseOSError(osLastError(), "cannot write upload")

proc endPart(p: MultipartParser) =
  if not p.isFile:
    p.fields.add(p.name, p.value)
    p.value = ""
    return
  # a file input left empty arrives as filename="" with no content: skip it
  if p.file.size > 0 or p.file.originalName.len > 0:
    if p.file.size == 0:
      p.countFile()
      if not p.limits.inMemory: p.openTemp()
    p.closeTemp()
    p.files.add p.file
  p.file = nil

proc drop(p: MultipartParser, n: int) =
  if n >= p.buf.len: p.buf.setLen(0)
  elif n > 0: p.buf = p.buf.substr(n)

proc feed*(p: MultipartParser, data: string) =
  ## Consumes the next piece of the body, split anywhere.
  if p.state == stEpilogue: return
  p.buf.add data
  while true:
    case p.state
    of stPreamble, stBody:
      let at = p.buf.find(p.delimiter)
      # without a match, hold back what could be the start of the delimiter
      let ready = if at >= 0: at else: p.buf.len - (p.delimiter.len - 1)
      if p.state == stBody: p.writePart(ready)
      if at < 0:
        p.drop(ready)
        return
      if p.state == stBody: p.endPart()
      p.drop(at + p.delimiter.len)
      p.state = stDelimiter
    of stDelimiter:
      if p.buf.len < 2: return
      if p.buf.startsWith("--"):
        p.state = stEpilogue
        p.buf = ""
        return
      let eol = p.buf.find("\r\n")
      if eol < 0:
        if p.buf.len > 128: bad("garbage after boundary")
        return
      for i in 0 ..< eol:
        if p.buf[i] notin {' ', '\t'}: bad("garbage after boundary")
      p.drop(eol + 2)
      p.state = stHeaders
    of stHeaders:
      let at = p.buf.find("\r\n\r\n")
      if at > MaxPartHeader or (at < 0 and p.buf.len > MaxPartHeader):
        bad("part header too large")
      if at < 0: return
      p.startPart(p.buf.substr(0, at - 1))
      p.drop(at + 4)
      p.state = stBody
    of stEpilogue:
      return

proc finish*(p: MultipartParser) =
  ## Call after the last piece: the closing boundary must have been seen.
  if p.state != stEpilogue: bad("truncated")

proc cleanup*(p: MultipartParser) =
  ## Removes every temporary file that was not moved elsewhere with `saveTo`.
  if p.fd >= 0:
    discard posix.close(p.fd)
    p.fd = -1
  if p.file != nil: p.file.discardTemp()
  for f in p.files: f.discardTemp()

# ---------------------------------------------------------------- middleware

proc multipart*(maxFileSize = 10 * 1024 * 1024, maxFiles = 10, maxFields = 100,
                maxFieldSize = 64 * 1024, maxTotalSize = 50 * 1024 * 1024,
                inMemory = false, tmpDir = "", timeout = 300_000): Middleware =
  ## Parses `multipart/form-data` requests (Express: multer). Afterwards the
  ## fields are in `req.form` and the files in `req.files` / `req.file(name)`.
  ## Temporary files are deleted once the rest of the chain has finished, so
  ## keep the ones you want with `saveTo`. Other requests pass straight through.
  ## `timeout` (ms) bounds the whole upload.
  let limits = MultipartLimits(maxFileSize: maxFileSize, maxFiles: maxFiles,
    maxFields: maxFields, maxFieldSize: maxFieldSize, maxTotalSize: maxTotalSize,
    inMemory: inMemory, tmpDir: tmpDir)
  result = proc (req: Request, res: Response, next: Next): Future[void] {.async.} =
    if req.multipartParsed or not isMultipart(req.get("content-type")):
      await next()
      return
    let parser = newMultipartParser(boundaryOf(req.get("content-type")), limits)
    try:
      req.limitBody(limits.maxTotalSize, timeout)
      while true:
        let piece = await req.readChunk()
        if piece.len == 0: break
        parser.feed(piece)
      parser.finish()
      req.setUpload(parser.fields, parser.files)
      await next()
    finally:
      parser.cleanup()
