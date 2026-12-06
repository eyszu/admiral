## Non-blocking socket with an input buffer, TLS, and DNS that never stalls the
## event loop.

import std/[asyncdispatch, asyncnet, net, nativesockets, os, strutils, tables,
            openssl, atomics]
import errors, config, timers

{.push cdecl, dynlib: DLLSSLName, importc.}
proc SSL_set1_host(ssl: SslPtr, name: cstring): cint
proc SSL_get0_param(ssl: SslPtr): pointer
{.pop.}
proc X509_VERIFY_PARAM_set1_ip_asc(param: pointer, ip: cstring): cint
  {.cdecl, dynlib: DLLUtilName, importc.}

type
  Transport* = ref object
    sock: AsyncSocket
    buf: string
    pos: int
    pending: Future[void]
    waiter: Future[bool]     # whoever is waiting for `pending` with a deadline
    closed*: bool
    tls*: bool
    isUnix*: bool
    address*: string       ## resolved IP address that was connected to
    db: string
    endpoint: string

# --- DNS --------------------------------------------------------------------

type
  Resolve = object
    host: array[256, char]
    port: int
    addresses: array[8, array[64, char]]
    count: int
    error: array[200, char]
    done: Atomic[bool]
    thread: Thread[ptr Resolve]

proc store(dst: var openArray[char], s: string) =
  let n = min(s.len, dst.len - 1)
  for i in 0 ..< n: dst[i] = s[i]
  dst[n] = '\0'

proc load(src: openArray[char]): string =
  for c in src:
    if c == '\0': break
    result.add c

proc resolveThread(r: ptr Resolve) {.thread.} =
  try:
    var info = getAddrInfo(load(r.host), Port(r.port), AF_UNSPEC)
    var it = info
    while it != nil and r.count < r.addresses.len:
      try:
        let s = getAddrString(it.ai_addr)
        var seen = false
        for i in 0 ..< r.count:
          if load(r.addresses[i]) == s: seen = true
        if not seen:
          store(r.addresses[r.count], s)
          inc r.count
      except CatchableError: discard
      it = it.ai_next
    freeAddrInfo(info)
  except CatchableError as e:
    store(r.error, e.msg)
  r.done.store(true)

proc resolve*(host: string, port: int): Future[seq[string]] {.async.} =
  if isIpAddress(host): return @[host]
  if host.len == 0 or host.len > 255:
    raise connectionError("invalid host name \"" & host & "\"")
  let r = createShared(Resolve)
  store(r.host, host)
  r.port = port
  createThread(r.thread, resolveThread, r)
  var delay = 1
  while not r.done.load:
    await sleepAsync(delay)
    delay = min(delay * 2, 20)
  joinThread(r.thread)
  var found: seq[string]
  for i in 0 ..< r.count: found.add load(r.addresses[i])
  let err = load(r.error)
  deallocShared(r)
  if found.len == 0:
    raise connectionError("cannot resolve host \"" & host & "\"" &
      (if err.len > 0: ": " & err.splitLines[0] else: ""),
      "Check the spelling of the host name and your DNS settings.")
  return found

# --- connecting -------------------------------------------------------------

proc cleanMessage*(e: ref Exception): string =
  ## First meaningful line of a stdlib exception, without async traceback noise.
  if e of OSError and (ref OSError)(e).errorCode != 0:
    return osErrorMsg(OSErrorCode((ref OSError)(e).errorCode)).strip
  result = e.msg
  let cut = result.find("\nAsync traceback:")
  if cut >= 0: result.setLen(cut)
  result = result.strip

proc newTransport*(cfg: Config): Transport =
  Transport(db: $cfg.kind, endpoint: cfg.endpoint)

proc tune(s: AsyncSocket) =
  try:
    s.setSockOpt(OptNoDelay, true, level = cint(IPPROTO_TCP))
    s.setSockOpt(OptKeepAlive, true)
  except OSError: discard

proc open*(t: Transport, cfg: Config, address = "") {.async.} =
  ## Connects the socket. `address` pins a previously resolved IP address.
  if cfg.unixSocket.len > 0:
    when defined(windows):
      raise connectionError("unix sockets are not available on Windows")
    else:
      t.isUnix = true
      let s = newAsyncSocket(Domain.AF_UNIX, SockType.SOCK_STREAM,
                             Protocol.IPPROTO_IP, buffered = false)
      t.sock = s
      try:
        await s.connectUnix(cfg.endpoint)
      except OSError as e:
        raise connectionError("cannot connect to unix socket " & cfg.endpoint &
          ": " & cleanMessage(e),
          "Is the server running, and is the socket path right?", t.db)
      return
  let addresses =
    if address.len > 0: @[address]
    else: await resolve(cfg.host, cfg.port)
  var lastError = ""
  for ip in addresses:
    if t.closed: break
    var s: AsyncSocket
    try:
      s = newAsyncSocket(if ':' in ip: Domain.AF_INET6 else: Domain.AF_INET,
                         buffered = false)
      t.sock = s
      await s.connect(ip, Port(cfg.port))
      tune(s)
      t.address = ip
      return
    except OSError as e:
      lastError = cleanMessage(e)
      if s != nil and not t.closed:
        try: s.close()
        except CatchableError: discard
  var hint = "Is the server running and listening on that address? Check host, port and firewall."
  if "refused" in lastError.toLowerAscii:
    hint = "Nothing is accepting connections there. Check that the server is running and the port is right."
  raise connectionError("cannot connect to " & t.endpoint & ": " & lastError, hint, t.db)

var contexts {.threadvar.}: Table[string, SslContext]

proc tlsContext(cfg: Config): SslContext =
  let verify = cfg.sslMode in {sslVerifyCa, sslVerifyFull} or
               (cfg.sslMode == sslRequire and cfg.sslRootCert.len > 0)
  let key = $verify & "\0" & cfg.sslRootCert & "\0" & cfg.sslCert & "\0" & cfg.sslKey
  if key in contexts: return contexts[key]
  for (opt, path) in [("sslrootcert", cfg.sslRootCert), ("sslcert", cfg.sslCert),
                      ("sslkey", cfg.sslKey)]:
    if path.len > 0 and not fileExists(path):
      raise connectionError(opt & " file not found: " & path)
  try:
    result = newContext(
      verifyMode = (if verify: CVerifyPeer else: CVerifyNone),
      caFile = (if verify: cfg.sslRootCert else: ""),
      certFile = cfg.sslCert, keyFile = cfg.sslKey)
  except CatchableError as e:
    raise connectionError("cannot set up TLS: " & cleanMessage(e),
                          "Check the certificate and key files (PEM format).")
  contexts[key] = result

proc buffered*(t: Transport): int = t.buf.len - t.pos

proc startTls*(t: Transport, cfg: Config) =
  ## Switches to TLS. The handshake runs on the next send.
  if t.buffered > 0:
    raise connectionError("unexpected data before the TLS handshake",
      "Something between you and the server may be tampering with the connection.", t.db)
  let ctx = tlsContext(cfg)
  try:
    let full = cfg.sslMode == sslVerifyFull
    ctx.wrapConnectedSocket(t.sock, handshakeAsClient,
                            (if cfg.sslMode == sslVerifyCa: "" else: cfg.host))
    let ssl = t.sock.sslHandle
    if cfg.sslMode == sslVerifyCa and not isIpAddress(cfg.host):
      let sni = cfg.host
      discard SSL_set_tlsext_host_name(ssl, cstring(sni))
    if full:
      # Let OpenSSL itself check the name too, for older Nim releases.
      let host = cfg.host
      let name = cstring(host)
      let ok =
        if isIpAddress(cfg.host):
          X509_VERIFY_PARAM_set1_ip_asc(SSL_get0_param(ssl), name)
        else: SSL_set1_host(ssl, name)
      if ok != 1: raise connectionError("cannot set the expected TLS host name")
  except SqlError: raise
  except CatchableError as e:
    raise connectionError("cannot start TLS: " & cleanMessage(e), "", t.db)
  t.tls = true

# --- I/O --------------------------------------------------------------------

proc ioError(t: Transport, e: ref Exception, doing: string): ref ConnectionError =
  let m = cleanMessage(e)
  let low = m.toLowerAscii
  if "disconnected" in low or "broken pipe" in low or "reset by peer" in low or
     "unexpected eof" in low or "shutdown" in low:
    result = connectionError("the connection to " & t.endpoint & " was lost while " &
      doing & ": " & m.splitLines[^1],
      "The server may have restarted, killed the session or timed it out. " &
      "Check the server log.", t.db)
  elif e of SslError:
    var hint = "Check sslmode and the certificates."
    if "certificate" in m.toLowerAscii:
      hint = "The server certificate was rejected. Point sslrootcert at the CA that " &
             "signed it, make sure the host name matches, or lower sslmode."
    result = connectionError("TLS failed with " & t.endpoint & ": " &
                             m.splitLines[^1], hint, t.db)
  else:
    result = connectionError("connection to " & t.endpoint & " failed while " &
                             doing & ": " & m, "", t.db)

proc lost(t: Transport): ref ConnectionError =
  if t.closed:
    connectionError("the connection was closed while a statement was running", "", t.db)
  else:
    connectionError("the server at " & t.endpoint & " closed the connection",
      "The server may have restarted, killed the session or timed it out. " &
      "Check the server log.", t.db)

proc readSome(t: Transport) {.async.} =
  const chunk = 16 * 1024
  if t.closed: raise t.lost
  var tmp = newString(chunk)
  var n = 0
  try:
    n = await t.sock.recvInto(addr tmp[0], chunk, flags = {})
  except CatchableError as e:
    if t.closed: raise t.lost
    raise t.ioError(e, "reading")
  if n <= 0 or t.closed: raise t.lost
  if t.pos > 0 and (t.pos == t.buf.len or t.pos > 256 * 1024):
    t.buf = t.buf[t.pos .. ^1]
    t.pos = 0
  tmp.setLen(n)
  t.buf.add tmp

proc fill*(t: Transport): Future[void] =
  ## Reads more data. A read that is already in flight is shared, so a caller
  ## may stop waiting for it without losing bytes.
  if t.pending == nil or t.pending.finished:
    t.pending = readSome(t)
    t.pending.addCallback(proc () {.gcsafe.} =
      if t.waiter != nil and not t.waiter.finished: t.waiter.complete(true))
  t.pending

proc fillWithin*(t: Transport, ms: int): Future[bool] =
  ## Like `fill`, but gives up after `ms` milliseconds (false) and leaves the
  ## read running. Safe to call in a polling loop. One waiter at a time.
  let reading = t.fill()
  let done = newFuture[bool]("radiance.fillWithin")
  if reading.finished:
    done.complete(true)
  else:
    t.waiter = done
    done.expireAfter(ms)
  done

proc check*(t: Transport) =
  ## Raises the error of the last finished read, if it failed.
  if t.pending != nil and t.pending.finished and t.pending.failed:
    raise t.pending.readError

proc take*(t: Transport, n: int): string =
  ## Consumes `n` buffered bytes. Call only when `buffered >= n`.
  result = t.buf[t.pos ..< t.pos + n]
  t.pos += n

proc peek*(t: Transport, i: int): byte = byte(t.buf[t.pos + i])

proc send*(t: Transport, data: string) {.async.} =
  if t.closed: raise t.lost
  try:
    await t.sock.send(data, flags = {})
  except CatchableError as e:
    if t.closed: raise t.lost
    raise t.ioError(e, "sending")

proc close*(t: Transport) =
  if t == nil or t.closed: return
  t.closed = true
  if t.sock != nil:
    try: t.sock.close()
    except CatchableError: discard
    except Defect: discard
