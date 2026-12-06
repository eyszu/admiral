## Built-in middleware: logger, CORS and static files.

import std/[asyncdispatch, os, strutils, sequtils, times, uri]
import ./[types, conn]

proc logger*(): Middleware =
  ## `GET /users 200 12b 3ms`
  result = proc (req: Request, res: Response, next: Next): Future[void] {.async.} =
    let began = nowMs()
    var failed = 0
    try:
      await next()
    except HttpError as e:
      failed = e.status
      raise
    except Exception:
      failed = 500
      raise
    finally:
      let code = if failed != 0 and not res.sent: failed else: res.statusCode
      var line = req.meth & " "
      for ch in req.url: line.add(if ch < ' ' or ch == '\x7f': '?' else: ch)
      # a failed request is answered after this runs, so its size isn't known yet
      let size = if res.sent: $res.bytesSent & "b" else: "-"
      echo line, " ", code, " ", size, " ", nowMs() - began, "ms"

proc cors*(origin = "*", methods = "GET,HEAD,PUT,PATCH,POST,DELETE",
           allowedHeaders = "", credentials = false, maxAge = 600): Middleware =
  if credentials and origin == "*":
    raise newException(ValueError, "CORS credentials require an explicit origin")
  result = proc (req: Request, res: Response, next: Next): Future[void] {.async.} =
    res.set("Access-Control-Allow-Origin", origin)
    if origin != "*": res.append("Vary", "Origin")
    if credentials: res.set("Access-Control-Allow-Credentials", "true")
    if req.meth == "OPTIONS" and "access-control-request-method" in req.headers:
      res.set("Access-Control-Allow-Methods", methods)
      let wanted =
        if allowedHeaders.len > 0: allowedHeaders
        else: req.headers["access-control-request-headers"]
      if wanted.len > 0: res.set("Access-Control-Allow-Headers", wanted)
      res.set("Access-Control-Max-Age", $maxAge)
      res.status(204).finish()
    else:
      await next()

proc safeSegment(s: string, dotfiles: bool): bool =
  if s in [".", ".."]: return false
  if s.contains({'/', '\\', '\0'}): return false
  dotfiles or s[0] != '.'

proc serveStatic*(root: string, index = "index.html", maxAge = 0,
                  dotfiles = false): Middleware =
  ## Serves files below `root`. Mount it with `app.use("/static", ...)`.
  ## Requests that match no file fall through to the next handler.
  if not dirExists(root):
    raise newException(ValueError, "static directory not found: " & root)
  let base = expandFilename(root)
  result = proc (req: Request, res: Response, next: Next): Future[void] {.async.} =
    if req.meth != "GET" and req.meth != "HEAD":
      await next()
      return
    let parts = req.segments[req.mountDepth .. ^1]
    var path = base
    for s in parts:
      if not safeSegment(s, dotfiles):
        await next()
        return
      path = path / s
    var isDir = dirExists(path)
    if isDir: path = path / index
    if not fileExists(path):
      await next()
      return
    # symlinks must not lead outside of the root
    let real = expandFilename(path)
    if not real.startsWith(base & DirSep):
      await next()
      return
    if isDir and not req.path.endsWith("/"):
      # rebuilt from the segments, so it can't turn into an off-site redirect
      res.redirect("/" & req.segments.mapIt(encodeUrl(it, usePlus = false)).join("/") & "/", 301)
      return
    let info = getFileInfo(real)
    let etag = "W/\"" & $info.size & "-" & $info.lastWriteTime.toUnix & "-" &
               $info.lastWriteTime.nanosecond & "\""
    res.set("ETag", etag)
    res.set("Last-Modified", httpDate(info.lastWriteTime))
    res.set("Cache-Control", "public, max-age=" & $maxAge)
    res.set("X-Content-Type-Options", "nosniff")
    if req.headers["if-none-match"] == etag:
      res.status(304).finish()
    else:
      await res.sendFile(real)
