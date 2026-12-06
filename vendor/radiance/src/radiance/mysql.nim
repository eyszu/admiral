## MySQL and MariaDB driver: client/server protocol 4.1.

import std/[asyncdispatch, strutils, tables, os, unicode]
import errors, values, result, config, sqltext, transport, driver, wire, crypto

const
  capLongPassword = 0x1'u32
  capFoundRows = 0x2'u32
  capLongFlag = 0x4'u32
  capConnectWithDb = 0x8'u32
  capProtocol41 = 0x200'u32
  capSsl = 0x800'u32
  capTransactions = 0x2000'u32
  capSecureConnection = 0x8000'u32
  capMultiResults = 0x20000'u32
  capPsMultiResults = 0x40000'u32
  capPluginAuth = 0x80000'u32
  capPluginAuthLenenc = 0x200000'u32
  capDeprecateEof = 0x1000000'u32

  statusInTransaction = 0x1
  statusMoreResults = 0x8
  statusNoBackslashEscapes = 0x200

  maxChunk = 0xffffff
  maxReply = 1 shl 30
  utf8mb4 = 45

  comQuit = 0x01
  comQuery = 0x03
  comPing = 0x0e
  comStmtPrepare = 0x16
  comStmtExecute = 0x17
  comStmtClose = 0x19
  comSetOption = 0x1b

type
  Statement = object
    id: uint32
    params: int

  MyConnection* = ref object of Connection
    t: Transport
    sequence: int
    caps: uint32
    status: int
    statements: OrderedTable[string, Statement]

proc die(c: MyConnection) =
  c.broken = true
  c.t.close()

# --- packets ----------------------------------------------------------------

proc hasChunk(c: MyConnection): bool =
  if c.t.buffered < 4: return false
  let n = int(c.t.peek(0)) or (int(c.t.peek(1)) shl 8) or (int(c.t.peek(2)) shl 16)
  c.t.buffered >= n + 4

proc popChunk(c: MyConnection): string =
  var head = reader(c.t.take(4))
  let n = int(head.le(3))
  c.sequence = (head.u8 + 1) and 0xff
  c.t.take(n)

proc readPacket(c: MyConnection): Future[string] {.async.} =
  var whole = ""
  while true:
    while not c.hasChunk:
      await c.t.fill()
    let part = c.popChunk()
    if whole.len == 0 and part.len < maxChunk: return part
    whole.add part
    if whole.len > maxReply: raise protocolError("reply larger than 1 GiB")
    if part.len < maxChunk: return whole

proc writePacket(c: MyConnection, payload: string) {.async.} =
  var frames = newStringOfCap(payload.len + 8)
  var at = 0
  while true:
    let n = min(maxChunk, payload.len - at)
    frames.addLe(uint64(n), 3)
    frames.add chr(c.sequence)
    c.sequence = (c.sequence + 1) and 0xff
    if n > 0: frames.add payload[at ..< at + n]
    at += n
    if n < maxChunk: break
  await c.t.send(frames)

proc command(c: MyConnection, code: int, body = ""): Future[void] =
  c.sequence = 0
  c.writePacket($chr(code) & body)

# --- errors -----------------------------------------------------------------

proc between(s, a, b: string): string =
  let i = s.find(a)
  if i < 0: return ""
  let start = i + a.len
  let j = s.find(b, start)
  if j < 0: "" else: s[start ..< j]

const fatalCodes = [1053, 1077, 1079, 1152, 1153, 1158, 1159, 1160, 1161, 1927, 2013, 4031]

proc myError(c: MyConnection, packet: string, connecting = false): ref SqlError =
  var r = reader(packet)
  discard r.u8
  let code = int(r.le(2))
  var state = ""
  if r.left >= 6 and r.data[r.pos] == '#':
    r.skip(1)
    state = r.bytes(5)
  let message = r.rest
  var e: ref SqlError
  var violation = vNone
  case code
  of 1062, 1586: violation = vUnique
  of 1216, 1217, 1451, 1452: violation = vForeignKey
  of 1048, 1364: violation = vNotNull
  of 3819, 4025: violation = vCheck
  else:
    if state.startsWith("23"): violation = vOther
  if violation != vNone:
    let v = (ref IntegrityError)(kind: ekIntegrity, violation: violation)
    case violation
    of vUnique:
      v.constraint = between(message, "for key '", "'")
      let dot = v.constraint.rfind('.')
      if dot >= 0:
        v.table = v.constraint[0 ..< dot]
        v.constraint = v.constraint[dot + 1 .. ^1]
    of vForeignKey:
      v.constraint = between(message, "CONSTRAINT `", "`")
      v.column = between(message, "FOREIGN KEY (`", "`")
    of vNotNull:
      v.column = between(message, "Column '", "'")
      if v.column.len == 0: v.column = between(message, "Field '", "'")
    of vCheck:
      v.constraint = between(message, "Check constraint '", "'")
      if v.constraint.len == 0: v.constraint = between(message, "CONSTRAINT `", "`")
    else: discard
    e = v
  elif code in [1045, 1044, 1251, 1698, 1820, 1862, 3118] and (connecting or code != 1044):
    e = (ref AuthError)(kind: ekAuth,
      hint: "Check the user name, password and the hosts this account may connect from.")
  elif code in [1317, 1969, 3024]:
    e = (ref SqlTimeoutError)(kind: ekTimeout)
  elif connecting or code in fatalCodes or code in [1040, 1129, 1130, 1203]:
    e = (ref ConnectionError)(kind: ekConnection)
  else:
    e = (ref QueryError)(kind: ekQuery)
  e.database = $c.kind
  e.vendorCode = code
  e.sqlState = state
  e.serverMessage = message
  e.summary = message
  e.retryable = code in [1205, 1213, 1020]
  if e.hint.len == 0:
    e.hint = case code
      of 1049: "Create the database first, or fix the name in the connection string."
      of 1040, 1203: "The server is out of connections. Use a smaller Pool maxSize or raise max_connections."
      of 1044: "Grant this user access to the database."
      of 1142, 1143, 1227: "The database user lacks a privilege. GRANT it, or connect as another user."
      of 1153: "Raise max_allowed_packet on the server, or send less data per statement."
      of 1205: "Another transaction holds the lock. Retry, or shorten transactions."
      of 1213: "Two transactions deadlocked. Retry the whole transaction."
      of 1366: "If the value contains non-Latin text or emoji, the column's character set should be utf8mb4."
      of 1295: "This statement cannot take parameters. Run it without any."
      of 1130: "The account is not allowed to connect from this host."
      else: ""
  finalize(e)
  e

proc nearPosition(sql, message: string): int =
  ## Turns "... near 'xyz' at line 3" into a character position.
  let i = message.find("near '")
  let j = message.rfind("' at line ")
  if i < 0 or j < i: return 0
  var line = 0
  try: line = parseInt(message[j + 10 .. ^1].strip)
  except ValueError: return 0
  var start = 0
  for _ in 1 ..< line:
    let nl = sql.find('\n', start)
    if nl < 0: return 0
    start = nl + 1
  let near = message[i + 6 ..< j]
  var at =
    if near.len == 0: sql.strip(leading = false).len
    else: sql.find(near, start)
  if at < 0: return 0
  sql[0 ..< at].runeLen + 1

proc raiseServer(c: MyConnection, packet: string, sql: string) =
  let e = c.myError(packet)
  if e.vendorCode == 1064:
    e.position = nearPosition(sql, e.serverMessage)
    let semi = sql.find(';')
    if semi >= 0 and sql[semi + 1 .. ^1].strip.len > 0:
      e.hint = "If this is more than one statement, use script()."
    finalize(e)
  elif e.vendorCode in [1054, 1146]:
    # The server gives no position, so point at the first mention of the name.
    var wanted = between(e.serverMessage, "'", "'").split('.')[^1]
    var at = if wanted.len > 0: sql.find(wanted) else: -1
    while at >= 0:
      let after = at + wanted.len
      if (at == 0 or sql[at-1] notin IdentChars) and
         (after >= sql.len or sql[after] notin IdentChars):
        e.position = sql[0 ..< at].runeLen + 1
        finalize(e)
        break
      at = sql.find(wanted, at + 1)
  if e.vendorCode == 1213 and c.txDepth > 0:
    c.transactionFailed = true
    c.inTransaction = false
  if e.vendorCode in fatalCodes: c.die()
  raise e

# --- connecting -------------------------------------------------------------

proc nativeHash(password, nonce: string): string =
  if password.len == 0: return ""
  let first = sha1(password)
  xorBytes(first, sha1(nonce & sha1(first)))

proc sha2Hash(password, nonce: string): string =
  if password.len == 0: return ""
  let first = sha256(password)
  xorBytes(first, sha256(sha256(first) & nonce))

proc secure(c: MyConnection): bool = c.t.tls or c.t.isUnix

proc authResponse(c: MyConnection, plugin, nonce: string): string =
  case plugin
  of "mysql_native_password": nativeHash(c.config.password, nonce)
  of "caching_sha2_password": sha2Hash(c.config.password, nonce)
  of "mysql_clear_password":
    if not (c.secure and c.config.allowCleartextPassword):
      raise authError("the server asked for the password in clear text",
        "This needs TLS (or a unix socket) and allow_cleartext_password=true.", $c.kind)
    c.config.password & "\0"
  else:
    raise authError("unsupported authentication plugin \"" & plugin & "\"",
      "Radiance supports mysql_native_password and caching_sha2_password. " &
      "Change the account with ALTER USER ... IDENTIFIED ... .", $c.kind)

proc fullSha2Auth(c: MyConnection, nonce: string) {.async.} =
  ## caching_sha2_password when the server has no cached hash.
  if c.secure:
    await c.writePacket(c.config.password & "\0")
    return
  var key = ""
  if c.config.serverPublicKey.len > 0:
    if not fileExists(c.config.serverPublicKey):
      raise authError("server_public_key file not found: " & c.config.serverPublicKey, "", $c.kind)
    key = readFile(c.config.serverPublicKey)
  elif c.config.allowPublicKeyRetrieval:
    await c.writePacket("\x02")
    let reply = await c.readPacket()
    if reply.len > 0 and reply[0] == '\xff': raise c.myError(reply, true)
    if reply.len < 2 or reply[0] != '\x01': raise protocolError("expected a public key")
    key = reply[1 .. ^1]
  else:
    raise authError("caching_sha2_password needs a secure channel to send the password",
      "Use TLS (sslmode=require). Alternatively set server_public_key=<pem file>, or " &
      "allow_public_key_retrieval=true on a trusted network.", $c.kind)
  await c.writePacket(rsaOaepEncrypt(key, xorBytes(c.config.password & "\0", nonce)))

proc applyOk(c: MyConnection, packet: string, res: var ResultSet) =
  var r = reader(packet)
  discard r.u8
  res.affectedRows = cast[int64](r.lenenc)
  res.lastInsertId = r.lenenc
  c.status = int(r.le(2))
  c.inTransaction = (c.status and statusInTransaction) != 0

proc authenticate(c: MyConnection) {.async.} =
  let cfg = c.config
  var greeting = reader(await c.readPacket())
  if greeting.left == 0: raise protocolError("empty greeting")
  if greeting.data[0] == '\xff': raise c.myError(greeting.data, true)
  if greeting.u8 != 10: raise protocolError("unsupported protocol version")
  var version = greeting.cstr
  c.backendId = int64(greeting.le(4))
  var nonce = greeting.bytes(8)
  greeting.skip(1)
  var server = uint32(greeting.le(2))
  var plugin = "mysql_native_password"
  if greeting.left > 0:
    greeting.skip(3)
    server = server or (uint32(greeting.le(2)) shl 16)
    let authLen = greeting.u8
    greeting.skip(10)
    var more = greeting.bytes(min(greeting.left, max(13, authLen - 8)))
    if more.len > 0 and more[^1] == '\0': more.setLen(more.len - 1)
    nonce.add more
    if (server and capPluginAuth) != 0 and greeting.left > 0:
      plugin = greeting.rest.split('\0')[0]
  if "MariaDB" in version:
    c.kind = dkMariaDb
    if version.startsWith("5.5.5-"): version = version[6 .. ^1]
  else:
    c.kind = dkMySql
  c.serverVersion = version
  if (server and capProtocol41) == 0 or (server and capSecureConnection) == 0:
    raise connectionError("the server is too old", "MySQL 5.7+ or MariaDB 10.3+ is needed.", $c.kind)

  var wanted = capLongPassword or capFoundRows or capLongFlag or capProtocol41 or
    capTransactions or capSecureConnection or capMultiResults or capPsMultiResults or
    capPluginAuth or capPluginAuthLenenc or capDeprecateEof
  if cfg.database.len > 0: wanted = wanted or capConnectWithDb
  c.caps = wanted and server

  proc preamble(caps: uint32): string =
    result.addLe(uint64(caps), 4)
    result.addLe(0x1000000, 4)
    result.add chr(utf8mb4)
    result.add repeat('\0', 23)

  if cfg.sslMode != sslDisable and not c.t.isUnix:
    if (server and capSsl) != 0:
      c.caps = c.caps or capSsl
      await c.writePacket(preamble(c.caps))
      c.t.startTls(cfg)
    elif cfg.sslMode >= sslRequire:
      raise connectionError("the server does not accept TLS but sslmode=" & $cfg.sslMode,
        "Configure ssl_cert and ssl_key on the server, or use sslmode=prefer.", $c.kind)

  for v in [cfg.user, cfg.database]:
    if '\0' in v: raise usageError("user or database name contains a zero byte")
  if plugin notin ["mysql_native_password", "caching_sha2_password"]:
    plugin = "mysql_native_password"
  var hello = preamble(c.caps)
  hello.addCstr cfg.user
  let answer = c.authResponse(plugin, nonce)
  if (c.caps and capPluginAuthLenenc) != 0:
    hello.addLenenc(uint64(answer.len))
  else:
    hello.add chr(answer.len)
  hello.add answer
  if (c.caps and capConnectWithDb) != 0: hello.addCstr cfg.database
  if (c.caps and capPluginAuth) != 0: hello.addCstr plugin
  await c.writePacket(hello)

  var switches = 0
  while true:
    let reply = await c.readPacket()
    if reply.len == 0: raise protocolError("empty authentication reply")
    case reply[0]
    of '\x00':
      var ignored = ResultSet()
      c.applyOk(reply, ignored)
      return
    of '\xff':
      raise c.myError(reply, true)
    of '\xfe':
      inc switches
      if switches > 1: raise protocolError("repeated authentication switch")
      var r = reader(reply, 1)
      if r.left == 0:
        raise authError("the server asked for pre-4.1 password authentication",
                        "Reset the account's password.", $c.kind)
      plugin = r.cstr
      nonce = r.rest
      if nonce.len > 0 and nonce[^1] == '\0': nonce.setLen(nonce.len - 1)
      await c.writePacket(c.authResponse(plugin, nonce))
    of '\x01':
      if plugin != "caching_sha2_password" or reply.len < 2:
        raise protocolError("unexpected authentication data")
      if reply[1] == '\x04': await c.fullSha2Auth(nonce)
      elif reply[1] != '\x03': raise protocolError("unexpected authentication state")
    else:
      raise protocolError("unexpected authentication reply")

# --- result sets ------------------------------------------------------------

proc typeName(t, charset: int): string =
  case t
  of 0, 246: "DECIMAL"
  of 1: "TINYINT"
  of 2: "SMALLINT"
  of 3: "INT"
  of 4: "FLOAT"
  of 5: "DOUBLE"
  of 6: "NULL"
  of 7: "TIMESTAMP"
  of 8: "BIGINT"
  of 9: "MEDIUMINT"
  of 10: "DATE"
  of 11: "TIME"
  of 12: "DATETIME"
  of 13: "YEAR"
  of 16: "BIT"
  of 245: "JSON"
  of 249 .. 252: (if charset == 63: "BLOB" else: "TEXT")
  of 253, 15: (if charset == 63: "VARBINARY" else: "VARCHAR")
  of 254: (if charset == 63: "BINARY" else: "CHAR")
  of 255: "GEOMETRY"
  else: "type:" & $t

proc parseColumn(packet: string): Column =
  var r = reader(packet)
  for _ in 0 ..< 4: discard r.lenencStr
  result.name = r.lenencStr
  discard r.lenencStr
  discard r.lenenc
  result.charset = int(r.le(2))
  r.skip(4)
  result.typeId = r.u8
  result.flags = int(r.le(2))
  result.decimals = r.u8
  result.typeName = typeName(result.typeId, result.charset)

proc isBinary(col: Column): bool =
  col.typeId == 255 or
    (col.charset == 63 and col.typeId in [15, 249, 250, 251, 252, 253, 254])

proc bitValue(raw: string): SqlValue =
  var n = 0'u64
  for ch in raw: n = (n shl 8) or uint64(ord(ch))
  SqlValue(kind: vkUInt, uintVal: n)

proc integer(n: uint64, unsigned: bool): SqlValue =
  if unsigned and n > uint64(high(int64)): SqlValue(kind: vkUInt, uintVal: n)
  else: SqlValue(kind: vkInt, intVal: cast[int64](n))

proc textValue(col: Column, raw: sink string): SqlValue =
  try:
    case col.typeId
    of 1, 2, 3, 8, 9, 13:
      if (col.flags and 32) != 0: integer(parseBiggestUInt(raw), true)
      else: SqlValue(kind: vkInt, intVal: parseBiggestInt(raw))
    of 4, 5: SqlValue(kind: vkFloat, floatVal: parseFloat(raw))
    of 16: bitValue(raw)
    elif col.isBinary: SqlValue(kind: vkBytes, bytesVal: raw)
    else: SqlValue(kind: vkString, strVal: raw)
  except ValueError:
    SqlValue(kind: vkString, strVal: raw)

proc two(n: int): string = align($n, 2, '0')

proc fraction(micro, decimals: int): string =
  let digits = if decimals in 1 .. 6: decimals elif micro > 0: 6 else: 0
  if digits == 0: "" else: "." & align($micro, 6, '0')[0 ..< digits]

proc temporal(r: var Reader, col: Column): string =
  let n = r.u8
  var t = reader(r.bytes(n))
  if col.typeId == 11:
    var negative = false
    var hours, minutes, seconds, micro = 0
    if n >= 8:
      negative = t.u8 == 1
      hours = int(t.le(4)) * 24
      hours += t.u8
      minutes = t.u8
      seconds = t.u8
    if n >= 12: micro = int(t.le(4))
    return (if negative: "-" else: "") & two(hours) & ":" & two(minutes) & ":" &
      two(seconds) & fraction(micro, col.decimals)
  var year, month, day, hour, minute, second, micro = 0
  if n >= 4:
    year = int(t.le(2))
    month = t.u8
    day = t.u8
  if n >= 7:
    hour = t.u8
    minute = t.u8
    second = t.u8
  if n >= 11: micro = int(t.le(4))
  result = align($year, 4, '0') & "-" & two(month) & "-" & two(day)
  if col.typeId != 10:
    result.add " " & two(hour) & ":" & two(minute) & ":" & two(second) &
      fraction(micro, col.decimals)

proc binaryValue(r: var Reader, col: Column): SqlValue =
  let unsigned = (col.flags and 32) != 0
  template whole(size: int, signedType, unsignedType: untyped): SqlValue =
    let raw = r.le(size)
    if unsigned: integer(raw, true)
    else: SqlValue(kind: vkInt, intVal: int64(cast[signedType](unsignedType(raw))))
  case col.typeId
  of 1: whole(1, int8, uint8)
  of 2, 13: whole(2, int16, uint16)
  of 3, 9: whole(4, int32, uint32)
  of 8: integer(r.le(8), unsigned)
  of 4:
    # Go through the shortest float32 text so 3.14 stays 3.14.
    let f = cast[float32](uint32(r.le(4)))
    SqlValue(kind: vkFloat, floatVal: parseFloat($f))
  of 5: SqlValue(kind: vkFloat, floatVal: cast[float64](r.le(8)))
  of 6: sqlNull
  of 7, 10, 11, 12: SqlValue(kind: vkString, strVal: temporal(r, col))
  else:
    let raw = r.lenencStr
    if col.typeId == 16: bitValue(raw)
    elif col.isBinary: SqlValue(kind: vkBytes, bytesVal: raw)
    else: SqlValue(kind: vkString, strVal: raw)

proc parseRow(packet: sink string, meta: ColumnSet, binary: bool): Row =
  let n = meta.list.len
  result = Row(meta: meta, values: newSeq[SqlValue](n))
  var r = reader(packet)
  if binary:
    if r.u8 != 0: raise protocolError("bad row header")
    let nulls = r.bytes((n + 9) div 8)
    for i in 0 ..< n:
      if (ord(nulls[(i + 2) div 8]) and (1 shl ((i + 2) mod 8))) != 0:
        result.values[i] = sqlNull
      else:
        result.values[i] = binaryValue(r, meta.list[i])
  else:
    for i in 0 ..< n:
      if r.left > 0 and r.data[r.pos] == '\xfb':
        r.skip(1)
        result.values[i] = sqlNull
      else:
        result.values[i] = textValue(meta.list[i], r.lenencStr)

proc isEnd(c: MyConnection, packet: string): bool =
  packet.len > 0 and packet[0] == '\xfe' and
    (if (c.caps and capDeprecateEof) != 0: packet.len < maxChunk else: packet.len < 9)

proc readColumns(c: MyConnection, n: int): Future[seq[Column]] {.async.} =
  var cols: seq[Column]
  for _ in 0 ..< n:
    cols.add parseColumn(await c.readPacket())
  if n > 0 and (c.caps and capDeprecateEof) == 0:
    discard await c.readPacket()
  return cols

type Sink = ref object
  onRow: RowHandler
  error: ref Exception

proc readResult(c: MyConnection, binary: bool, sql: string,
                sink: Sink): Future[ResultSet] {.async.} =
  var res = ResultSet()
  let first = await c.readPacket()
  if first.len == 0: raise protocolError("empty reply")
  case first[0]
  of '\xff':
    c.status = c.status and not statusMoreResults
    c.raiseServer(first, sql)
  of '\x00':
    c.applyOk(first, res)
    return res
  of '\xfb':
    # LOAD DATA LOCAL is never enabled; refuse to read any file.
    await c.writePacket("")
    discard await c.readPacket()
    c.die()
    raise protocolError("the server asked to read a local file, which Radiance never allows")
  else: discard
  var head = reader(first)
  let count = head.lenenc
  if count > 65535: raise protocolError("too many columns")
  res.meta = newColumnSet(await c.readColumns(int(count)))
  while true:
    while not c.hasChunk:
      await c.t.fill()
    # Fast path: whole rows already buffered need no extra future.
    var packet = c.popChunk()
    if packet.len == maxChunk:
      packet.add(await c.readPacket())
    if packet.len > 0 and packet[0] == '\xff':
      c.status = c.status and not statusMoreResults
      c.raiseServer(packet, sql)
    if c.isEnd(packet):
      var r = reader(packet, 1)
      if (c.caps and capDeprecateEof) != 0:
        discard r.lenenc
        discard r.lenenc
        c.status = int(r.le(2))
      else:
        r.skip(2)
        c.status = int(r.le(2))
      c.inTransaction = (c.status and statusInTransaction) != 0
      return res
    let row = parseRow(packet, res.meta, binary)
    if sink.onRow == nil: res.rows.add row
    elif sink.error == nil:
      try: await sink.onRow(row)
      except Exception as e: sink.error = e

proc readAll(c: MyConnection, binary: bool, sql: string,
             sink: Sink): Future[seq[ResultSet]] {.async.} =
  var all: seq[ResultSet]
  while true:
    try:
      all.add await c.readResult(binary, sql, sink)
    except QueryError as e:
      if all.len > 0:
        e.detail = "Failed in result " & $(all.len + 1) & " of the script."
      raise e
    if (c.status and statusMoreResults) == 0: break
  return all

# --- statements -------------------------------------------------------------

proc closeStatement(c: MyConnection, id: uint32) {.async.} =
  var body: string
  body.addLe(uint64(id), 4)
  await c.command(comStmtClose, body)

proc prepare(c: MyConnection, sql: string): Future[Statement] {.async.} =
  if sql in c.statements:
    let found = c.statements[sql]
    c.statements.del(sql)          # move to the back of the LRU order
    c.statements[sql] = found
    return found
  await c.command(comStmtPrepare, sql)
  let reply = await c.readPacket()
  if reply.len > 0 and reply[0] == '\xff': c.raiseServer(reply, sql)
  var r = reader(reply)
  discard r.u8
  var st = Statement(id: uint32(r.le(4)))
  let columns = int(r.le(2))
  st.params = int(r.le(2))
  discard await c.readColumns(st.params)
  discard await c.readColumns(columns)
  if c.config.statementCacheSize > 0:
    while c.statements.len >= c.config.statementCacheSize:
      var oldest = ""
      for k in c.statements.keys:
        oldest = k
        break
      let old = c.statements[oldest]
      c.statements.del(oldest)
      await c.closeStatement(old.id)
    c.statements[sql] = st
  return st

proc executeBody(st: Statement, params: seq[SqlValue]): string =
  result.addLe(uint64(st.id), 4)
  result.add '\0'
  result.addLe(1, 4)
  if params.len == 0: return
  var nulls = repeat('\0', (params.len + 7) div 8)
  for i, p in params:
    if p.kind == vkNull:
      nulls[i div 8] = chr(ord(nulls[i div 8]) or (1 shl (i mod 8)))
  result.add nulls
  result.add '\1'
  for p in params:
    let (kind, unsigned) = case p.kind
      of vkNull: (6, false)
      of vkBool: (1, false)
      of vkInt: (8, false)
      of vkUInt: (8, true)
      of vkFloat: (5, false)
      of vkString: (253, false)
      of vkBytes: (252, false)
    result.add chr(kind)
    result.add(if unsigned: '\x80' else: '\0')
  for p in params:
    case p.kind
    of vkNull: discard
    of vkBool: result.add chr(ord(p.boolVal))
    of vkInt: result.addLe(cast[uint64](p.intVal), 8)
    of vkUInt: result.addLe(p.uintVal, 8)
    of vkFloat:
      if p.floatVal != p.floatVal or abs(p.floatVal) == Inf:
        raise usageError("MySQL and MariaDB cannot store NaN or infinity")
      result.addLe(cast[uint64](p.floatVal), 8)
    of vkString:
      result.addLenenc(uint64(p.strVal.len))
      result.add p.strVal
    of vkBytes:
      result.addLenenc(uint64(p.bytesVal.len))
      result.add p.bytesVal

proc execute(c: MyConnection, sql: string, params: seq[SqlValue],
             onRow: RowHandler): Future[ResultSet] {.async.} =
  let sink = Sink(onRow: onRow)
  var all: seq[ResultSet]
  if params.len == 0:
    await c.command(comQuery, sql)
    all = await c.readAll(false, sql, sink)
  else:
    if params.len > 65535:
      raise usageError("at most 65535 parameters are allowed, got " & $params.len,
                       "Split the statement into batches.")
    for p in params:
      if p.kind == vkFloat and (p.floatVal != p.floatVal or abs(p.floatVal) == Inf):
        raise usageError("MySQL and MariaDB cannot store NaN or infinity")
    let st = await c.prepare(sql)
    var failure: ref Exception
    try:
      if st.params != params.len:
        raise usageError("the statement expects " & $st.params & " parameter(s) but " &
                         $params.len & " were given")
      await c.command(comStmtExecute, executeBody(st, params))
      all = await c.readAll(true, sql, sink)
    except SqlError as e:
      failure = e
    if c.config.statementCacheSize == 0 and c.usable:
      await c.closeStatement(st.id)
    elif failure != nil and (ref SqlError)(failure).vendorCode in [1243, 1615]:
      c.statements.del(sql)
    if failure != nil: raise failure
  if sink.error != nil: raise sink.error
  # A procedure CALL yields its result sets followed by a final status.
  for r in all:
    if r.meta != nil: return r
  if all.len > 0: return all[^1]

method doQuery*(c: MyConnection, sql: string, params: seq[SqlValue],
                onRow: RowHandler): Future[ResultSet] {.gcsafe.} =
  c.execute(sql, params, onRow)

proc setMultiStatements(c: MyConnection, on: bool) {.async.} =
  var body: string
  body.addLe(if on: 0 else: 1, 2)
  await c.command(comSetOption, body)
  let reply = await c.readPacket()
  if reply.len > 0 and reply[0] == '\xff': c.raiseServer(reply, "")

proc script(c: MyConnection, sql: string): Future[seq[ResultSet]] {.async.} =
  await c.setMultiStatements(true)
  var failure: ref Exception
  var all: seq[ResultSet]
  try:
    await c.command(comQuery, sql)
    all = await c.readAll(false, "", Sink())
  except SqlError as e:
    failure = e
  if c.usable:
    await c.setMultiStatements(false)
  if failure != nil:
    let e = (ref SqlError)(failure)
    e.sql = sql
    raise e
  return all

method doScript*(c: MyConnection, sql: string): Future[seq[ResultSet]] {.gcsafe.} =
  c.script(sql)

proc initSession(c: MyConnection) {.async.} =
  discard await c.execute("SET NAMES utf8mb4, time_zone = '+00:00'", @[], nil)

proc establish(c: MyConnection) {.async.} =
  await c.t.open(c.config)
  await c.authenticate()
  await c.initSession()

proc newMyConnection*(cfg: Config): tuple[conn: MyConnection, ready: Future[void]] =
  let c = MyConnection(t: newTransport(cfg))
  initConnection(c, cfg)
  (c, establish(c))

proc cancelOnServer(c: MyConnection) {.async.} =
  var cfg = c.config
  cfg.database = ""
  if cfg.unixSocket.len == 0 and c.t.address.len > 0 and cfg.sslMode != sslVerifyFull:
    cfg.host = c.t.address
  let (other, ready) = newMyConnection(cfg)
  try:
    await ready
    discard await other.execute("KILL QUERY " & $c.backendId, @[], nil)
    await other.command(comQuit)
  finally:
    other.t.close()

method doCancel*(c: MyConnection): Future[void] {.gcsafe.} = c.cancelOnServer()

method doPing*(c: MyConnection): Future[void] {.gcsafe.} =
  proc impl() {.async.} =
    await c.command(comPing)
    let reply = await c.readPacket()
    if reply.len > 0 and reply[0] == '\xff': c.raiseServer(reply, "")
    var ignored = ResultSet()
    c.applyOk(reply, ignored)
  impl()

method doClose*(c: MyConnection): Future[void] {.gcsafe.} = c.command(comQuit)

method finishedEarly*(c: MyConnection, r: ResultSet, sql: string): bool {.gcsafe.} =
  # KILL QUERY makes some reads (SLEEP, for one) return normally.
  r.meta != nil and sql.strip.toLowerAscii.startsWith("select")

method abort*(c: MyConnection) {.gcsafe.} = c.t.close()

method dialect*(c: MyConnection): Dialect {.gcsafe.} =
  Dialect(mysql: true, noBackslashEscapes: (c.status and statusNoBackslashEscapes) != 0)

method suggestNames*(c: MyConnection, e: ref SqlError): Future[string] {.gcsafe.} =
  proc impl(): Future[string] {.async.} =
    var wanted = ""
    var wantColumn = false
    case e.vendorCode
    of 1146:
      wanted = between(e.serverMessage, "Table '", "' doesn't exist").split('.')[^1]
    of 1054:
      wanted = between(e.serverMessage, "Unknown column '", "'").split('.')[^1]
      wantColumn = true
    else: return ""
    if wanted.len == 0: return ""
    result = await c.schemaHint(wanted, wantColumn, e.sql,
      "SELECT table_name, column_name FROM information_schema.columns " &
      "WHERE table_schema = DATABASE() LIMIT 5000")
    if result.len == 0:
      result =
        if wantColumn: "Check the column name against the table definition."
        else: "Check the table name and database, and that migrations have run."
  impl()
