## Strict HTTP/1.x request head parser. Anything ambiguous is rejected, which
## is what keeps request smuggling out when a proxy sits in front.

import std/[strutils, uri]
import ./types

type
  Head* = object
    req*: Request
    contentLength*: int   ## -1 when absent
    chunked*: bool
    keepAlive*: bool
    expectContinue*: bool
    multipart*: bool      ## body is left on the socket for the application

const
  TokenChars = {'!', '#', '$', '%', '&', '\'', '*', '+', '-', '.', '^', '_', '`',
                '|', '~', '0'..'9', 'a'..'z', 'A'..'Z'}
  MaxHeaders = 100

proc bad(status = 400, msg = "malformed request") =
  raise newHttpError(status, msg)

proc isToken(s: string): bool =
  s.len > 0 and s.allCharsInSet(TokenChars)

proc hasToken(value, token: string): bool =
  for part in value.split(','):
    if cmpIgnoreCase(part.strip, token) == 0: return true

proc parseTarget(req: Request, target: string) =
  for ch in target:
    if ch <= ' ' or ch == '\x7f' or ch == '#': bad()
  var t = target
  if t[0] != '/':
    if t == "*" and req.meth == "OPTIONS":
      req.url = t
      req.path = t
      return
    let scheme = t.find("://")        # absolute-form
    if scheme < 0: bad()
    let slash = t.find('/', scheme + 3)
    t = if slash < 0: "/" else: t[slash .. ^1]
  req.url = t
  let q = t.find('?')
  if q < 0: req.path = t
  else:
    req.path = t[0 ..< q]
    req.queryString = t[q+1 .. ^1]
  for s in req.path.split('/'):
    if s.len == 0: continue
    if '%' in s: req.segments.add decodeUrl(s, decodePlus = false)
    else: req.segments.add s

proc parseHead*(head: string, maxBody: int): Head =
  ## `head` is everything up to, not including, the blank line.
  result.contentLength = -1
  let req = Request()
  result.req = req
  let lines = head.split("\r\n")
  for line in lines:
    for ch in line:
      if ch in {'\r', '\n', '\0'}: bad()

  let first = lines[0].split(' ')
  if first.len != 3 or not isToken(first[0]) or first[1].len == 0: bad()
  req.meth = first[0]
  case first[2]
  of "HTTP/1.1": req.version = 11
  of "HTTP/1.0": req.version = 10
  else:
    if first[2].startsWith("HTTP/"): bad(505, "unsupported HTTP version")
    bad()
  req.parseTarget(first[1])

  if lines.len - 1 > MaxHeaders: bad(431, "too many headers")
  var hosts, encodings = 0
  var connection = ""
  for i in 1 ..< lines.len:
    let line = lines[i]
    let colon = line.find(':')
    if colon <= 0: bad()
    let name = line[0 ..< colon]
    if not isToken(name): bad() # also rejects "Name :" and folded lines
    let value = line.substr(colon + 1).strip(chars = {' ', '\t'})
    req.headers.add(name, value)
    case name.toLowerAscii
    of "host": inc hosts
    of "content-length":
      if value.len == 0 or not value.allCharsInSet(Digits): bad()
      if value.len > 15: bad(413, "body too large")
      let n = parseInt(value)
      if result.contentLength >= 0 and result.contentLength != n: bad()
      result.contentLength = n
    of "transfer-encoding":
      inc encodings
      if cmpIgnoreCase(value, "chunked") != 0: bad(501, "unsupported transfer encoding")
      result.chunked = true
    of "connection":
      if connection.len > 0: connection.add ','
      connection.add value
    of "expect":
      if cmpIgnoreCase(value, "100-continue") != 0: bad(417, "unknown expectation")
      result.expectContinue = req.version == 11
    else: discard

  if hosts > 1 or (hosts == 0 and req.version == 11): bad(400, "bad Host header")
  if encodings > 1: bad()
  if result.chunked and (result.contentLength >= 0 or req.version == 10): bad()
  result.multipart = isMultipart(req.headers["content-type"])
  # multipart bodies are limited by whoever reads them
  if not result.multipart and result.contentLength > maxBody:
    bad(413, "body too large")
  result.keepAlive =
    if req.version == 11: not hasToken(connection, "close")
    else: hasToken(connection, "keep-alive")
