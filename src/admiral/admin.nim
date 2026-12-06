## Users, roles, privileges, stored objects and server activity.

import std/[asyncdispatch, json, strutils]
import radiance
import core, meta, splitter, dump

# --- users and roles ----------------------------------------------------------

proc account(c: Ctx, name, host: string): string =
  ## How a user or role is written in a statement.
  if c.s.isPg: c.s.ident(name)
  elif host.len == 0 and c.s.serverKind == dkMariaDb: c.s.literal(name)
  else: c.s.literal(name) & "@" & c.s.literal(if host.len == 0: "%" else: host)

proc secretly(c: Ctx, sql, secret: string) {.async.} =
  ## Runs a statement containing a password without ever echoing it back.
  try:
    discard await c.target.run("SELECT 1")
    let p = c.target
    p.withConnection(conn):
      discard await conn.queryRaw(sql)
  except SqlError as e:
    var message = (ref SqlError)(e).summary
    if secret.len > 0:
      message = message.replace(secret, "********")
      message = message.replace(secret.replace("'", "''"), "********")
    raise apiError(message)

proc users*(c: Ctx): Future[JsonNode] {.async.} =
  if c.s.isPg:
    let r = await c.rows("""SELECT r.rolname::text AS name, '' AS host, r.rolcanlogin AS login, r.rolsuper AS superuser,
      r.rolcreatedb AS createdb, r.rolcreaterole AS createrole, r.rolreplication AS replication,
      r.rolvaliduntil::text AS valid_until,
      (SELECT string_agg(g.rolname, ', ' ORDER BY g.rolname) FROM pg_auth_members m JOIN pg_roles g ON g.oid = m.roleid
        WHERE m.member = r.oid) AS member_of
      FROM pg_roles r WHERE ? OR r.rolname !~ '^pg_' ORDER BY 1""", c.flag("system"))
    return %*{"users": records(r), "limited": false}
  try:
    let maria = c.s.serverKind == dkMariaDb
    let r = await c.rows(
      if maria: "SELECT User AS name, Host AS host, is_role AS role, plugin AS plugin FROM mysql.user ORDER BY 1, 2"
      else: "SELECT User AS name, Host AS host, account_locked AS locked, plugin AS plugin FROM mysql.user ORDER BY 1, 2")
    var list = records(r)
    for u in list:
      u["login"] = %(if maria: u["role"].getStr != "Y" else: u["locked"].getStr != "Y")
    return %*{"users": list, "limited": false}
  except QueryError:
    let r = await c.rows("SELECT CURRENT_USER()")
    let parts = r[0].text(0).rsplit('@', 1)
    return %*{"users": [{"name": parts[0], "host": (if parts.len > 1: parts[1] else: ""), "login": true}],
              "limited": true}

proc roleOptions(c: Ctx): string =
  for (arg, word) in [("login", "LOGIN"), ("superuser", "SUPERUSER"), ("createdb", "CREATEDB"),
                      ("createrole", "CREATEROLE"), ("replication", "REPLICATION")]:
    let n = c.args{arg}
    if n != nil and n.kind == JBool:
      result.add " " & (if n.getBool: "" else: "NO") & word

proc userAction*(c: Ctx): Future[JsonNode] {.async.} =
  let s = c.s
  let action = c.need("action")
  let name = c.need("name")
  let host = c.str("host")
  let password = c.str("password")
  let who = c.account(name, host)
  let isRole = c.flag("isRole")
  case action
  of "create":
    if s.isPg:
      var sql = "CREATE ROLE " & who & " WITH" & c.roleOptions()
      if password.len > 0: sql.add " PASSWORD " & s.literal(password)
      if sql.endsWith(" WITH"): sql = sql[0 ..< sql.len - 5]
      await c.secretly(sql, password)
    elif isRole:
      await c.secretly("CREATE ROLE " & (if s.serverKind == dkMariaDb: s.literal(name) else: who), "")
    else:
      if password.len == 0 and not c.flag("noPassword"):
        raise apiError("set a password, or confirm that the account should have none")
      var sql = "CREATE USER " & who
      if password.len > 0: sql.add " IDENTIFIED BY " & s.literal(password)
      await c.secretly(sql, password)
  of "password":
    if password.len == 0: raise apiError("enter the new password")
    await c.secretly(
      (if s.isPg: "ALTER ROLE " & who & " WITH PASSWORD " & s.literal(password)
       else: "ALTER USER " & who & " IDENTIFIED BY " & s.literal(password)), password)
  of "options":
    if not s.isPg: raise apiError("role options exist only on PostgreSQL")
    let options = c.roleOptions()
    if options.len > 0: await c.secretly("ALTER ROLE " & who & " WITH" & options, "")
  of "lock", "unlock":
    if s.isPg: await c.secretly("ALTER ROLE " & who & (if action == "lock": " NOLOGIN" else: " LOGIN"), "")
    else: await c.secretly("ALTER USER " & who & " ACCOUNT " & action.toUpperAscii, "")
  of "drop":
    if c.str("confirm") != name: raise apiError("type the name to confirm")
    let word = if s.isPg or isRole: "ROLE " else: "USER "
    await c.secretly("DROP " & word & (if isRole and s.serverKind == dkMariaDb: s.literal(name) else: who), "")
  of "grantRole", "revokeRole":
    let role = if s.isPg: s.ident(c.need("role")) else: c.account(c.need("role"), c.str("roleHost"))
    let sql =
      if action == "grantRole": "GRANT " & role & " TO " & who
      else: "REVOKE " & role & " FROM " & who
    await c.secretly(sql, "")
  else: raise apiError("unknown user action")
  return done()

proc privileges*(c: Ctx): Future[JsonNode] {.async.} =
  let name = c.need("name")
  if not c.s.isPg:
    let r = await c.rows("SHOW GRANTS FOR " & c.account(name, c.str("host")))
    var grants = newJArray()
    for row in r:
      var g = row.text(0)
      # Old servers include the password hash.
      let at = g.find(" IDENTIFIED BY PASSWORD ")
      if at >= 0: g = g[0 ..< at]
      grants.add %g
    return %*{"grants": grants}
  let dbs = await c.rows("""SELECT d.datname::text AS database,
    concat_ws(', ', CASE WHEN has_database_privilege(?::name, d.oid, 'CONNECT') THEN 'CONNECT' END,
      CASE WHEN has_database_privilege(?::name, d.oid, 'CREATE') THEN 'CREATE' END,
      CASE WHEN has_database_privilege(?::name, d.oid, 'TEMPORARY') THEN 'TEMPORARY' END) AS privileges
    FROM pg_database d WHERE NOT d.datistemplate ORDER BY 1""", name, name, name)
  let schemas = await c.rows("""SELECT n.nspname::text AS schema,
    concat_ws(', ', CASE WHEN has_schema_privilege(?::name, n.oid, 'USAGE') THEN 'USAGE' END,
      CASE WHEN has_schema_privilege(?::name, n.oid, 'CREATE') THEN 'CREATE' END) AS privileges
    FROM pg_namespace n WHERE n.nspname !~ '^pg_' AND n.nspname <> 'information_schema' ORDER BY 1""", name, name)
  let tables = await c.rows("""SELECT n.nspname::text AS schema, c.relname::text AS table,
    CASE WHEN a.grantee = 0 THEN 'PUBLIC' ELSE 'direct' END AS via,
    string_agg(a.privilege_type, ', ' ORDER BY a.privilege_type) AS privileges
    FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace, LATERAL aclexplode(c.relacl) a
    WHERE (a.grantee = 0 OR a.grantee = (SELECT oid FROM pg_roles WHERE rolname = ?))
      AND n.nspname !~ '^pg_' AND n.nspname <> 'information_schema'
    GROUP BY 1, 2, 3 ORDER BY 1, 2 LIMIT 1000""", name)
  let owned = await c.rows("""SELECT n.nspname::text AS schema, c.relname::text AS table FROM pg_class c
    JOIN pg_namespace n ON n.oid = c.relnamespace WHERE c.relowner = (SELECT oid FROM pg_roles WHERE rolname = ?)
    AND c.relkind IN ('r','v','m','p') ORDER BY 1, 2 LIMIT 1000""", name)
  return %*{"databases": records(dbs), "schemas": records(schemas), "tables": records(tables), "owned": records(owned)}

const allowedPrivileges = ["ALL PRIVILEGES", "SELECT", "INSERT", "UPDATE", "DELETE", "TRUNCATE",
  "REFERENCES", "TRIGGER", "CREATE", "CONNECT", "TEMPORARY", "EXECUTE", "USAGE", "DROP", "ALTER",
  "INDEX", "CREATE VIEW", "SHOW VIEW", "CREATE ROUTINE", "ALTER ROUTINE", "EVENT",
  "CREATE TEMPORARY TABLES", "LOCK TABLES", "PROCESS", "RELOAD", "CREATE USER"]

proc grant*(c: Ctx): Future[JsonNode] {.async.} =
  let s = c.s
  var privileges: seq[string]
  for p in c.list("privileges"):
    let up = p.toUpperAscii
    if up notin allowedPrivileges: raise apiError("unknown privilege " & p)
    privileges.add up
  if privileges.len == 0: raise apiError("choose at least one privilege")
  let scope = c.need("scope")
  var on = ""
  if s.isPg:
    on = case scope
      of "database": "DATABASE " & s.ident(c.dbArg)
      of "schema": "SCHEMA " & s.ident(c.schemaArg)
      of "table": "TABLE " & c.tableArg
      of "allTables": "ALL TABLES IN SCHEMA " & s.ident(c.schemaArg)
      else: raise apiError("unknown scope")
  else:
    on = case scope
      of "global": "*.*"
      of "database": s.ident(c.dbArg) & ".*"
      of "table": c.tableArg
      else: raise apiError("unknown scope")
  let name = c.need("name")
  let who = if s.isPg and name == "PUBLIC": "PUBLIC" else: c.account(name, c.str("host"))
  let revoke = c.flag("revoke")
  var sql = (if revoke: "REVOKE " else: "GRANT ") & privileges.join(", ") & " ON " & on &
            (if revoke: " FROM " else: " TO ") & who
  if not revoke and c.flag("withGrant"): sql.add " WITH GRANT OPTION"
  discard await c.target.run("SELECT 1")
  await c.execSql(@[sql])
  return done(%*{"sql": sql})

# --- views, routines, triggers --------------------------------------------------

proc objects*(c: Ctx): Future[JsonNode] {.async.} =
  let kind = c.need("kind")
  let schema = c.schemaArg
  var r: ResultSet
  if c.s.isPg:
    r = case kind
      of "views": await c.rows("""SELECT c.relname::text AS name, c.oid::text AS id,
        CASE c.relkind WHEN 'm' THEN 'materialized view' ELSE 'view' END AS type, pg_get_userbyid(c.relowner)::text AS owner
        FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE n.nspname = ? AND c.relkind IN ('v','m') ORDER BY 1""", schema)
      of "routines": await c.rows("""SELECT p.proname::text AS name, p.oid::text AS id,
        CASE p.prokind WHEN 'p' THEN 'procedure' ELSE 'function' END AS type,
        pg_get_function_identity_arguments(p.oid) AS arguments, pg_get_function_result(p.oid) AS returns, l.lanname::text AS language
        FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace JOIN pg_language l ON l.oid = p.prolang
        WHERE n.nspname = ? AND p.prokind IN ('f','p') ORDER BY 1 LIMIT 2000""", schema)
      of "triggers": await c.rows("""SELECT t.tgname::text AS name, t.oid::text AS id, c.relname::text AS table,
        CASE t.tgenabled WHEN 'D' THEN 'disabled' ELSE 'enabled' END AS status, p.proname::text AS function
        FROM pg_trigger t JOIN pg_class c ON c.oid = t.tgrelid JOIN pg_namespace n ON n.oid = c.relnamespace
        JOIN pg_proc p ON p.oid = t.tgfoid WHERE n.nspname = ? AND NOT t.tgisinternal ORDER BY 3, 1""", schema)
      of "sequences": await c.rows("""SELECT sequencename::text AS name, data_type::text AS type, last_value, increment_by
        FROM pg_sequences WHERE schemaname = ? ORDER BY 1""", schema)
      else: raise apiError("unknown object kind")
  else:
    r = case kind
      of "views": await c.rows("""SELECT TABLE_NAME AS name, 'view' AS type, DEFINER AS owner, IS_UPDATABLE AS updatable
        FROM information_schema.VIEWS WHERE TABLE_SCHEMA = ? ORDER BY 1""", schema)
      of "routines": await c.rows("""SELECT ROUTINE_NAME AS name, LOWER(ROUTINE_TYPE) AS type, DTD_IDENTIFIER AS returns,
        DEFINER AS owner FROM information_schema.ROUTINES WHERE ROUTINE_SCHEMA = ? ORDER BY 1""", schema)
      of "triggers": await c.rows("""SELECT TRIGGER_NAME AS name, EVENT_OBJECT_TABLE AS `table`,
        CONCAT(ACTION_TIMING, ' ', EVENT_MANIPULATION) AS timing
        FROM information_schema.TRIGGERS WHERE TRIGGER_SCHEMA = ? ORDER BY 2, 1""", schema)
      of "events": await c.rows("""SELECT EVENT_NAME AS name, STATUS AS status, EVENT_TYPE AS type
        FROM information_schema.EVENTS WHERE EVENT_SCHEMA = ? ORDER BY 1""", schema)
      else: raise apiError("unknown object kind")
  return %*{"objects": records(r)}

type Object = object
  kind, name, id, table, definition, drop: string

proc lookup(c: Ctx, conn: Connection): Future[Object] {.async.} =
  let s = c.s
  let schema = c.schemaArg
  var o = Object(kind: c.need("type"), name: c.need("name"), id: c.str("id"), table: c.str("table"))
  let qualified = s.qname(schema, o.name)
  if s.isPg:
    case o.kind
    of "view", "materialized view":
      let r = await conn.run("SELECT pg_get_viewdef(?::regclass, true)", @[toSql(qualified)])
      let upper = o.kind.toUpperAscii
      o.definition = (if o.kind == "view": "CREATE OR REPLACE VIEW " else: "CREATE MATERIALIZED VIEW ") &
        qualified & " AS\n" & r[0].text(0).strip(chars = {' ', '\n', ';'}) & ";"
      o.drop = "DROP " & upper & " " & qualified
    of "function", "procedure":
      let r = await conn.run("""SELECT pg_get_functiondef(p.oid), pg_get_function_identity_arguments(p.oid)
        FROM pg_proc p WHERE p.oid = ?::oid""", @[toSql(o.id)])
      if r.len == 0: raise apiError("that routine no longer exists", 404)
      o.definition = r[0].text(0).strip & ";"
      o.drop = "DROP " & o.kind.toUpperAscii & " " & qualified & "(" & r[0].text(1) & ")"
    of "trigger":
      let r = await conn.run("""SELECT pg_get_triggerdef(t.oid, true), c.relname::text FROM pg_trigger t
        JOIN pg_class c ON c.oid = t.tgrelid WHERE t.oid = ?::oid""", @[toSql(o.id)])
      if r.len == 0: raise apiError("that trigger no longer exists", 404)
      o.table = r[0].text(1)
      o.definition = r[0].text(0) & ";"
      o.drop = "DROP TRIGGER " & s.ident(o.name) & " ON " & s.qname(schema, o.table)
    else: raise apiError("unknown object type")
  else:
    if o.kind notin ["view", "function", "procedure", "trigger", "event"]: raise apiError("unknown object type")
    let ddl = await conn.showCreate(o.kind.toUpperAscii, qualified)
    o.definition = withoutDefiner(ddl.sql)
    o.drop = "DROP " & o.kind.toUpperAscii & " " & qualified
  return o

proc definition*(c: Ctx): Future[JsonNode] {.async.} =
  let p = c.target
  var o: Object
  p.withConnection(conn):
    o = await c.lookup(conn)
  return %*{"definition": o.definition, "drop": o.drop, "table": o.table}

proc inDatabase(c: Ctx): Future[Connection] {.async.} =
  var cfg = c.s.config
  cfg.database = c.dbArg
  if c.s.isPg: cfg.searchPath = c.s.ident(c.schemaArg) & ", public"
  return await connect(cfg)

proc statementsOf(c: Ctx, sql: string): seq[string] =
  # A MySQL routine body has semicolons of its own: without DELIMITER the whole
  # text is one statement.
  if not c.s.isPg and "delimiter " notin sql.toLowerAscii:
    var one = sql.strip
    while one.endsWith(";"): one = one[0 ..< one.len - 1].strip
    if one.len > 0: result.add one
  else:
    for st in split(sql, not c.s.isPg): result.add st.sql

proc saveObject*(c: Ctx): Future[JsonNode] {.async.} =
  ## Creates an object, or replaces the one described by `type`, `name`, `id`.
  let statements = c.statementsOf(c.need("sql"))
  if statements.len == 0: raise apiError("write the definition first")
  let replacing = c.flag("replace")
  let conn = await c.inDatabase()
  try:
    var old: Object
    if replacing: old = await c.lookup(conn)
    if c.s.isPg:
      conn.transaction:
        # CREATE OR REPLACE keeps dependants; everything else is dropped first,
        # inside the same transaction.
        if replacing and not statements[0].toLowerAscii.strip.startsWith("create or replace"):
          discard await conn.queryRaw(old.drop)
        elif replacing and old.kind == "trigger":
          discard await conn.queryRaw(old.drop)
        for sql in statements: discard await conn.queryRaw(sql)
    else:
      if replacing: discard await conn.queryRaw(old.drop)
      var failure: ref SqlError
      try:
        for sql in statements: discard await conn.queryRaw(sql)
      except SqlError as e:
        failure = (ref SqlError)(e)
      if failure != nil:
        if replacing:
          try:
            discard await conn.queryRaw(old.definition)
            failure.hint = "The previous definition was restored."
          except SqlError:
            failure.hint = "The previous definition could not be restored. It was:\n" & old.definition
          failure.msg = report(failure)
        raise failure
  finally:
    await conn.close()
  return done()

proc dropObject*(c: Ctx): Future[JsonNode] {.async.} =
  let conn = await c.inDatabase()
  try:
    let o = await c.lookup(conn)
    discard await conn.queryRaw(o.drop)
    return done(%*{"sql": o.drop})
  finally:
    await conn.close()

proc toggleTrigger*(c: Ctx): Future[JsonNode] {.async.} =
  if not c.s.isPg: raise apiError("MySQL and MariaDB cannot disable a trigger; drop it instead")
  let sql = "ALTER TABLE " & c.tableArg & (if c.flag("enable"): " ENABLE" else: " DISABLE") &
            " TRIGGER " & c.s.ident(c.need("name"))
  await c.execSql(@[sql])
  return done()

# --- server activity ------------------------------------------------------------

proc processes*(c: Ctx): Future[JsonNode] {.async.} =
  let r =
    if c.s.isPg:
      await c.pool().query("""SELECT pid AS id, usename::text AS user, datname::text AS database, state,
        date_trunc('second', now() - query_start)::text AS duration, left(query, 300) AS query
        FROM pg_stat_activity WHERE backend_type = 'client backend' ORDER BY query_start DESC NULLS LAST""")
    else:
      await c.pool().query("""SELECT ID AS id, USER AS user, DB AS `database`, COMMAND AS state, TIME AS duration,
        LEFT(INFO, 300) AS query FROM information_schema.PROCESSLIST ORDER BY TIME DESC""")
  return %*{"processes": records(r)}

proc kill*(c: Ctx): Future[JsonNode] {.async.} =
  let id = c.num("id", 0)
  if id <= 0: raise apiError("which session?")
  let queryOnly = c.flag("queryOnly")
  if c.s.isPg:
    discard await c.pool().query(
      (if queryOnly: "SELECT pg_cancel_backend(?)" else: "SELECT pg_terminate_backend(?)"), id)
  else:
    discard await c.pool().run((if queryOnly: "KILL QUERY " else: "KILL ") & $id)
  return done()

proc variables*(c: Ctx): Future[JsonNode] {.async.} =
  let r =
    if c.s.isPg: await c.pool().query("SELECT name, setting AS value, short_desc AS description FROM pg_settings ORDER BY 1")
    else: await c.pool().query("SHOW GLOBAL VARIABLES")
  var list = newJArray()
  for row in r:
    list.add %*{"name": row.text(0), "value": safeText(row.text(1)),
                "description": (if c.s.isPg: row.text(2) else: "")}
  return %*{"variables": list}
