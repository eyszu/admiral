#!/usr/bin/env python3
"""Drives the web interface in Chromium.

    python3 -I tests/ui_test.py [admiral] [screenshot-dir]

Needs Playwright, and test servers like tests/api_test.py.
"""
import os, subprocess, sys, time, urllib.parse
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from api_test import Client, SERVERS, free_port, connect
from playwright.sync_api import sync_playwright, expect

BIN = sys.argv[1] if len(sys.argv) > 1 else "./admiral"
SHOTS = sys.argv[2] if len(sys.argv) > 2 else "/tmp/admiral-shots"
os.makedirs(SHOTS, exist_ok=True)
DB = "harbor"
passed, failures, problems = 0, [], []

def check(name, cond, detail=""):
    global passed
    if cond: passed += 1
    else: failures.append(name); print("  FAIL", name, str(detail)[:400], flush=True)

def seed(port, t, url):
    c = Client(port); connect(c, url); c.api("login", password="sesame"); connect(c, url)
    c.api("dropDatabase", name=DB, confirm=DB, force=True)
    c.api("createDatabase", name=DB)
    pg = t == "postgres"
    serial = "serial PRIMARY KEY" if pg else "int AUTO_INCREMENT PRIMARY KEY"
    sql = f"""
CREATE TABLE ports (id {serial}, name varchar(80) NOT NULL, country varchar(60));
CREATE TABLE ships (id {serial}, name varchar(80) NOT NULL, port_id int, tonnage numeric(10,1), launched date, notes text,
  FOREIGN KEY (port_id) REFERENCES ports(id));
CREATE TABLE voyages (id {serial}, ship_id int NOT NULL, destination varchar(80), departed date, FOREIGN KEY (ship_id) REFERENCES ships(id));
CREATE VIEW heavy_ships AS SELECT name, tonnage FROM ships WHERE tonnage > 5000;
INSERT INTO ports (name, country) VALUES ('Manila','Philippines'),('Keelung','Taiwan'),('Rotterdam','Netherlands');
INSERT INTO ships (name, port_id, tonnage, launched, notes) VALUES """ + ",".join(
        f"('Vessel {i:03}', {i % 3 + 1}, {1000 + i * 137 % 9000}, '20{i % 20:02}-0{i % 9 + 1}-1{i % 9}', {'NULL' if i % 4 else repr('refit due')})" for i in range(1, 131)) + """;
INSERT INTO voyages (ship_id, destination, departed) VALUES (1,'Busan','2026-01-04'),(2,'Davao','2026-02-11'),(2,'Naha','2026-03-09');"""
    st, j = c.api("run", sql=sql, db=DB)
    check(f"{t} seed", st == 200 and not j["failed"], j)

def drop(port, url):
    c = Client(port); c.session(); c.api("login", password="sesame"); connect(c, url); c.api("login", password="sesame"); connect(c, url)
    c.api("dropDatabase", name=DB, confirm=DB, force=True)

def shot(page, name):
    page.wait_for_timeout(250)
    page.screenshot(path=f"{SHOTS}/{name}.png")

def walk(browser, port, t, url, pictures):
    u = urllib.parse.urlparse(url)
    ctx = browser.new_context(viewport={"width": 1280, "height": 820}, accept_downloads=True)
    page = ctx.new_page()
    page.set_default_timeout(8000)
    page.on("pageerror", lambda e: problems.append(f"{t} page error: {e}"))
    page.on("console", lambda m: m.type == "error" and "Failed to load resource" not in m.text and problems.append(f"{t} console: {m.text}"))
    base = f"http://127.0.0.1:{port}/"
    page.goto(base)
    step = "start"
    try:
        step = "sign in"
        page.get_by_label("Admiral password").fill("sesame")
        page.get_by_role("button", name="Sign in").click()
        step = "connect"
        page.get_by_label("System").select_option(t if t != "postgres" else "postgres")
        page.get_by_label("Server or socket path").fill(u.hostname)
        page.get_by_label("Port").fill(str(u.port))
        page.get_by_label("User").fill(u.username)
        page.get_by_label("Password", exact=True).fill(u.password)
        page.get_by_label("Name").first.fill("Test " + t)
        page.get_by_role("button", name="Save connection").click()
        stored = page.evaluate("localStorage.getItem('admiral.connections')")
        check(f"{t} connection saved without password", "Test " + t in stored and u.password not in stored and "password" not in stored, stored)
        if pictures: shot(page, "01-connect")
        page.get_by_role("button", name="Connect", exact=True).click()
        page.get_by_role("heading", name="Databases").wait_for()
        step = "overview"
        page.get_by_role("main").get_by_role("link", name=DB, exact=True).click()
        page.get_by_role("main").get_by_role("link", name="ships", exact=True).wait_for()
        if pictures: shot(page, "02-overview")
        step = "data"
        page.get_by_role("complementary").get_by_title("ships", exact=True).click()
        page.get_by_text("Page 1 of 3").wait_for()
        page.get_by_role("button", name="Next ›").click(); page.get_by_text("Page 2 of 3").wait_for()
        page.get_by_role("button", name="‹ Previous").click(); page.get_by_text("Page 1 of 3").wait_for()
        page.get_by_role("columnheader").get_by_role("button", name="name", exact=False).first.click()
        page.get_by_role("columnheader").get_by_role("button", name="name ▲").click()
        page.get_by_role("columnheader").get_by_role("button", name="name ▼").wait_for()
        expect(page.locator("tbody tr td:nth-child(3)").first).to_have_text("Vessel 130")
        check(f"{t} sorted descending", True)
        step = "edit cell"
        page.locator("tbody tr").first.locator("td").nth(2).dblclick()
        box = page.get_by_label("New value for name"); box.fill("Zephyr"); box.press("Enter")
        page.get_by_role("cell", name="Zephyr").wait_for(); check(f"{t} cell edited", True)
        step = "filter"
        page.get_by_role("button", name="Filter", exact=True).click()
        page.get_by_label("Column", exact=True).select_option("name")
        page.get_by_label("Operator").select_option("contains")
        page.get_by_label("Value").fill("Zeph")
        page.get_by_role("button", name="Apply filters").click()
        page.get_by_text("1 rows").wait_for(); check(f"{t} filtered", True)
        page.get_by_role("button", name="Remove").click(); page.get_by_text("130 rows").wait_for()
        step = "insert and delete"
        page.get_by_role("button", name="Insert row").click()
        dlg = page.get_by_role("dialog")
        dlg.get_by_label("name", exact=True).fill("AAA new ship")
        dlg.get_by_role("button", name="Insert row").click()
        page.get_by_text("131 rows").wait_for()
        page.get_by_role("columnheader").get_by_role("button", name="name ▼").click()
        page.get_by_role("columnheader").get_by_role("button", name="name", exact=False).first.click()
        page.get_by_role("cell", name="AAA new ship").wait_for()
        page.locator("tbody tr").first.get_by_label("Select row").check()
        step = "generate"
        page.get_by_label("Generate SQL").select_option("update")
        check(f"{t} generated update", "UPDATE" in page.get_by_role("dialog").inner_text())
        page.get_by_role("dialog").get_by_role("button", name="Close").click()
        page.get_by_role("button", name="Delete rows").click()
        page.get_by_role("dialog").get_by_role("button", name="Delete rows").click()
        page.get_by_text("130 rows").wait_for(); check(f"{t} inserted and deleted", True)
        if pictures: shot(page, "03-data")
        step = "export table"
        got = []
        ctx.on("page", lambda p: p.on("download", lambda d: got.append(d)))
        page.on("download", lambda d: got.append(d))
        page.get_by_role("button", name="Export CSV").click()
        for _ in range(50):
            if got: break
            page.wait_for_timeout(100)
        check(f"{t} table CSV downloads", got and "Vessel" in open(got[0].path()).read())
        step = "structure"
        page.get_by_role("main").get_by_role("link", name="Structure").click()
        page.get_by_role("heading", name="Relationship diagram").wait_for()
        page.locator(".diagram svg .edge").first.wait_for(state="attached")
        page.get_by_role("button", name="Create index").click()
        dlg = page.get_by_role("dialog")
        dlg.get_by_label("Name").first.fill("ships_name_idx")
        dlg.get_by_label("Columns, comma separated").fill("name")
        dlg.get_by_role("button", name="Create index").click()
        page.get_by_role("cell", name="ships_name_idx", exact=True).wait_for(); check(f"{t} index created", True)
        if pictures: shot(page, "04-structure")
        step = "definition"
        page.get_by_role("main").get_by_role("link", name="Definition").click()
        page.locator(".codebox .t-k").first.wait_for()
        step = "diagram"
        page.get_by_role("complementary").get_by_role("link", name="Relations").click()
        expect(page.locator(".diagram .edge")).to_have_count(2)
        if pictures: shot(page, "05-relations")
        step = "editor"
        page.get_by_role("complementary").get_by_role("link", name="SQL editor").click()
        area = page.get_by_label("SQL", exact=True)
        page.wait_for_timeout(600)
        area.fill("")
        area.press_sequentially("select s.na")
        area.fill("")
        area.press_sequentially("select * from shi")
        page.locator(".suggest").wait_for()
        page.keyboard.press("Tab")
        check(f"{t} table completed", area.input_value() == "select * from ships", area.input_value())
        area.fill("select s. from ships s")
        area.evaluate("a => a.setSelectionRange(9, 9)")
        area.press_sequentially("ton")
        page.locator(".suggest").wait_for()
        if pictures: shot(page, "06-autocomplete")
        page.keyboard.press("Enter")
        check(f"{t} column completed from alias", area.input_value() == "select s.tonnage from ships s", area.input_value())
        area.fill("select p.name, count(*) as ships, sum(s.tonnage) from ships s join ports p on p.id = s.port_id where s.tonnage > 10 and p.name <> 'a  and b' group by p.name order by 2 desc;")
        page.get_by_role("button", name="Format").click()
        formatted = area.input_value()
        check(f"{t} formatted", "SELECT" in formatted and "\nFROM ships s" in formatted and "\nGROUP BY" in formatted and "'a  and b'" in formatted, formatted)
        area.press("Control+Enter")
        page.get_by_text("1 of 1 statement run").wait_for()
        page.get_by_role("cell", name="Manila").wait_for(); check(f"{t} query results", True)
        if pictures: shot(page, "07-editor")
        area.fill("select 1;\nselect nme from ships;")
        page.get_by_role("button", name="Run", exact=True).click()
        page.get_by_role("alert").wait_for()
        check(f"{t} error shown with line", page.get_by_role("button", name="Go to line 2").count() == 1)
        if pictures: shot(page, "08-error")
        page.get_by_role("button", name="Explain").click(); page.get_by_text("1 of 1 statement run").wait_for()
        page.get_by_role("button", name="History").click()
        check(f"{t} history", page.get_by_role("dialog").locator("article").count() >= 3)
        page.get_by_role("dialog").get_by_role("button", name="Close").click()
        step = "import"
        page.get_by_role("complementary").get_by_role("link", name="Import").click()
        page.get_by_placeholder("…or paste SQL here").fill("INSERT INTO ports (name) VALUES ('Kaohsiung');")
        page.get_by_role("button", name="Run import").click()
        page.get_by_text("1 of 1 statements succeeded").wait_for()
        page.get_by_label("CSV file").set_input_files(files=[{"name": "p.csv", "mimeType": "text/csv", "buffer": b"name,country\nCebu,Philippines\n"}])
        page.get_by_label("Into table").select_option("ports")
        page.get_by_role("button", name="Import CSV").click()
        page.get_by_text("Imported 1 rows into ports").wait_for(); check(f"{t} imports", True)
        step = "export"
        page.get_by_role("complementary").get_by_role("link", name="Export").click()
        before = len(got)
        page.get_by_role("button", name="Download .sql").click()
        for _ in range(50):
            if len(got) > before: break
            page.wait_for_timeout(100)
        check(f"{t} backup downloads", len(got) > before and "INSERT INTO" in open(got[-1].path()).read())
        if pictures: shot(page, "09-export")
        step = "views"
        page.get_by_role("complementary").get_by_role("link", name="Views & code").click()
        page.get_by_role("button", name="Edit").first.click()
        page.get_by_role("dialog").locator("textarea").wait_for()
        page.get_by_role("dialog").get_by_role("button", name="Save changes").click()
        page.get_by_text("Saved", exact=True).wait_for(); check(f"{t} view saved", True)
        step = "users"
        page.get_by_role("complementary").get_by_role("link", name="Users").click()
        page.get_by_role("button", name="Privileges").first.wait_for()
        page.get_by_role("main").locator("tr", has_text="adm").first.get_by_role("button", name="Privileges").click()
        page.get_by_role("dialog").locator("table, .codebox").first.wait_for()
        if pictures: shot(page, "10-privileges")
        page.get_by_role("dialog").get_by_role("button", name="Close").click()
        step = "server"
        page.get_by_role("complementary").get_by_role("link", name="Server").click()
        page.get_by_role("cell", name="Max connections").wait_for()
        for tab in ("Sessions", "Settings"):
            page.get_by_role("main").get_by_role("link", name=tab).click(); page.locator("main table").wait_for()
        step = "create table"
        page.get_by_role("complementary").get_by_role("link", name="Overview").click()
        page.get_by_role("button", name="Create table").click()
        dlg = page.get_by_role("dialog")
        dlg.get_by_label("Table name").fill("crew")
        dlg.get_by_label("Column name").nth(1).fill("full_name")
        dlg.get_by_role("button", name="Create table").click()
        page.get_by_role("complementary").get_by_title("crew", exact=True).wait_for()
        page.get_by_role("cell", name="full_name", exact=True).wait_for(); check(f"{t} table created", True)
        step = "themes"
        page.get_by_role("complementary").get_by_title("ships", exact=True).click()
        page.get_by_text("Page 1 of 3").wait_for()
        for theme in ("light", "dark", "dusk"):
            page.get_by_label("Theme").select_option(theme)
            check(f"{t} theme {theme}", page.evaluate("document.documentElement.dataset.theme") == theme)
            if pictures: shot(page, "theme-" + theme)
        page.reload(); page.get_by_text("Page 1 of 3").wait_for()
        check(f"{t} theme and session survive reload", page.evaluate("document.documentElement.dataset.theme") == "dusk")
        if pictures:
            step = "phone"
            page.set_viewport_size({"width": 390, "height": 800})
            shot(page, "11-phone")
            check("phone has no page scroll", page.evaluate("document.documentElement.scrollWidth") <= 390, page.evaluate("document.documentElement.scrollWidth"))
            page.get_by_role("button", name="Menu").click(); shot(page, "12-phone-menu")
            page.set_viewport_size({"width": 1280, "height": 820})
        step = "disconnect"
        page.get_by_role("button", name="Disconnect").click()
        page.get_by_role("button", name="Connect", exact=True).wait_for(); check(f"{t} disconnected", True)
    except Exception as e:
        failures.append(f"{t} {step}"); print("  FAIL at", step, str(e)[:900], flush=True)
        page.screenshot(path=f"{SHOTS}/fail-{t}.png")
    ctx.close()

if __name__ == "__main__":
    port = free_port()
    server = subprocess.Popen([BIN, f"--port:{port}", "--password:sesame", "--quiet"])
    time.sleep(0.5)
    try:
        with sync_playwright() as p:
            browser = p.chromium.launch()
            for t, url in SERVERS.items():
                print(t, flush=True)
                seed(port, t, url)
                walk(browser, port, t, url, t == "postgres")
                check(f"{t} server alive", server.poll() is None)
            browser.close()
    finally:
        server.terminate(); server.wait()
    for x in problems[:20]: print("  ", x)
    print(f"{passed} passed, {len(failures)} failed, {len(problems)} browser errors")
    sys.exit(1 if failures or problems else 0)
