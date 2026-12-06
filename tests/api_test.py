#!/usr/bin/env python3
"""End-to-end tests of the Admiral HTTP API against real servers.

    python3 -I tests/api_test.py [path/to/admiral]

Servers are taken from ADMIRAL_TEST_PG, ADMIRAL_TEST_MARIADB and
ADMIRAL_TEST_MYSQL (URLs of an account that may create databases and users).
"""
import http.cookiejar, json, os, subprocess, sys, time, urllib.parse, urllib.request, uuid, socket

BIN = sys.argv[1] if len(sys.argv) > 1 else "./admiral"
SERVERS = {
    "postgres": os.environ.get("ADMIRAL_TEST_PG", "postgres://adm:admpw@127.0.0.1:5433/postgres"),
    "mariadb": os.environ.get("ADMIRAL_TEST_MARIADB", "mariadb://adm:admpw@127.0.0.1:3307/"),
    "mysql": os.environ.get("ADMIRAL_TEST_MYSQL", "mysql://adm:admpw@127.0.0.1:3308/"),
}
passed, failures = 0, []

def check(name, cond, detail=""):
    global passed
    if cond: passed += 1
    else:
        failures.append(name)
        print("  FAIL", name, str(detail)[:700])

class Client:
    def __init__(self, port):
        self.base = f"http://127.0.0.1:{port}"
        self.jar = http.cookiejar.CookieJar()
        self.o = urllib.request.build_opener(urllib.request.ProxyHandler({}), urllib.request.HTTPCookieProcessor(self.jar))
        self.csrf = ""
    def raw(self, path, data=None, headers={}):
        req = urllib.request.Request(self.base + path, data=data, headers=headers)
        try:
            r = self.o.open(req, timeout=90)
            return r.status, r.read(), r.headers
        except urllib.error.HTTPError as e:
            return e.code, e.read(), e.headers
    def session(self):
        s = json.loads(self.raw("/api/session")[1]); self.csrf = s["csrf"]; return s
    def api(self, name, /, **args):
        st, body, _ = self.raw("/api/" + name, json.dumps(args).encode(), {"X-CSRF": self.csrf, "Content-Type": "application/json"})
        j = json.loads(body)
        if "csrf" in j: self.csrf = j["csrf"]
        return st, j
    def ok(self, label, call, /, **args):
        st, j = self.api(call, **args)
        check(f"{label}", st == 200, f"{call} {st} {j}")
        return j if st == 200 else {}
    def upload(self, kind, content, args):
        b = uuid.uuid4().hex
        body = (f'--{b}\r\nContent-Disposition: form-data; name="args"\r\n\r\n{json.dumps(args)}\r\n'
                f'--{b}\r\nContent-Disposition: form-data; name="file"; filename="x"\r\nContent-Type: text/plain\r\n\r\n').encode() + content + f"\r\n--{b}--\r\n".encode()
        st, r, _ = self.raw("/api/upload/" + kind, body, {"X-CSRF": self.csrf, "Content-Type": "multipart/form-data; boundary=" + b})
        return st, json.loads(r)
    def download(self, kind, args):
        body = urllib.parse.urlencode({"csrf": self.csrf, "args": json.dumps(args)}).encode()
        return self.raw("/download/" + kind, body, {"Content-Type": "application/x-www-form-urlencoded"})

def free_port():
    s = socket.socket(); s.bind(("127.0.0.1", 0)); p = s.getsockname()[1]; s.close(); return p

def start(*args):
    port = free_port()
    p = subprocess.Popen([BIN, f"--port:{port}", "--quiet", *args])
    for _ in range(100):
        try: socket.create_connection(("127.0.0.1", port), 0.2).close(); return p, port
        except OSError: time.sleep(0.05)
    raise SystemExit("admiral did not start")

def connect(c, url, **over):
    u = urllib.parse.urlparse(url)
    c.session()
    args = dict(driver=u.scheme, host=u.hostname, port=u.port, user=u.username, password=u.password, database=u.path.strip("/"))
    args.update(over)
    return c.api("connect", **args)

def run_sql(c, t, sql, **kw):
    j = c.ok(f"{t} run {sql[:50]!r}", "run", sql=sql, **kw)
    for r in j.get("results", []):
        if not r["ok"]: check(f"{t} statement {r['sql'][:60]!r}", False, r["error"]["report"])
    return j

def scalar(c, t, sql, **kw):
    return run_sql(c, t, sql, **kw)["results"][-1]["rows"][0][0]

def security(port):
    c = Client(port)
    st, _, h = c.raw("/")
    check("page served", st == 200 and "default-src 'self'" in h["Content-Security-Policy"])
    st, _, h = c.raw("/api/session")
    for a in ("app.css", "app.js", "util.js", "grid.js", "editor.js", "views.js", "icon.svg"):
        check("asset " + a, c.raw("/assets/" + a)[0] == 200)
    check("unknown asset", c.raw("/assets/nope")[0] == 404)
    s = c.session()
    check("starts signed out", s["authed"] is False and s["passwordRequired"] and "presets" not in s)
    tok = c.csrf; c.csrf = "x"
    check("csrf required", c.api("login", password="sesame")[0] == 403)
    c.csrf = tok
    check("must sign in", c.api("connect", driver="postgres")[0] == 401)
    check("upload needs sign in", c.upload("import-sql", b"select 1", {})[0] == 401)
    before = [k.value for k in c.jar]
    check("wrong password", c.api("login", password="nope")[0] == 401)
    st, j = c.api("login", password="sesame")
    check("login", st == 200 and j["authed"], j)
    check("session id rotates", [k.value for k in c.jar] != before)
    check("not connected", c.api("databases")[0] == 409)
    st, _, _ = c.raw("/api/session", headers={"Host": "evil.example"})
    check("foreign host refused", st == 421, st)
    st, j = c.api("connect", driver="postgres", host="127.0.0.1", port=5433, user="adm", password="wrong-secret")
    check("bad db password", st == 400 and "wrong-secret" not in json.dumps(j), j)
    st, j = c.api("connect", preset="local")
    check("preset connects", st == 200 and j["connected"], j)
    check("preset hides password", "admpw" not in json.dumps(j), j)
    c.ok("disconnect", "disconnect")
    check("disconnected", c.api("databases")[0] == 409)
    c.ok("logout", "logout")
    check("session gone", c.api("databases")[0] == 401)
    c.session()
    codes = [c.api("login", password="bad%d" % i)[0] for i in range(14)]
    check("sign-in is rate limited", 429 in codes, codes)

def suite(c, t, url):
    pg = t == "postgres"
    st, j = connect(c, url)
    check(f"{t} connect", st == 200 and j["connected"], j)
    if st != 200: return
    db, db2 = "adm_e2e", "adm_e2e_copy"
    for n in (db, db2, "adm_e2e_new"):
        c.api("dropDatabase", name=n, confirm=n, force=True)
    c.ok(f"{t} serverInfo", "serverInfo"); c.ok(f"{t} variables", "variables"); c.ok(f"{t} processes", "processes")
    c.ok(f"{t} createDatabase", "createDatabase", name=db)
    check(f"{t} db listed", db in [d["name"] for d in c.ok(f"{t} databases", "databases").get("databases", [])])
    k = dict(db=db)
    if pg:
        script = """
CREATE TABLE authors (id serial PRIMARY KEY, name text NOT NULL, born date);
CREATE TABLE books (id int GENERATED ALWAYS AS IDENTITY PRIMARY KEY, author_id int REFERENCES authors(id), title text NOT NULL,
  price numeric(10,2), tags text[], meta jsonb, cover bytea, big bigint);
CREATE TABLE loose (a int, b text);
CREATE VIEW cheap AS SELECT title FROM books WHERE price < 10;
CREATE FUNCTION add_one(i int) RETURNS int LANGUAGE sql AS $$ SELECT i + 1 $$;
CREATE FUNCTION noop() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RETURN NEW; END $$;
CREATE TRIGGER books_noop BEFORE INSERT ON books FOR EACH ROW EXECUTE FUNCTION noop();
"""
    else:
        script = """
CREATE TABLE authors (id int AUTO_INCREMENT PRIMARY KEY, name varchar(100) NOT NULL, born date);
CREATE TABLE books (id int AUTO_INCREMENT PRIMARY KEY, author_id int, title varchar(200) NOT NULL,
  price decimal(10,2), meta json, cover blob, big bigint, FOREIGN KEY (author_id) REFERENCES authors(id));
CREATE TABLE loose (a int, b text);
CREATE VIEW cheap AS SELECT title FROM books WHERE price < 10;
DELIMITER //
CREATE FUNCTION add_one(i int) RETURNS int DETERMINISTIC BEGIN RETURN i + 1; END//
CREATE TRIGGER books_noop BEFORE INSERT ON books FOR EACH ROW BEGIN SET NEW.title = NEW.title; END//
DELIMITER ;
"""
    run_sql(c, t, script, **k)
    run_sql(c, t, "INSERT INTO authors (name, born) VALUES ('Ana O''Hara', '1990-05-01'), ('Bo \\\\ slash; semi', NULL), ('Çé 漢字 😀', '2000-01-01')", **k)
    run_sql(c, t, "INSERT INTO books (author_id, title, price, big) VALUES (1,'One',5.50, 9007199254740993), (2,'Two',15.00, 2), (3,'Three',NULL, NULL)", **k)
    if pg: run_sql(c, t, "UPDATE books SET tags = '{a,\"b c\"}', meta = '{\"x\":1}', cover = '\\x00ff10' WHERE id = 1; INSERT INTO loose VALUES (1,'x'),(1,'x')", **k)
    else: run_sql(c, t, "UPDATE books SET meta = '{\"x\":1}', cover = X'00ff10' WHERE id = 1; INSERT INTO loose VALUES (1,'x'),(1,'x')", **k)
    if pg: c.ok(f"{t} schemas", "schemas", **k)
    names = [x["name"] for x in c.ok(f"{t} tables", "tables", **k).get("tables", [])]
    check(f"{t} table list", {"authors", "books", "loose", "cheap"} <= set(names), names)
    s = c.ok(f"{t} structure", "structure", table="books", **k)
    check(f"{t} structure parts", len(s.get("columns", [])) >= 7 and s.get("foreignKeys") and s.get("indexes") and s.get("triggers"), s)
    c.ok(f"{t} relations", "relations", **k); c.ok(f"{t} completion", "completion", **k)
    b = c.ok(f"{t} browse", "browse", table="books", sort="title", dir="desc", size=2, **k)
    check(f"{t} browse sorted/paged", b.get("total") == 3 and [r[2] for r in b["rows"]] == ["Two", "Three"] and b["editable"], b)
    b = c.ok(f"{t} browse filter", "browse", table="books", filters=[{"column": "title", "op": "contains", "value": "hre"}], **k)
    check(f"{t} filtered", b.get("total") == 1, b)
    b = c.ok(f"{t} browse page", "browse", table="books", sort="id", **k)
    key = b["keys"][0]
    check(f"{t} big int exact", b["rows"][0][[x["name"] for x in b["columns"]].index("big")] == "9007199254740993", b["rows"][0])
    c.ok(f"{t} update cell", "update", table="books", column="title", value="Uno's \\ ?", key=key, **k)
    v = c.ok(f"{t} cell", "cell", table="books", column="title", key=key, **k)
    check(f"{t} cell value", v.get("value") == "Uno's \\ ?", v)
    c.ok(f"{t} set null", "update", table="books", column="price", value=None, key=key, **k)
    st, j = c.api("update", table="books", column="price", value="abc", key=key, **k)
    check(f"{t} bad value is explained", st == 400 and j["error"]["message"], j)
    c.ok(f"{t} insert row", "insert", table="books", values={"author_id": "1", "title": "Four", "price": "1.25"}, **k)
    for kind in ("insert", "update", "delete", "select"):
        g = c.ok(f"{t} generate {kind}", "generate", table="books", kind=kind, keys=[key], **k)
        check(f"{t} generated {kind}", g.get("sql", "").lower().startswith(kind), g)
        c.ok(f"{t} template {kind}", "generate", table="books", kind=kind, **k)
    b = c.ok(f"{t} browse again", "browse", table="books", sort="id", **k)
    c.ok(f"{t} delete row", "delete", table="books", keys=[b["keys"][-1]], **k)
    lo = c.ok(f"{t} loose", "browse", table="loose", **k)
    if pg:
        check("pg ctid editing", lo.get("editable"), lo)
        c.ok("pg ctid update", "update", table="loose", column="b", value="y", key=lo["keys"][0], **k)
    else: check(f"{t} keyless not editable", lo.get("editable") is False, lo)
    # editor
    j = c.ok(f"{t} error run", "run", sql="SELECT 1;\nSELECT nme FROM authors;\nSELECT 2", **k)
    r = j["results"]
    check(f"{t} error located", len(r) == 2 and not r[1]["ok"] and r[1]["error"]["line"] == 2, r)
    j = c.ok(f"{t} continue", "run", sql="SELECT nope; SELECT 2", continueOnError=True, **k)
    check(f"{t} continued", j.get("ran") == 2 and j.get("failed") == 1, j)
    j = run_sql(c, t, "SELECT * FROM authors WHERE name LIKE '%?%' OR 1=1", **k)
    check(f"{t} literal question mark", len(j["results"][0]["rows"]) == 3, j)
    # structure changes
    c.ok(f"{t} create table", "tableAction", action="create", table="made", columns=[
        {"name": "id", "type": "int", "primary": True, "autoIncrement": True}, {"name": "label", "type": "varchar(50)", "nullable": True, "default": "'n/a'"}], **k)
    c.ok(f"{t} add column", "tableAction", action="addColumn", table="made", column={"name": "ref", "type": "int", "nullable": True}, **k)
    c.ok(f"{t} rename column", "tableAction", action="renameColumn", table="made", name="label", newName="title", **k)
    c.ok(f"{t} add fk", "tableAction", action="addForeignKey", table="made", columns=["ref"], refTable="authors", refColumns=["id"], name="made_ref_fk", onDelete="cascade", **k)
    c.ok(f"{t} drop fk", "tableAction", action="dropForeignKey", table="made", name="made_ref_fk", **k)
    c.ok(f"{t} create index", "indexAction", action="create", table="made", index={"name": "made_title", "columns": ["title"]}, **k)
    c.ok(f"{t} modify index", "indexAction", action="replace", table="made", name="made_title", index={"name": "made_title2", "columns": ["title", "ref"], "unique": True}, **k)
    c.ok(f"{t} drop index", "indexAction", action="drop", table="made", name="made_title2", **k)
    check(f"{t} injection refused", c.api("tableAction", action="addColumn", table="made", column={"name": "z", "type": "int; DROP TABLE authors"}, **k)[0] == 400)
    c.ok(f"{t} rename table", "tableAction", action="rename", table="made", newName="made2", **k)
    c.ok(f"{t} truncate", "tableAction", action="truncate", table="made2", **k)
    c.ok(f"{t} drop table", "tableAction", action="drop", table="made2", **k)
    d = c.ok(f"{t} ddl db", "ddl", **k); check(f"{t} ddl text", "CREATE TABLE" in d.get("sql", ""), d)
    c.ok(f"{t} ddl table", "ddl", table="books", **k)
    # objects
    for kind, typ in (("views", "view"), ("routines", "function"), ("triggers", "trigger")):
        objs = c.ok(f"{t} objects {kind}", "objects", kind=kind, **k).get("objects", [])
        want = {"views": "cheap", "routines": "add_one", "triggers": "books_noop"}[kind]
        o = next((o for o in objs if o["name"] == want), None)
        check(f"{t} {want} listed", o is not None, objs)
        if not o: continue
        a = dict(type=typ, name=want, id=o.get("id", ""), table=o.get("table", ""), **k)
        df = c.ok(f"{t} definition {typ}", "definition", **a)
        if df: c.ok(f"{t} replace {typ}", "saveObject", sql=df["definition"], replace=True, **a)
    if not pg:
        st, j = c.api("saveObject", sql="CREATE VIEW cheap AS SELECT nothing FROM nowhere", replace=True, type="view", name="cheap", **k)
        check(f"{t} failed replace restores", st == 400 and "restored" in j["error"]["report"], j)
        run_sql(c, t, "SELECT * FROM cheap", **k)
    # export
    st, body, h = c.download("export", dict(table="authors", format="csv", **k))
    check(f"{t} csv export", st == 200 and b"Ana O'Hara" in body and "attachment" in h["Content-Disposition"], body)
    csv = body
    for fmt in ("json", "sql"):
        st, body, _ = c.download("export", dict(sql="SELECT id, name FROM authors ORDER BY id", format=fmt, **k))
        check(f"{t} {fmt} export", st == 200 and b"Ana" in body, body)
        if fmt == "json": check(f"{t} json parses", len(json.loads(body)) == 3, body)
    st, body, _ = c.download("export", dict(sql="SELECT bad_col FROM authors", format="csv", **k))
    check(f"{t} export error", st == 400 and b"bad_col" in body, (st, body))
    st, dumped, _ = c.download("dump", dict(**k))
    check(f"{t} dump", st == 200 and b"Export complete" in dumped, (st, dumped[-600:]))
    st, structure, _ = c.download("dump", dict(data=False, **k))
    check(f"{t} structure only", st == 200 and b"INSERT INTO" not in structure and b"CREATE TABLE" in structure, structure[:300])
    st, one, _ = c.download("dump", dict(tables=["authors"], **k))
    check(f"{t} table dump", st == 200 and b"authors" in one and b"CREATE VIEW" not in one, one[:600])
    # restore into an empty database and compare
    c.ok(f"{t} create copy", "createDatabase", name=db2)
    st, j = c.upload("import-sql", dumped, dict(db=db2))
    check(f"{t} restore", st == 200 and j.get("failed") == 0, j)
    for q in ("SELECT * FROM authors ORDER BY id", "SELECT * FROM books ORDER BY id", "SELECT * FROM loose ORDER BY a, b", "SELECT * FROM cheap", "SELECT add_one(41)"):
        a = run_sql(c, t, q, db=db)["results"][0].get("rows"); z = run_sql(c, t, q, db=db2)["results"][0].get("rows")
        check(f"{t} restored equal: {q}", a == z, (a, z))
    run_sql(c, t, "INSERT INTO authors (name) VALUES ('after restore')", db=db2)
    run_sql(c, t, "INSERT INTO books (title) VALUES ('after restore')", db=db2)
    st, dumped2, _ = c.download("dump", dict(dropFirst=True, db=db2))
    st, j = c.upload("import-sql", dumped2, dict(db=db2))
    check(f"{t} restore over existing with drop", st == 200 and j.get("failed") == 0, j)
    st, j = c.upload("import-sql", b"CREATE TABLE tx1 (a int);\nINSERT INTO nope VALUES (1);", dict(db=db2, transaction=True))
    check(f"{t} import error line", st == 200 and j["errors"][0]["line"] == 2, j)
    if pg: check("pg import rolled back", j["rolledBack"] and "tx1" not in [x["name"] for x in c.api("tables", db=db2)[1]["tables"]], j)
    # CSV
    st, j = c.upload("import-csv", b'\xef\xbb\xbfid,name,born\r\n10,"Multi\nline, ""q""",\r\n11,Dee,2001-02-03\r\n', dict(table="authors", **k))
    check(f"{t} csv import", st == 200 and j.get("rows") == 2, j)
    check(f"{t} csv null", scalar(c, t, "SELECT COUNT(*) FROM authors WHERE id = 10 AND born IS NULL", **k) in (1, "1"))
    st, j = c.upload("import-csv", b"id,name\n20,ok\n10,dup\n", dict(table="authors", **k))
    check(f"{t} csv error line", st == 400 and "line 3" in j["error"]["message"], j)
    check(f"{t} csv atomic", scalar(c, t, "SELECT COUNT(*) FROM authors WHERE id = 20", **k) in (0, "0"))
    st, j = c.upload("import-csv", b"a;b b\n1;two\n", dict(table="fresh", createTable=True, delimiter=";", **k))
    check(f"{t} csv new table", st == 200 and j.get("rows") == 1, j)
    st, j = c.upload("import-csv", csv, dict(table="authors", truncate=False, **k))
    check(f"{t} csv reimport duplicates refused", st == 400, j)
    # users and privileges
    user = "adm_e2e_user"
    h = {} if pg else {"host": "%"}
    c.api("userAction", action="drop", name=user, confirm=user, **h)
    c.ok(f"{t} create user", "userAction", action="create", name=user, password="p'w\\d-123", login=True, **h)
    check(f"{t} user listed", user in [u["name"] for u in c.ok(f"{t} users", "users").get("users", [])])
    c.ok(f"{t} grant", "grant", name=user, privileges=["SELECT"], scope="table", table="authors", **k, **h)
    pr = c.ok(f"{t} privileges", "privileges", name=user, **k, **h)
    check(f"{t} grant visible", "authors" in json.dumps(pr), pr)
    other = Client(int(c.base.rsplit(":", 1)[1]))
    st, j = connect(other, url, user=user, password="p'w\\d-123", database=db)
    check(f"{t} new user connects", st == 200, j)
    check(f"{t} new user reads", other.api("browse", table="authors", db=db)[0] == 200)
    check(f"{t} new user cannot write", other.api("insert", table="authors", values={"name": "x"}, db=db)[0] == 400)
    other.api("disconnect")
    c.ok(f"{t} password", "userAction", action="password", name=user, password="changed-456", **h)
    c.ok(f"{t} revoke", "grant", name=user, privileges=["SELECT"], scope="table", table="authors", revoke=True, **k, **h)
    st, j = c.api("userAction", action="create", name=user, password="topsecret-zzz", **h)
    check(f"{t} password not echoed", st == 400 and "topsecret-zzz" not in json.dumps(j), j)
    c.ok(f"{t} lock", "userAction", action="lock", name=user, **h)
    c.ok(f"{t} unlock", "userAction", action="unlock", name=user, **h)
    c.ok(f"{t} drop user", "userAction", action="drop", name=user, confirm=user, **h)
    # cancel
    import threading
    out = {}
    sleep = "SELECT pg_sleep(20)" if pg else "SELECT SLEEP(20)"
    th = threading.Thread(target=lambda: out.update(r=c.api("run", sql=sleep, runId="abc", **k)))
    t0 = time.time(); th.start(); time.sleep(0.8)
    c.ok(f"{t} cancel", "cancel", runId="abc"); th.join(30)
    check(f"{t} cancelled quickly", time.time() - t0 < 10, (time.time() - t0, out))
    # databases
    if pg:
        c.ok("pg schema create", "schemaAction", action="create", name="s1", **k)
        c.ok("pg schema rename", "schemaAction", action="rename", name="s1", newName="s2", **k)
        c.ok("pg schema drop", "schemaAction", action="drop", name="s2", confirm="s2", **k)
        c.ok("pg rename db", "renameDatabase", name=db2, newName="adm_e2e_new", force=True)
    else:
        c.ok(f"{t} make plain db", "createDatabase", name=db2 + "x")
        run_sql(c, t, "CREATE TABLE z (a int)", db=db2 + "x")
        c.ok(f"{t} rename db", "renameDatabase", name=db2 + "x", newName="adm_e2e_new")
        st, j = c.api("renameDatabase", name=db2, newName="adm_e2e_new2")
        check(f"{t} unsafe rename refused", st == 400, j)
        c.ok(f"{t} drop copy", "dropDatabase", name=db2, confirm=db2)
    check(f"{t} drop needs confirm", c.api("dropDatabase", name=db, confirm="x")[0] == 400)
    for n in ("adm_e2e_new", db):
        c.ok(f"{t} drop {n}", "dropDatabase", name=n, confirm=n, force=True)

def read_only(url):
    p, port = start("--read-only")
    try:
        c = Client(port); st, j = connect(c, url)
        t = urllib.parse.urlparse(url).scheme + " read-only"
        check(f"{t} connect", st == 200, j)
        check(f"{t} blocks changes", c.api("createDatabase", name="adm_ro")[0] == 403)
        check(f"{t} blocks ddl in editor", c.api("run", sql="CREATE TABLE x(a int)")[0] == 403)
        db = {} if t.startswith("postgres") else {"db": "information_schema"}
        run_sql(c, t, "SELECT 1", **db)
        if t.startswith("postgres"):
            st, j = c.api("run", sql="WITH x AS (CREATE TABLE y(a int)) SELECT 1")
            st, j = c.api("run", sql="EXPLAIN ANALYZE CREATE TABLE ro_t AS SELECT 1")
            # PostgreSQL lets this run, so what matters is that nothing is left behind.
            j = run_sql(c, t, "SELECT count(*) FROM pg_class WHERE relname IN ('ro_t', 'y')")
            check(f"{t} nothing was written", str(j["results"][0]["rows"][0][0]) == "0", j)
        check(f"{t} blocks upload", c.upload("import-sql", b"select 1", {})[0] == 403)
    finally: p.terminate(); p.wait()

if __name__ == "__main__":
    p, port = start("--password:sesame", "--server:local=" + SERVERS["postgres"])
    try: security(port)
    finally: p.terminate(); p.wait()
    p, port = start()
    try:
        for t, url in SERVERS.items():
            n = len(failures); print(t, flush=True)
            c = Client(port)
            try: suite(c, t, url)
            except Exception as e:
                import traceback; traceback.print_exc(); failures.append(t + " crashed")
            check(f"{t} server alive", p.poll() is None)
            print("  failures here:", len(failures) - n, flush=True)
    finally: p.terminate(); p.wait()
    for url in SERVERS.values(): read_only(url)
    print(f"\n{passed} passed, {len(failures)} failed")
    sys.exit(1 if failures else 0)
