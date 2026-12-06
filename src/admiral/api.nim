## The HTTP layer: sessions, security checks, the JSON API and downloads.

import std/[json, strutils, tables, times, algorithm]
import alchemist
import radiance
import cli, core, meta, data, sqlrun, ops, dump, imports, admin, splitter, assets

const
  cookieName = "admiral_sid"
  absoluteHours = 12
  maxSessions = 500
  maxFailures = 10          ## failed sign-ins per address per minute

type State = ref object
  app: core.App
  options: Options
  failures: Table[string, seq[Time]]

# --- sessions -----------------------------------------------------------------

proc expired(st: State, s: Session, now: Time): bool =
  now - s.seen > initDuration(minutes = st.options.sessionMinutes) or
    now - s.created > initDuration(hours = absoluteHours)

proc drop(st: State, s: Session) =
  st.app.sessions.del(s.id)
  asyncCheck s.closeAll()

proc cookieValue(req: Request): string = req.cookies[cookieName]

proc find(st: State, req: Request): Session =
  let id = cookieValue(req)
  if id.len == 0 or id notin st.app.sessions: return nil
  result = st.app.sessions[id]
  if st.expired(result, getTime()):
    st.drop(result)
    return nil

proc setCookie(st: State, res: Response, id: string) =
  res.cookie(cookieName, id, httpOnly = true, secure = st.options.secureCookie, sameSite = "Strict")

proc makeRoom(st: State) =
  if st.app.sessions.len < maxSessions: return
  var idle: seq[Session]
  for s in st.app.sessions.values:
    if not s.connected: idle.add s
  idle.sort(proc (a, b: Session): int = cmp(a.seen, b.seen))
  for i in 0 ..< min(idle.len, 50): st.drop(idle[i])
  if st.app.sessions.len >= maxSessions: raise apiError("too many sessions; try again later", 503)

proc newSession(st: State, res: Response): Session =
  st.makeRoom()
  let now = getTime()
  result = Session(id: token(), csrf: token(), authed: st.options.password.len == 0,
                   created: now, seen: now)
  st.app.sessions[result.id] = result
  st.setCookie(res, result.id)

proc rotate(st: State, s: Session, res: Response) =
  ## A new identifier whenever the session gains privileges.
  st.app.sessions.del(s.id)
  s.id = token()
  s.csrf = token()
  s.created = getTime()
  st.app.sessions[s.id] = s
  st.setCookie(res, s.id)

proc sweeper(st: State) {.async.} =
  while true:
    await sleepAsync(30_000)
    let now = getTime()
    var old: seq[Session]
    for s in st.app.sessions.values:
      if s.running.len > 0: s.seen = now
      elif st.expired(s, now) or (not s.connected and now - s.seen > initDuration(minutes = 10)):
        old.add s
    for s in old: st.drop(s)
    var quiet: seq[string]
    for ip, times in st.failures:
      if times.len == 0 or now - times[^1] > initDuration(minutes = 1): quiet.add ip
    for ip in quiet: st.failures.del(ip)

proc throttle(st: State, ip: string) =
  let now = getTime()
  var recent: seq[Time]
  for t in st.failures.getOrDefault(ip):
    if now - t < initDuration(minutes = 1): recent.add t
  st.failures[ip] = recent
  if recent.len >= maxFailures:
    raise apiError("too many failed attempts; wait a minute and try again", 429)

proc failed(st: State, ip: string) =
  st.failures.mgetOrPut(ip, @[]).add getTime()

# --- request checks -----------------------------------------------------------

proc hostName(header: string): string =
  var h = header.strip.toLowerAscii
  if h.startsWith("["):
    let e = h.find(']')
    return if e > 0: h[1 ..< e] else: h
  let colon = h.rfind(':')
  if colon >= 0: h = h[0 ..< colon]
  h

proc hostAllowed(st: State, header: string): bool =
  ## Stops a hostile web page from reaching a local Admiral by DNS rebinding.
  let h = hostName(header)
  if h in st.options.allowHosts or header.toLowerAscii in st.options.allowHosts: return true
  if isLoopback(st.options.host):
    return h in ["localhost", "127.0.0.1", "::1", st.options.host]
  st.options.allowHosts.len == 0

proc checked(st: State, req: Request, token: string): Session =
  result = st.find(req)
  if result == nil: raise apiError("your session has ended; sign in again", 401)
  if token.len == 0 or not constantEquals(token, result.csrf):
    raise apiError("this request is missing a valid token; reload the page", 403)
  result.seen = getTime()

proc signedIn(s: Session) =
  if not s.authed: raise apiError("sign in to Admiral first", 401)

# --- connecting ---------------------------------------------------------------

proc describe(st: State, s: Session): JsonNode =
  result = %*{"version": version, "passwordRequired": st.options.password.len > 0,
              "authed": s.authed, "connected": s.connected, "csrf": s.csrf,
              "readOnly": st.options.readOnly, "theme": st.options.theme,
              "maxUploadMb": st.options.maxUploadMb, "maxRows": st.options.maxRows,
              "idleMinutes": st.options.sessionMinutes}
  if s.authed:
    var presets = newJArray()
    for p in st.options.presets:
      presets.add %*{"name": p.name, "kind": $p.config.kind, "address": p.config.endpoint,
                     "user": p.config.user, "database": p.config.database}
    result["presets"] = presets
  if s.connected:
    result["server"] = %*{"driver": (if s.isPg: "postgres" else: "mysql"),
      "kind": $s.serverKind, "version": s.serverVersion, "user": s.config.user,
      "address": s.config.endpoint, "database": s.config.database}

proc requestedConfig(st: State, c: Ctx): Config =
  let preset = c.str("preset")
  if preset.len > 0:
    for p in st.options.presets:
      if p.name == preset:
        result = p.config
        return
    raise apiError("there is no preset called " & preset)
  let driver = c.need("driver").toLowerAscii
  let kind = case driver
    of "postgres", "postgresql": dkPostgres
    of "mysql": dkMySql
    of "mariadb": dkMariaDb
    else: raise apiError("driver must be postgres, mysql or mariadb")
  result = defaultConfig(kind)
  let sslmode = c.str("sslmode")
  if sslmode.len > 0:
    if sslmode notin ["disable", "prefer", "require", "verify-ca", "verify-full"]:
      raise apiError("unknown SSL mode")
    result.sslMode = parseConfig("postgres://localhost/x?sslmode=" & sslmode).sslMode
  let host = c.str("host", "127.0.0.1").strip
  if host.len > 0 and (host[0] == '/'):
    result.unixSocket = host
  elif host.len > 0:
    result.host = host
  let port = c.num("port", result.port)
  if port < 1 or port > 65535: raise apiError("the port must be between 1 and 65535")
  result.port = port
  result.user = c.str("user", result.user)
  result.password = c.str("password")
  result.database = c.str("database")
  if st.options.allowServers.len > 0:
    let h = host.toLowerAscii
    if h notin st.options.allowServers and (h & ":" & $port) notin st.options.allowServers:
      raise apiError("this Admiral only connects to: " & st.options.allowServers.join(", "), 403)

proc connectServer(st: State, c: Ctx, res: Response) {.async.} =
  var cfg = st.requestedConfig(c)
  let database = c.str("database")
  if database.len > 0: cfg.database = database
  if cfg.kind == dkPostgres and cfg.database.len == 0: cfg.database = "postgres"
  cfg.queryTimeoutMs = st.options.queryTimeout * 1000
  cfg.applicationName = "admiral"
  let s = c.s
  await s.closeAll()
  # One probe connection first: its error is the one worth showing.
  let probe = await connect(cfg)
  var versionText, mode = ""
  try:
    if cfg.kind == dkPostgres:
      let r = await probe.run("SELECT current_setting('server_version')")
      versionText = r[0].text(0)
    else:
      let r = await probe.run("SELECT VERSION(), @@sql_mode")
      versionText = r[0].text(0)
      mode = r[0].text(1)
  finally:
    await probe.close()
  s.config = cfg
  s.serverKind =
    if cfg.kind == dkPostgres: dkPostgres
    elif "mariadb" in versionText.toLowerAscii: dkMariaDb
    else: dkMySql
  s.serverVersion = versionText
  s.noBackslash = "NO_BACKSLASH_ESCAPES" in mode
  s.connected = true
  st.rotate(s, res)

# --- the JSON API ---------------------------------------------------------------

const changing = ["createDatabase", "dropDatabase", "renameDatabase", "schemaAction",
  "tableAction", "indexAction", "update", "insert", "delete", "userAction", "grant",
  "saveObject", "dropObject", "toggleTrigger", "kill", "import-sql", "import-csv"]

proc dispatch(c: Ctx, name: string): Future[JsonNode] {.async.} =
  if c.app.options.readOnly and name in changing:
    raise apiError("Admiral is running in read-only mode", 403)
  if not c.s.connected: raise apiError("not connected to a database server", 409)
  case name
  of "serverInfo": return await c.serverInfo()
  of "databases": return await c.databases()
  of "schemas": return await c.schemas()
  of "tables": return await c.tableList()
  of "structure": return await c.structure()
  of "relations": return await c.relations()
  of "completion": return await c.completion()
  of "browse": return await c.browse()
  of "cell": return await c.cell()
  of "update": return await c.update()
  of "insert": return await c.insert()
  of "delete": return await c.delete()
  of "generate": return await c.generate()
  of "run": return await c.run()
  of "cancel": return await c.cancel()
  of "createDatabase": return await c.createDatabase()
  of "dropDatabase": return await c.dropDatabase()
  of "renameDatabase": return await c.renameDatabase()
  of "schemaAction": return await c.schemaAction()
  of "tableAction": return await c.tableAction()
  of "indexAction": return await c.indexAction()
  of "ddl": return await c.ddl()
  of "users": return await c.users()
  of "userAction": return await c.userAction()
  of "privileges": return await c.privileges()
  of "grant": return await c.grant()
  of "objects": return await c.objects()
  of "definition": return await c.definition()
  of "saveObject": return await c.saveObject()
  of "dropObject": return await c.dropObject()
  of "toggleTrigger": return await c.toggleTrigger()
  of "processes": return await c.processes()
  of "kill": return await c.kill()
  of "variables": return await c.variables()
  of "import-sql": return await c.importSql()
  of "import-csv": return await c.importCsv()
  else: raise apiError("unknown API call", 404)

proc parseArgs(text: string): JsonNode =
  if text.strip.len == 0: return newJObject()
  try: result = parseJson(text)
  except CatchableError: raise apiError("the request is not valid JSON")
  if result.kind != JObject: raise apiError("the request must be a JSON object")

proc sendError(res: Response, status: int, error: JsonNode) =
  res.status(status)
  res.json(%*{"error": error})

proc handleApi(st: State, req: Request, res: Response, name: string) {.async.} =
  let s = st.checked(req, req.get("x-csrf"))
  var args: JsonNode
  var upload = ""
  if name.startsWith("import-"):
    s.signedIn()
    let f = req.file("file")
    if f == nil: raise apiError("choose a file to import")
    args = parseArgs(req.form["args"])
    upload = f.read()
  else:
    args = parseArgs(req.body)
  let c = Ctx(app: st.app, s: s, args: args, upload: upload)
  case name
  of "login":
    st.throttle(req.ip)
    if st.options.password.len > 0 and not constantEquals(c.str("password"), st.options.password):
      st.failed(req.ip)
      await sleepAsync(400)
      raise apiError("wrong password", 401)
    s.authed = true
    st.rotate(s, res)
    res.json(st.describe(s))
  of "connect":
    s.signedIn()
    st.throttle(req.ip)
    try:
      await st.connectServer(c, res)
    except SqlError as e:
      st.failed(req.ip)
      raise e
    res.json(st.describe(s))
  of "disconnect":
    s.signedIn()
    await s.closeAll()
    st.rotate(s, res)
    res.json(st.describe(s))
  of "logout":
    st.drop(s)
    res.clearCookie(cookieName)
    res.json(%*{"ok": true})
  else:
    s.signedIn()
    let answer = await c.dispatch(name)
    s.seen = getTime()
    res.json(answer)

# --- downloads ------------------------------------------------------------------

proc fileName(parts: varargs[string]): string =
  for p in parts:
    if p.len == 0: continue
    if result.len > 0: result.add '-'
    for ch in p:
      result.add(if ch in Letters + Digits + {'_', '-'}: ch else: '_')
  if result.len > 100: result.setLen 100
  if result.len == 0: result = "export"
  result.add "-" & now().format("yyyyMMdd-HHmmss")

proc attach(res: Response, name, contentType: string) =
  res.contentType(contentType)
  res.set("Content-Disposition", "attachment; filename=\"" & name & "\"")

proc handleDownload(st: State, req: Request, res: Response, kind: string) {.async.} =
  let form = req.form
  let s = st.checked(req, form["csrf"])
  s.signedIn()
  if not s.connected: raise apiError("not connected to a database server", 409)
  let c = Ctx(app: st.app, s: s, args: parseArgs(form["args"]))
  # Keeps the session alive for as long as the download runs.
  let key = "download-" & token(6)
  let emit: Emit = proc (chunk: string): Future[void] {.async, gcsafe.} =
    s.seen = getTime()
    var sent: Future[void]
    # The server runs one event loop on one thread, so nothing here is shared.
    {.cast(gcsafe).}: sent = res.write(chunk)
    await sent
  case kind
  of "dump":
    let o = DumpOptions(structure: c.flag("structure", true), data: c.flag("data", true),
                        dropFirst: c.flag("dropFirst"), tables: c.list("tables"),
                        schema: (if s.isPg: c.str("schema") else: ""))
    if not o.structure and not o.data: raise apiError("choose structure, data or both")
    res.attach(fileName(c.dbArg, o.schema, (if o.tables.len == 1: o.tables[0] else: "")) & ".sql",
               "application/sql; charset=utf-8")
    await c.dumpSql(o, emit)
  of "export":
    let format = c.str("format", "csv")
    if format notin ["csv", "json", "sql"]: raise apiError("format must be csv, json or sql")
    let d = c.str("delimiter", ",")
    if d notin [",", ";", "\t", "|"]: raise apiError("unsupported delimiter")
    let table = c.str("table")
    var sql, target, label: string
    if table.len > 0:
      sql = "SELECT * FROM " & c.tableArg
      target = c.tableArg
      label = table
    else:
      let statements = split(c.need("sql"), not s.isPg)
      if statements.len != 1: raise apiError("select exactly one statement to export")
      if st.options.readOnly: c.checkReadOnly(statements[0].sql)
      sql = statements[0].sql
      target = s.ident("exported_rows")
      label = "query"
    let conn = await c.editorConnection()
    s.running[key] = conn
    try:
      if st.options.readOnly:
        discard await conn.queryRaw(if s.isPg: "BEGIN READ ONLY" else: "START TRANSACTION READ ONLY")
        discard await conn.queryRaw("SELECT 1")
      res.attach(fileName(c.dbArg, label) & "." & format,
        case format
        of "csv": "text/csv; charset=utf-8"
        of "json": "application/json; charset=utf-8"
        else: "application/sql; charset=utf-8")
      await c.exportRows(conn, sql, format, target, d[0], c.flag("formulaSafe", true), emit, true)
    finally:
      s.running.del(key)
      await conn.close()
  else: raise apiError("unknown download", 404)
  if not res.sent: res.send("")

# --- wiring ---------------------------------------------------------------------

proc guard(st: State): Middleware =
  result = proc (req: Request, res: Response, next: Next): Future[void] {.async.} =
    res.set("Content-Security-Policy", "default-src 'self'; img-src 'self' data: blob:; " &
      "style-src 'self'; script-src 'self'; object-src 'none'; base-uri 'none'; " &
      "form-action 'self'; frame-ancestors 'none'")
    res.set("X-Content-Type-Options", "nosniff")
    res.set("X-Frame-Options", "DENY")
    res.set("Referrer-Policy", "no-referrer")
    res.set("Cross-Origin-Opener-Policy", "same-origin")
    res.set("Cache-Control", "no-store")
    if not st.hostAllowed(req.get("host")):
      res.sendError(421, %*{"message": "unknown host name; start Admiral with --allow-host:" &
                                       hostName(req.get("host"))})
      return
    try:
      await next()
    except ApiError as e:
      if res.sent: raise
      let status = (ref ApiError)(e).status
      if req.path.startsWith("/download/"):
        res.status(status).set("Content-Disposition", "inline")
        res.text("Export failed: " & e.msg)
      else:
        res.sendError(status, %*{"message": e.msg})
    except SqlError as e:
      if res.sent: raise
      if req.path.startsWith("/download/"):
        res.status(400).set("Content-Disposition", "inline")
        res.text("Export failed.\n\n" & (ref SqlError)(e).report)
      else:
        res.sendError(400, errorJson((ref SqlError)(e)))

proc uploadGate(st: State): Middleware =
  ## Refuses strangers before their upload is read.
  result = proc (req: Request, res: Response, next: Next): Future[void] {.async.} =
    st.checked(req, req.get("x-csrf")).signedIn()
    if st.options.readOnly: raise apiError("Admiral is running in read-only mode", 403)
    await next()

proc serve*(options: Options) =
  let st = State(options: options, app: core.App(options: options))
  var settings = defaultSettings()
  settings.maxBodySize = 16 * 1024 * 1024
  settings.bodyTimeout = 120_000
  settings.writeTimeout = 120_000
  settings.quiet = true
  let web = newApp(settings)
  if not options.quiet: web.use(logger())
  web.use(st.guard())
  let limit = options.maxUploadMb * 1024 * 1024
  web.use("/api/upload", st.uploadGate())
  web.use("/api/upload", multipart(maxFileSize = limit, maxFiles = 1, maxFields = 4,
                                   maxTotalSize = limit + 256 * 1024))

  web.get("/", proc (req: Request, res: Response) {.async.} =
    if st.find(req) == nil: discard st.newSession(res)
    res.html(indexPage.replace("{{theme}}", options.theme)))
  web.get("/assets/:name", proc (req: Request, res: Response) {.async.} =
    let (body, kind) = asset(req.params["name"])
    if kind.len == 0: res.sendError(404, %*{"message": "not found"})
    else:
      res.contentType(kind)
      res.send(body))
  web.get("/api/session", proc (req: Request, res: Response) {.async.} =
    var s = st.find(req)
    if s == nil: s = st.newSession(res)
    res.json(st.describe(s)))
  web.post("/api/upload/:name", proc (req: Request, res: Response) {.async.} =
    let name = req.params["name"]
    if name notin ["import-sql", "import-csv"]: raise apiError("unknown upload", 404)
    await st.handleApi(req, res, name))
  web.post("/api/:name", proc (req: Request, res: Response) {.async.} =
    let name = req.params["name"]
    if name.startsWith("import-"): raise apiError("send imports to /api/upload", 404)
    await st.handleApi(req, res, name))
  web.post("/download/:kind", proc (req: Request, res: Response) {.async.} =
    await st.handleDownload(req, res, req.params["kind"]))
  web.onStart(proc () {.async.} = asyncCheck st.sweeper())

  var announce: proc () = nil
  if not options.quiet:
    announce = proc () =
      let shown = if ':' in options.host: "[" & options.host & "]" else: options.host
      echo "Admiral " & version & " is at http://" & shown & ":" & $options.port
      if options.password.len == 0:
        echo "No Admiral password set" & (if isLoopback(options.host): " (only this machine can reach it)." else: ".")
      if options.readOnly: echo "Read-only mode."
      stdout.flushFile()
  web.listen(options.port, options.host, workers = 1, callback = announce)
