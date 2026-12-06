## PostgreSQL driver: frontend/backend protocol 3.0.

import std/[asyncdispatch, base64, deques, options, strutils, tables, monotimes, times]
import errors, values, result, config, sqltext, transport, driver, wire, crypto,
       timers

type
  Notification* = object
    channel*: string
    payload*: string
    senderPid*: int

  PgConnection* = ref object of Connection
    t: Transport
    secretKey: uint32
    parameters*: Table[string, string]  ## server settings reported at startup
    notifications: Deque[Notification]

const
  protocol3 = 196608
  sslRequestCode = 80877103
  cancelRequestCode = 80877102
  maxMessage = 1 shl 30

# --- messages ---------------------------------------------------------------

proc message(kind: char, body: string): string =
  result = $kind
  result.addBe(uint64(body.len + 4), 4)
  result.add body

proc untyped_message(body: string): string =
  result.addBe(uint64(body.len + 4), 4)
  result.add body

proc hasMessage(c: PgConnection): bool =
  if c.t.buffered < 5: return false
  var n = 0
  for i in 1 .. 4: n = (n shl 8) or int(c.t.peek(i))
  if n < 4 or n > maxMessage: raise protocolError("bad message length")
  c.t.buffered >= n + 1

proc popMessage(c: PgConnection): tuple[kind: char, body: string] =
  var head = reader(c.t.take(5))
  result.kind = char(head.u8)
  let n = int(head.be(4))
  result.body = c.t.take(n - 4)

proc errorFields(body: string): Table[char, string] =
  var r = reader(body)
  while r.left > 0:
    let code = char(r.u8)
    if code == '\0': break
    result[code] = r.cstr

const staticHints = {
  "25P02": "An earlier statement in this transaction failed. Roll back before running more.",
  "42883": "Check the function name and argument types. Parameters may need a cast, e.g. ?::int.",
  "42P18": "PostgreSQL cannot infer a parameter's type here. Add a cast, e.g. ?::text.",
  "42P08": "The same parameter is used as two different types. Add explicit casts.",
  "42501": "The database user lacks a privilege. GRANT it, or connect as another user.",
  "53300": "The server is out of connection slots. Use a smaller Pool maxSize or raise max_connections.",
  "40001": "Concurrent transactions conflicted. Retry the whole transaction.",
  "40P01": "Two transactions deadlocked. Retry the whole transaction.",
  "55P03": "Another transaction holds the lock. Retry, or raise lock_timeout."
}.toTable

proc pgError(body: string): tuple[err: ref SqlError, fatal: bool] =
  let f = errorFields(body)
  template get(k: char): string = f.getOrDefault(k)
  let state = get('C')
  let severity = if 'V' in f: get('V') else: get('S')
  var e: ref SqlError
  if state.startsWith("28"):
    e = (ref AuthError)(kind: ekAuth)
    e.hint = "Check the user name and password, and the server's pg_hba.conf."
  elif state.startsWith("23"):
    let v = case state
      of "23505": vUnique
      of "23503": vForeignKey
      of "23502": vNotNull
      of "23514": vCheck
      of "23P01": vExclusion
      else: vOther
    e = (ref IntegrityError)(kind: ekIntegrity, violation: v)
  elif state == "57014":
    e = (ref SqlTimeoutError)(kind: ekTimeout)
  elif severity in ["FATAL", "PANIC"] and
       (state.startsWith("08") or state.startsWith("57P") or state in ["3D000", "53300"]):
    e = (ref ConnectionError)(kind: ekConnection)
  else:
    e = (ref QueryError)(kind: ekQuery)
  e.database = $dkPostgres
  e.sqlState = state
  e.serverMessage = get('M')
  e.summary = get('M')
  e.detail = get('D')
  if 'H' in f: e.hint = get('H')
  elif state == "3D000": e.hint = "Create the database first, or fix the name in the connection string."
  elif state == "42601" and "multiple commands" in e.serverMessage:
    e.hint = "Use script() to run several statements at once."
  elif state in staticHints: e.hint = staticHints[state]
  e.table = get('t')
  e.column = get('c')
  e.constraint = get('n')
  e.retryable = state in ["40001", "40P01"]
  if 'W' in f and state.startsWith("P0"):
    e.detail.add (if e.detail.len > 0: "\n" else: "") & get('W')
  try: e.position = parseInt(get('P'))
  except ValueError: discard
  finalize(e)
  (e, severity in ["FATAL", "PANIC"])

proc handleAsync(c: PgConnection, kind: char, body: string): bool =
  ## Consumes messages the server may send at any time.
  case kind
  of 'N': true
  of 'S':
    var r = reader(body)
    let name = r.cstr
    c.parameters[name] = r.cstr
    true
  of 'A':
    var r = reader(body)
    let pid = r.i32be
    let channel = r.cstr
    c.notifications.addLast Notification(channel: channel, payload: r.cstr, senderPid: pid)
    if c.notifications.len > 10_000: discard c.notifications.popFirst()
    true
  else: false

proc nextMessage(c: PgConnection): Future[tuple[kind: char, body: string]] {.async.} =
  while true:
    while not c.hasMessage:
      await c.t.fill()
    let m = c.popMessage()
    if not c.handleAsync(m.kind, m.body):
      return m

proc die(c: PgConnection) =
  c.broken = true
  c.t.close()

# --- values -----------------------------------------------------------------

proc typeName(oid: int): string =
  case oid
  of 16: "bool"
  of 17: "bytea"
  of 20: "int8"
  of 21: "int2"
  of 23: "int4"
  of 25: "text"
  of 26: "oid"
  of 114: "json"
  of 700: "float4"
  of 701: "float8"
  of 1042: "bpchar"
  of 1043: "varchar"
  of 1082: "date"
  of 1083: "time"
  of 1114: "timestamp"
  of 1184: "timestamptz"
  of 1700: "numeric"
  of 2950: "uuid"
  of 3802: "jsonb"
  else: "oid:" & $oid

proc decodeBytea(s: string): string =
  if not s.startsWith("\\x"): return s
  result = newStringOfCap((s.len - 2) div 2)
  var i = 2
  while i + 1 < s.len:
    result.add chr(fromHex[int](s[i .. i+1]))
    i += 2

proc decodeValue(oid: int, text: sink string): SqlValue =
  try:
    case oid
    of 16: SqlValue(kind: vkBool, boolVal: text == "t")
    of 20, 21, 23, 26: SqlValue(kind: vkInt, intVal: parseBiggestInt(text))
    of 700, 701: SqlValue(kind: vkFloat, floatVal: parseFloat(text))
    of 17: SqlValue(kind: vkBytes, bytesVal: decodeBytea(text))
    else: SqlValue(kind: vkString, strVal: text)
  except ValueError:
    SqlValue(kind: vkString, strVal: text)

proc encodeParams(params: seq[SqlValue]): string =
  ## The body of a Bind message after the portal and statement names.
  if params.len > 65535:
    raise usageError("PostgreSQL accepts at most 65535 parameters, got " & $params.len,
                     "Split the statement into batches.")
  result.addBe(uint64(params.len), 2)
  for p in params:
    result.addBe(if p.kind == vkBytes: 1 else: 0, 2)
  result.addBe(uint64(params.len), 2)
  for p in params:
    if p.kind == vkNull:
      result.addBe(0xffffffff'u64, 4)
      continue
    let text =
      case p.kind
      of vkBool: (if p.boolVal: "t" else: "f")
      of vkInt: $p.intVal
      of vkUInt: $p.uintVal
      of vkFloat: $p.floatVal
      of vkString:
        if '\0' in p.strVal:
          raise usageError("a text parameter contains a zero byte",
                           "Pass binary data as blob(data) into a bytea column.")
        p.strVal
      of vkBytes: p.bytesVal
      of vkNull: ""
    result.addBe(uint64(text.len), 4)
    result.add text
  result.addBe(0, 2)  # all results in text format

proc parseDescription(body: string): ColumnSet =
  var r = reader(body)
  let n = r.i16be
  var cols: seq[Column]
  for _ in 0 ..< n:
    let name = r.cstr
    r.skip(6)
    let oid = r.i32be
    r.skip(8)
    cols.add Column(name: name, typeId: oid, typeName: typeName(oid))
  newColumnSet(cols)

proc parseDataRow(body: string, meta: ColumnSet): Row =
  var r = reader(body)
  let n = r.i16be
  if meta == nil or n != meta.list.len: raise protocolError("row does not match its description")
  result = Row(meta: meta, values: newSeq[SqlValue](n))
  for i in 0 ..< n:
    let size = r.i32be
    if size < 0: result.values[i] = sqlNull
    else: result.values[i] = decodeValue(meta.list[i].typeId, r.bytes(size))

proc applyTag(res: var ResultSet, tag: string) =
  res.command = tag
  let parts = tag.split(' ')
  if parts.len > 1:
    try: res.affectedRows = parseBiggestInt(parts[^1])
    except ValueError: discard

proc setStatus(c: PgConnection, body: string) =
  let status = if body.len > 0: body[0] else: 'I'
  c.inTransaction = status != 'I'
  c.transactionFailed = status == 'E'

# --- startup and authentication ----------------------------------------------

proc requestTls(t: Transport, cfg: Config) {.async.} =
  var body: string
  body.addBe(sslRequestCode, 4)
  await t.send(untyped_message(body))
  while t.buffered < 1: await t.fill()
  let answer = t.take(1)
  if answer == "S":
    t.startTls(cfg)
  elif answer != "N":
    raise protocolError("unexpected answer to the TLS request")
  elif cfg.sslMode >= sslRequire:
    raise connectionError("the server does not accept TLS but sslmode=" & $cfg.sslMode,
      "Enable ssl in postgresql.conf, or use sslmode=prefer.", $dkPostgres)

type Scram = ref object
  nonce, firstBare, serverSignature: string
  verified: bool

proc scramFirst(s: Scram): string =
  s.nonce = base64.encode(randomBytes(18))
  s.firstBare = "n=,r=" & s.nonce
  "n,," & s.firstBare

proc scramFinal(s: Scram, password, serverFirst: string): string =
  var nonce, salt: string
  var iterations = 0
  for part in serverFirst.split(','):
    if part.len < 2: continue
    case part[0]
    of 'r': nonce = part[2 .. ^1]
    of 's':
      try: salt = base64.decode(part[2 .. ^1])
      except ValueError: raise authError("bad SCRAM salt from server", "", $dkPostgres)
    of 'i':
      try: iterations = parseInt(part[2 .. ^1])
      except ValueError: discard
    else: discard
  if s.nonce.len == 0 or not nonce.startsWith(s.nonce) or salt.len == 0 or
     iterations < 1 or iterations > 10_000_000:
    raise authError("the server sent an invalid SCRAM challenge", "", $dkPostgres)
  let salted = pbkdf2Sha256(password, salt, iterations)
  let clientKey = hmacSha256(salted, "Client Key")
  let withoutProof = "c=biws,r=" & nonce
  let authMessage = s.firstBare & "," & serverFirst & "," & withoutProof
  let signature = hmacSha256(sha256(clientKey), authMessage)
  s.serverSignature = base64.encode(hmacSha256(hmacSha256(salted, "Server Key"), authMessage))
  withoutProof & ",p=" & base64.encode(xorBytes(clientKey, signature))

proc needPassword(c: PgConnection) =
  if c.config.password.len == 0:
    raise authError("the server asked for a password but none was given",
      "Add it to the connection string: postgres://user:password@host/db", $dkPostgres)

proc hexLower(s: string): string = s.toHex.toLowerAscii

proc authenticate(c: PgConnection) {.async.} =
  let scram = Scram()
  var started = false
  while true:
    let m = await c.nextMessage()
    case m.kind
    of 'E':
      raise pgError(m.body).err
    of 'v': discard
    of 'R':
      var r = reader(m.body)
      case r.i32be
      of 0:
        if started and not scram.verified:
          raise authError("the server skipped SCRAM verification",
            "It could not prove it knows your password. Do not trust this server.", $dkPostgres)
        return
      of 3:
        c.needPassword()
        if not (c.t.tls or c.t.isUnix or c.config.allowCleartextPassword):
          raise authError("the server asked for the password in clear text over an unencrypted connection",
            "Use sslmode=require, or add allow_cleartext_password=true if you accept the risk.",
            $dkPostgres)
        await c.t.send(message('p', c.config.password & "\0"))
      of 5:
        c.needPassword()
        let salt = r.bytes(4)
        let inner = hexLower(md5(c.config.password & c.config.user))
        await c.t.send(message('p', "md5" & hexLower(md5(inner & salt)) & "\0"))
      of 10:
        c.needPassword()
        var offered: seq[string]
        while r.left > 1: offered.add r.cstr
        if "SCRAM-SHA-256" notin offered:
          raise authError("no supported SASL mechanism, server offers " & offered.join(", "),
                          "Radiance supports SCRAM-SHA-256.", $dkPostgres)
        started = true
        let first = scram.scramFirst()
        var body = "SCRAM-SHA-256\0"
        body.addBe(uint64(first.len), 4)
        body.add first
        await c.t.send(message('p', body))
      of 11:
        if not started: raise protocolError("unexpected SASL challenge")
        await c.t.send(message('p', scram.scramFinal(c.config.password, r.rest)))
      of 12:
        let final = r.rest
        if scram.serverSignature.len == 0 or final != "v=" & scram.serverSignature:
          raise authError("the server's SCRAM signature is wrong",
            "It could not prove it knows your password. Do not trust this server.", $dkPostgres)
        scram.verified = true
      else:
        raise authError("the server requires an authentication method Radiance does not support",
          "Use trust, password, md5 or scram-sha-256 in pg_hba.conf.", $dkPostgres)
    else:
      raise protocolError("unexpected message during authentication")

proc establish(c: PgConnection) {.async.} =
  let cfg = c.config
  await c.t.open(cfg)
  if cfg.sslMode != sslDisable and not c.t.isUnix:
    await requestTls(c.t, cfg)
  var body: string
  body.addBe(protocol3, 4)
  var settings = @[("user", cfg.user), ("database", cfg.database),
    ("client_encoding", "UTF8"), ("DateStyle", "ISO"), ("TimeZone", "UTC"),
    ("application_name", cfg.applicationName)]
  if cfg.searchPath.len > 0: settings.add ("search_path", cfg.searchPath)
  for (k, v) in settings:
    if '\0' in v: raise usageError("connection setting " & k & " contains a zero byte")
    body.addCstr k
    body.addCstr v
  body.add '\0'
  await c.t.send(untyped_message(body))
  await c.authenticate()
  while true:
    let m = await c.nextMessage()
    case m.kind
    of 'K':
      var r = reader(m.body)
      c.backendId = r.i32be
      c.secretKey = uint32(r.be(4))
    of 'Z':
      c.setStatus(m.body)
      break
    of 'E': raise pgError(m.body).err
    else: discard
  c.serverVersion = c.parameters.getOrDefault("server_version")

proc newPgConnection*(cfg: Config): tuple[conn: PgConnection, ready: Future[void]] =
  let c = PgConnection(t: newTransport(cfg))
  initConnection(c, cfg)
  c.notifications = initDeque[Notification]()
  (c, establish(c))

# --- statements -------------------------------------------------------------

proc copyRefused(): ref UsageError =
  usageError("COPY ... FROM STDIN / TO STDOUT is not supported",
             "Use multi-row INSERT, or COPY with a server side file.")

proc exchange(c: PgConnection, request: string, extended: bool,
              onRow: RowHandler): Future[seq[ResultSet]] {.async.} =
  ## Sends a request and reads every reply up to ReadyForQuery.
  await c.t.send(request)
  var current = ResultSet()
  var failure: ref SqlError
  var callbackError: ref Exception
  while true:
    while not c.hasMessage:
      await c.t.fill()
    let (kind, body) = c.popMessage()
    if c.handleAsync(kind, body): continue
    case kind
    of '1', '2', '3', 'n', 's', 't', 'd', 'c': discard
    of 'T': current.meta = parseDescription(body)
    of 'D':
      let row = parseDataRow(body, current.meta)
      if onRow == nil: current.rows.add row
      elif callbackError == nil:
        try: await onRow(row)
        except Exception as e: callbackError = e
    of 'C':
      var r = reader(body)
      current.applyTag(r.cstr)
      result.add current
      current = ResultSet()
    of 'I':
      result.add current
      current = ResultSet()
    of 'E':
      let (err, fatal) = pgError(body)
      if fatal:
        c.die()
        raise err
      if failure == nil: failure = err
    of 'G':
      failure = copyRefused()
      var reply = message('f', "COPY FROM STDIN is not supported\0")
      if extended: reply.add message('S', "")
      await c.t.send(reply)
    of 'H':
      if failure == nil: failure = copyRefused()
    of 'Z':
      c.setStatus(body)
      break
    else:
      c.die()
      raise protocolError("unexpected message '" & $kind & "'")
  if failure != nil:
    raise failure
  if callbackError != nil:
    raise callbackError

method doQuery*(c: PgConnection, sql: string, params: seq[SqlValue],
                onRow: RowHandler): Future[ResultSet] {.gcsafe.} =
  proc impl(): Future[ResultSet] {.async.} =
    if '\0' in sql: raise usageError("the SQL text contains a zero byte")
    var parse = "\0"
    parse.addCstr sql
    parse.addBe(0, 2)
    var request = message('P', parse)
    request.add message('B', "\0\0" & encodeParams(params))
    request.add message('D', "P\0")
    request.add message('E', "\0\0\0\0\0")
    request.add message('S', "")
    let results = await c.exchange(request, true, onRow)
    return if results.len > 0: results[0] else: ResultSet()
  impl()

method doScript*(c: PgConnection, sql: string): Future[seq[ResultSet]] {.gcsafe.} =
  if '\0' in sql:
    result = newFuture[seq[ResultSet]]("radiance.script")
    result.fail(usageError("the SQL text contains a zero byte"))
    return
  c.exchange(message('Q', sql & "\0"), false, nil)

proc cancelOnServer(c: PgConnection) {.async.} =
  let t = newTransport(c.config)
  try:
    await t.open(c.config, c.t.address)
    if c.t.tls: await requestTls(t, c.config)
    var body: string
    body.addBe(cancelRequestCode, 4)
    body.addBe(uint64(cast[uint32](int32(c.backendId))), 4)
    body.addBe(uint64(c.secretKey), 4)
    await t.send(untyped_message(body))
    # The server closes the connection once the request has been handled.
    let closing = t.fill()
    if not (await finishedWithin(closing, 2500)) and not closing.finished:
      raise connectionError("the cancel request was not acknowledged", "", $dkPostgres)
  finally:
    t.close()

method doCancel*(c: PgConnection): Future[void] {.gcsafe.} = c.cancelOnServer()

method doPing*(c: PgConnection): Future[void] {.gcsafe.} =
  proc impl() {.async.} =
    discard await c.exchange(message('Q', "\0"), false, nil)
  impl()

method doClose*(c: PgConnection): Future[void] {.gcsafe.} =
  c.t.send(message('X', ""))

method abort*(c: PgConnection) {.gcsafe.} = c.t.close()

method dialect*(c: PgConnection): Dialect {.gcsafe.} = Dialect()

proc quotedName(message, prefix: string): string =
  ## The identifier in messages like `relation "x" does not exist`.
  let start = message.find(prefix)
  if start < 0: return ""
  var rest = message[start + prefix.len .. ^1]
  let stop = rest.find(" does not exist")
  if stop < 0: return ""
  rest = rest[0 ..< stop]
  if " of relation " in rest: rest = rest[0 ..< rest.find(" of relation ")]
  rest = rest.replace("\"", "")
  rest.split('.')[^1]

method suggestNames*(c: PgConnection, e: ref SqlError): Future[string] {.gcsafe.} =
  proc impl(): Future[string] {.async.} =
    let wantColumn = e.sqlState == "42703"
    if not wantColumn and e.sqlState != "42P01": return ""
    let wanted = quotedName(e.serverMessage, if wantColumn: "column " else: "relation ")
    if wanted.len == 0: return ""
    result = await c.schemaHint(wanted, wantColumn, e.sql,
      "SELECT table_name::text, column_name::text FROM information_schema.columns " &
      "WHERE table_schema = ANY (current_schemas(false)) LIMIT 5000")
    if result.len == 0:
      result =
        if wantColumn: "Check the column name against the table definition."
        else: "Check the table name and search_path, and that migrations have run."
  impl()

# --- LISTEN / NOTIFY --------------------------------------------------------

proc quoteIdent(s: string): string = "\"" & s.replace("\"", "\"\"") & "\""

proc listen*(c: PgConnection, channel: string) {.async.} =
  discard await c.run("LISTEN " & quoteIdent(channel), @[], -1, nil)

proc unlisten*(c: PgConnection, channel: string) {.async.} =
  discard await c.run("UNLISTEN " & quoteIdent(channel), @[], -1, nil)

proc waitForNotification*(c: PgConnection, timeoutMs = 0): Future[Option[Notification]] {.async.} =
  ## Waits for the next NOTIFY on a channel this connection listens to.
  ## Returns none when `timeoutMs` (0 = forever) passes first. The connection
  ## is busy while waiting, so dedicate one to listening.
  await c.claim("waiting for a notification")
  let deadline = getMonoTime() + initDuration(milliseconds = timeoutMs)
  try:
    while c.notifications.len == 0:
      if c.hasMessage:
        let (kind, body) = c.popMessage()
        if not c.handleAsync(kind, body):
          if kind == 'E':
            let (err, fatal) = pgError(body)
            if fatal: c.die()
            raise err
        continue
      if timeoutMs > 0:
        let left = int((deadline - getMonoTime()).inMilliseconds)
        if left <= 0 or not (await c.t.fillWithin(left)):
          return none(Notification)
        c.t.check()
      else:
        await c.t.fill()
    return some(c.notifications.popFirst())
  except ConnectionError:
    c.die()
    raise
  finally:
    c.unclaim()
