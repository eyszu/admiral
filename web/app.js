// Start-up, sign-in, the connection screen, the frame and navigation.
import { A, h, fill, api, session, call, toast, attempt, errorBox, load, store, keep, button, isPg, link, go, bytes } from "./util.js";
import { tableView, diagramView } from "./grid.js";
import { sqlView, forgetCompletions } from "./editor.js";
import { homeView, databasesView, importView, exportView, objectsView, usersView, serverView } from "./views.js";

const root = document.getElementById("app");
const dark = matchMedia("(prefers-color-scheme: dark)");
const themeChoice = () => store("theme", document.documentElement.dataset.defaultTheme || "auto");
function applyTheme() {
  const t = themeChoice();
  document.documentElement.dataset.theme = ["light", "dark", "dusk"].includes(t) ? t : dark.matches ? "dark" : "light";
}
dark.addEventListener("change", applyTheme);
applyTheme();
const themePicker = () => h("select", { "aria-label": "Theme", value: themeChoice(),
  onchange: e => { keep("theme", e.target.value); applyTheme(); } },
  [["auto", "Auto theme"], ["light", "Light"], ["dark", "Dark"], ["dusk", "Dusk"]].map(([v, t]) => h("option", { value: v }, t)));

const gate = (...kids) => fill(root, h("div", { class: "gate" },
  h("header", {}, h("span", { class: "stripes" }), h("h1", {}, "Admiral"),
    h("div", { class: "muted" }, "Command your PostgreSQL, MySQL and MariaDB databases")),
  kids, themePicker()));

function loginScreen() {
  const password = h("input", { type: "password", autocomplete: "current-password", required: true });
  const out = h("div", {});
  gate(h("form", { class: "panel form", onsubmit: async e => {
    e.preventDefault(); fill(out);
    try { await api("login", { password: password.value }); start(); }
    catch (x) { fill(out, errorBox(x)); }
  } }, h("label", {}, "Admiral password", password), out, h("button", { class: "primary" }, "Sign in")));
  password.focus();
}

function connectScreen() {
  const saved = store("connections", []);
  const f = {
    name: h("input", { placeholder: "Optional, e.g. Staging" }),
    driver: h("select", {}, h("option", { value: "postgres" }, "PostgreSQL"), h("option", { value: "mysql" }, "MySQL"), h("option", { value: "mariadb" }, "MariaDB")),
    host: h("input", { value: "127.0.0.1", spellcheck: "false" }),
    port: h("input", { type: "number", min: 1, max: 65535, value: 5432 }),
    user: h("input", { value: "postgres", autocomplete: "username", spellcheck: "false" }),
    password: h("input", { type: "password", autocomplete: "current-password" }),
    database: h("input", { placeholder: "Optional", spellcheck: "false" }),
    sslmode: h("select", {}, ["prefer", "disable", "require", "verify-ca", "verify-full"].map(m => h("option", { value: m }, m))),
  };
  let editing = -1;
  const defaults = { postgres: [5432, "postgres"], mysql: [3306, "root"], mariadb: [3306, "root"] };
  f.driver.addEventListener("change", () => { [f.port.value, f.user.value] = defaults[f.driver.value]; });
  const out = h("div", {});
  const values = () => ({ driver: f.driver.value, host: f.host.value.trim(), port: Number(f.port.value), user: f.user.value,
    database: f.database.value.trim(), sslmode: f.sslmode.value });
  const label = v => v.name || `${v.user}@${v.host}:${v.port}`;
  function save() {
    const entry = { name: f.name.value.trim(), ...values() };  // never the password
    if (editing >= 0) saved[editing] = entry; else { saved.push(entry); editing = saved.length - 1; }
    keep("connections", saved); list(); toast("Connection saved. The password is not stored.");
  }
  const connectButton = h("button", { class: "primary" }, "Connect");
  async function connect(args) {
    fill(out, h("p", { class: "muted" }, "Connecting…")); connectButton.disabled = true;
    try { await api("connect", args); A.db = ""; A.schema = ""; location.hash = ""; start(); }
    catch (x) { fill(out, errorBox(x)); connectButton.disabled = false; }
  }
  const listBox = h("div", { class: "saved" });
  function list() {
    const presets = (A.info.presets || []).map(p => h("div", { class: "item" },
      h("button", { type: "button", onclick: () => connect({ preset: p.name }) }, p.name,
        h("small", {}, `${p.kind} ${p.user}@${p.address} (server preset)`))));
    const mine = saved.map((c, i) => h("div", { class: "item" },
      h("button", { type: "button", onclick: () => {
        editing = i; f.name.value = c.name; for (const k in values()) f[k].value = c[k] ?? ""; f.password.value = ""; f.password.focus();
      } }, label(c), h("small", {}, `${c.driver} ${c.user}@${c.host}:${c.port}${c.database ? "/" + c.database : ""}`)),
      button("✕", () => { saved.splice(i, 1); editing = -1; keep("connections", saved); list(); }, "danger", "Remove saved connection")));
    fill(listBox, presets, mine, !presets.length && !mine.length ? h("div", { class: "muted" }, "Saved connections appear here.") : null,
      button("New connection", () => { editing = -1; f.name.value = ""; f.password.value = ""; f.database.value = ""; f.name.focus(); }));
  }
  list();
  const field = (text, el) => h("label", {}, text, el);
  gate(h("div", { class: "connect" }, h("section", { class: "panel" }, h("h3", {}, "Connections"), listBox),
    h("form", { class: "panel form", onsubmit: e => { e.preventDefault(); connect({ ...values(), password: f.password.value }); } },
      field("Name", f.name), field("System", f.driver),
      h("div", { class: "pair" }, field("Server or socket path", f.host), field("Port", f.port)),
      field("User", f.user), field("Password", f.password),
      h("div", { class: "pair" }, field("Database", f.database), field("SSL mode", f.sslmode)),
      out, h("div", { class: "actions" }, connectButton, button("Save connection", save),
        A.info.passwordRequired ? button("Sign out", async () => { await attempt(() => api("logout")); start(); }, "link") : null))));
}

// --- the frame -----------------------------------------------------------------

let frame = null, renderId = 0;
const views = { home: homeView, table: tableView, sql: sqlView, diagram: diagramView, import: importView,
  export: exportView, objects: objectsView, users: usersView, server: serverView, databases: databasesView };

function route() {
  const p = Object.fromEntries(new URLSearchParams(location.hash.slice(1)));
  p.v = p.v || (A.db ? "home" : "databases");
  return p;
}

function buildFrame() {
  const s = A.info.server;
  const dbSelect = h("select", { "aria-label": "Database", onchange: e => { location.hash = new URLSearchParams({ db: e.target.value, v: "home" }); } });
  const schemaSelect = h("select", { "aria-label": "Schema", onchange: e => go({ schema: e.target.value, v: "home" }) });
  const filter = h("input", { type: "search", placeholder: "Filter tables", "aria-label": "Filter tables", oninput: () => drawTables() });
  const tables = h("div", { class: "tables" });
  const nav = h("nav", {});
  const main = h("main", {});
  const shell = h("div", { class: "shell" },
    h("header", { class: "bar" }, button("Menu", () => shell.classList.toggle("open"), "menu"),
      h("a", { class: "brand", href: "#v=databases" }, h("span", { class: "stripes" }), h("span", { class: "name" }, "Admiral")),
      h("span", { class: "where", title: s.version }, `${s.kind} ${s.version.split(" ")[0]} · ${s.user}@${s.address}`),
      h("span", { class: "grow" }), A.info.readOnly ? h("span", { class: "badge" }, "Read only") : null, themePicker(),
      button("Disconnect", async () => { await attempt(() => api("disconnect")); location.hash = ""; start(); })),
    h("aside", { class: "side" }, dbSelect, isPg() ? schemaSelect : null, nav, filter, tables), main);
  shell.addEventListener("click", e => { if (e.target.closest(".side a")) shell.classList.remove("open"); });
  fill(root, shell);
  let list = [], current = "";
  function drawTables() {
    const q = filter.value.toLowerCase();
    const shown = list.filter(t => t.name.toLowerCase().includes(q));
    fill(tables, shown.slice(0, 1500).map(t => h("a", { href: link({ v: "table", t: t.name }), class: t.name === current ? "on" : "", title: t.name },
      h("span", {}, t.name), t.type !== "table" ? h("small", {}, t.type.replace("materialized ", "mat. ")) : null)),
      !shown.length ? h("div", { class: "muted" }, A.db ? "No tables." : "Choose a database.") : null);
  }
  return { main, dbSelect, schemaSelect, nav, set(newList, table) { list = newList; current = table; drawTables(); } };
}

let loaded = { key: null, databases: [], schemas: [], tables: [] };
/** Forgets cached names after something was created, renamed or dropped. */
export function refresh() { loaded.key = null; forgetCompletions(); render(); }

async function render() {
  if (!frame || !A.info.connected) return;
  const id = ++renderId, p = route(), s = A.info.server;
  A.db = p.db ?? (A.db || s.database || "");
  A.schema = isPg() ? p.schema || "public" : "";
  const main = h("div", {});
  fill(frame.main, main);
  frame.main.scrollTop = 0;
  const key = A.db + "\n" + A.schema;
  if (A.stale) { A.stale = false; loaded.key = null; forgetCompletions(); }
  if (loaded.key !== key) {
    try {
      const dbs = (await api("databases")).databases;
      if (A.db && !dbs.some(d => d.name === A.db)) A.db = isPg() ? s.database : "";
      const schemas = isPg() ? (await call("schemas")).schemas : [];
      if (isPg() && schemas.length && !schemas.some(x => x.name === A.schema))
        A.schema = (schemas.find(x => x.name === "public") || schemas[0]).name;
      const tables = A.db ? (await call("tables")).tables : [];
      if (id !== renderId) return;
      loaded = { key: A.db + "\n" + A.schema, databases: dbs, schemas, tables };
    } catch (e) {
      loaded.key = null;
      fill(main, errorBox(e), button("Go to databases", () => { A.db = isPg() ? s.database : ""; location.hash = "v=databases"; refresh(); }));
      return;
    }
  }
  if (id !== renderId) return;
  fill(frame.dbSelect, !isPg() ? h("option", { value: "" }, "Choose a database") : null,
    loaded.databases.map(d => h("option", { value: d.name }, d.name)));
  frame.dbSelect.value = A.db;
  fill(frame.schemaSelect, loaded.schemas.map(x => h("option", { value: x.name }, x.name)));
  frame.schemaSelect.value = A.schema;
  const items = [["databases", "Databases"], ["home", "Overview"], ["sql", "SQL editor"], ["diagram", "Relations"], ["import", "Import"],
    ["export", "Export"], ["objects", "Routines"], ["users", "Users"], ["server", "Server"]];
  fill(frame.nav, items.map(([v, text]) => h("a", { href: link({ v }), class: p.v === v ? "on" : "" }, v === "objects" ? "Views & code" : text)));
  frame.set(loaded.tables, p.v === "table" ? p.t : "");
  document.title = `${p.t || A.db || "Databases"} · Admiral`;
  const needsDb = ["home", "table", "diagram", "import", "export", "objects"];
  const view = !A.db && needsDb.includes(p.v) ? databasesView : views[p.v] || homeView;
  try { await view(main, p, loaded); }
  catch (e) { fill(main, errorBox(e)); }
}
addEventListener("hashchange", render);

async function start() {
  try { await session(); }
  catch (e) { fill(root, h("div", { class: "gate" }, errorBox(e), button("Try again", start))); return; }
  frame = null; loaded.key = null; forgetCompletions();
  document.querySelectorAll("dialog, .suggest").forEach(d => d.remove());
  if (!A.info.authed) return loginScreen();
  if (!A.info.connected) return connectScreen();
  A.db = ""; A.schema = "";
  frame = buildFrame();
  render();
}
A.onExpired = () => { A.onExpired = null; toast("The session ended. Connect again.", true); start().then(() => { A.onExpired = expired; }); };
const expired = A.onExpired;
start();
