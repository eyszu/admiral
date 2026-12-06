## Connection settings and connection-string parsing.

import std/[strutils, os]
import errors, suggest

type
  SslMode* = enum
    sslDisable = "disable"       ## never use TLS
    sslPrefer = "prefer"         ## TLS if the server offers it (default)
    sslRequire = "require"       ## TLS required, certificate not verified
    sslVerifyCa = "verify-ca"    ## certificate must chain to a trusted CA
    sslVerifyFull = "verify-full" ## ... and match the host name

  QueryEvent* = object
    ## Passed to `Config.onQuery` after every statement.
    sql*: string
    params*: string
    durationMs*: float
    rows*: int
    error*: string             ## empty on success

  QueryHook* = proc (event: QueryEvent) {.closure, gcsafe.}

  Config* = object
    kind*: DbKind
    host*: string
    port*: int
    unixSocket*: string        ## socket file (MySQL) or directory (PostgreSQL)
    user*, password*, database*: string
    sslMode*: SslMode
    sslRootCert*, sslCert*, sslKey*: string
    connectTimeoutMs*: int     ## 0 disables
    queryTimeoutMs*: int       ## default per-statement deadline, 0 disables
    applicationName*: string
    searchPath*: string        ## PostgreSQL only
    showParams*: bool          ## include parameter values in errors and logs
    suggestions*: bool         ## look up similar names after "unknown table/column"
    statementCacheSize*: int   ## MySQL/MariaDB prepared statements per connection
    serverPublicKey*: string   ## PEM file for caching_sha2_password without TLS
    allowPublicKeyRetrieval*: bool
    allowCleartextPassword*: bool
    debug*: bool               ## print every statement to stderr
    onQuery*: QueryHook

proc defaultConfig*(kind: DbKind): Config =
  result = Config(
    kind: kind, host: "127.0.0.1",
    port: (if kind == dkPostgres: 5432 else: 3306),
    user: (if kind == dkPostgres: "postgres" else: "root"),
    sslMode: sslPrefer, connectTimeoutMs: 10_000, showParams: true,
    suggestions: true, statementCacheSize: 100, applicationName: "radiance",
    debug: getEnv("RADIANCE_DEBUG") notin ["", "0", "false"])

proc decodePercent(s: string, what: string): string =
  var i = 0
  while i < s.len:
    if s[i] == '%':
      if i + 2 < s.len and s[i+1] in HexDigits and s[i+2] in HexDigits:
        result.add chr(parseHexInt(s[i+1 .. i+2]))
        i += 3
        continue
      raise usageError("bad percent escape in the " & what & " of the connection string",
                       "Write a literal % as %25.")
    result.add s[i]
    inc i

const knownOptions = ["sslmode", "sslrootcert", "sslcert", "sslkey",
  "connect_timeout", "query_timeout", "application_name", "search_path",
  "show_params", "suggestions", "statement_cache_size", "server_public_key",
  "allow_public_key_retrieval", "allow_cleartext_password", "debug", "host",
  "socket", "port"]

const urlExample = "Expected postgres://user:password@host:5432/dbname or " &
  "mysql://user:password@host:3306/dbname"

proc parseFlag(key, v: string): bool =
  case v.toLowerAscii
  of "1", "true", "yes", "on": true
  of "0", "false", "no", "off": false
  else: raise usageError("option " & key & " must be true or false, got \"" & v & "\"")

proc parseCount(key, v: string): int =
  try:
    result = parseInt(v)
    if result < 0: raise newException(ValueError, "negative")
  except ValueError:
    raise usageError("option " & key & " must be a non-negative whole number, got \"" & v & "\"")

proc parseSeconds(key, v: string): int =
  try:
    let f = parseFloat(v)
    if not (f >= 0 and f < 1e6): raise newException(ValueError, "range")
    result = int(f * 1000)
  except ValueError:
    raise usageError("option " & key & " must be a number of seconds, got \"" & v & "\"")

proc queryStart(s: string): int =
  ## The '?' that starts the options: the first one followed by `name=`. This
  ## tolerates an unescaped '?' in a password and '@' inside an option value.
  var i = s.find('?')
  while i >= 0:
    var j = i + 1
    while j < s.len and s[j] in {'a'..'z', 'A'..'Z', '_'}: inc j
    if j > i + 1 and j < s.len and s[j] == '=': return i
    i = s.find('?', i + 1)
  s.find('?', max(s.rfind('@'), 0))

proc parseConfig*(url: string): Config =
  ## Parses `postgres://`, `postgresql://`, `mysql://` and `mariadb://` URLs.
  ## Error messages never include the password.
  let sep = url.find("://")
  if sep < 0:
    raise usageError("the connection string has no scheme", urlExample)
  let scheme = url[0 ..< sep].toLowerAscii
  let kind =
    case scheme
    of "postgres", "postgresql": dkPostgres
    of "mysql": dkMySql
    of "mariadb": dkMariaDb
    else:
      let shown =
        if scheme.len <= 20 and scheme.allCharsInSet({'a'..'z', '0'..'9', '+', '-'}):
          " \"" & scheme & "\""
        else: ""
      raise usageError("unknown database scheme" & shown, urlExample)
  result = defaultConfig(kind)
  var rest = url[sep + 3 .. ^1]
  var query = ""
  let q = queryStart(rest)
  if q >= 0:
    query = rest[q + 1 .. ^1]
    rest = rest[0 ..< q]
  let at = rest.rfind('@')
  if at >= 0:
    let userInfo = rest[0 ..< at]
    rest = rest[at + 1 .. ^1]
    let colon = userInfo.find(':')
    if colon >= 0:
      result.user = decodePercent(userInfo[0 ..< colon], "user name")
      result.password = decodePercent(userInfo[colon + 1 .. ^1], "password")
    elif userInfo.len > 0:
      result.user = decodePercent(userInfo, "user name")
  let slash = rest.find('/')
  var hostPort = rest
  if slash >= 0:
    hostPort = rest[0 ..< slash]
    result.database = decodePercent(rest[slash + 1 .. ^1], "database name")
  var portText = ""
  if hostPort.startsWith("["):
    let close = hostPort.find(']')
    if close < 0: raise usageError("missing ']' after an IPv6 address", urlExample)
    result.host = hostPort[1 ..< close]
    let tail = hostPort[close + 1 .. ^1]
    if tail.startsWith(":"): portText = tail[1 .. ^1]
    elif tail.len > 0: raise usageError("unexpected text after ']' in host", urlExample)
  else:
    let colon = hostPort.rfind(':')
    if colon >= 0:
      portText = hostPort[colon + 1 .. ^1]
      hostPort = hostPort[0 ..< colon]
    if hostPort.len > 0: result.host = decodePercent(hostPort, "host")
  if portText.len > 0:
    try:
      result.port = parseInt(portText)
      if result.port notin 1 .. 65535: raise newException(ValueError, "range")
    except ValueError:
      raise usageError("the port in the connection string is not a number from 1 to 65535",
        "If your password contains @ : / ? or #, percent-encode it (@ is %40, / is %2F).")
  for pair in query.split('&'):
    if pair.len == 0: continue
    let eq = pair.find('=')
    let key = (if eq >= 0: pair[0 ..< eq] else: pair).toLowerAscii
    let v = if eq >= 0: decodePercent(pair[eq + 1 .. ^1], key) else: ""
    case key
    of "sslmode":
      var found = false
      for m in SslMode:
        if $m == v.toLowerAscii:
          result.sslMode = m
          found = true
      if not found:
        raise usageError("unknown sslmode \"" & v & "\"",
          "Use disable, prefer, require, verify-ca or verify-full.")
    of "sslrootcert": result.sslRootCert = v
    of "sslcert": result.sslCert = v
    of "sslkey": result.sslKey = v
    of "connect_timeout": result.connectTimeoutMs = parseSeconds(key, v)
    of "query_timeout": result.queryTimeoutMs = parseSeconds(key, v)
    of "application_name": result.applicationName = v
    of "search_path": result.searchPath = v
    of "show_params": result.showParams = parseFlag(key, v)
    of "suggestions": result.suggestions = parseFlag(key, v)
    of "statement_cache_size": result.statementCacheSize = parseCount(key, v)
    of "server_public_key": result.serverPublicKey = v
    of "allow_public_key_retrieval": result.allowPublicKeyRetrieval = parseFlag(key, v)
    of "allow_cleartext_password": result.allowCleartextPassword = parseFlag(key, v)
    of "debug": result.debug = parseFlag(key, v)
    of "host":
      if v.startsWith("/"): result.unixSocket = v
      else: result.host = v
    of "socket": result.unixSocket = v
    of "port":
      result.port = parseCount(key, v)
      if result.port notin 1 .. 65535: raise usageError("option port must be from 1 to 65535")
    else:
      var hint = didYouMean(key, knownOptions)
      if hint.len > 0: hint.add " "
      hint.add "Known options: " & knownOptions.join(", ")
      raise usageError("unknown connection option \"" & key & "\"", hint)
  if kind == dkPostgres and result.database.len == 0:
    result.database = result.user

proc endpoint*(c: Config): string =
  ## "host:port" or the unix socket path, for messages.
  if c.unixSocket.len > 0:
    if c.kind == dkPostgres and not c.unixSocket.contains(".s.PGSQL"):
      c.unixSocket / (".s.PGSQL." & $c.port)
    else: c.unixSocket
  elif ':' in c.host: "[" & c.host & "]:" & $c.port
  else: c.host & ":" & $c.port

proc `$`*(c: Config): string =
  ## Safe to log: the password is never shown.
  $c.kind & " " & c.user & "@" & c.endpoint & "/" & c.database &
    " (sslmode=" & $c.sslMode & ")"
