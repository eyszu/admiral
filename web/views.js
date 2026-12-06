// Databases, overview, import, export, stored code, users and the server.
import { A, h, fill, api, call, upload, download, toast, attempt, errorBox, load, ask, confirm, confirmName, dialog, button, bytes, listTable, writable, isPg, link, go } from "./util.js";
import { createEditor, codeBlock } from "./editor.js";
import { showSql, typeList, columnTypes } from "./grid.js";
import { refresh } from "./app.js";

const head = (title, ...rest) => h("div", { class: "head" }, h("h1", {}, title), h("span", { class: "grow" }), rest);
const finished = message => { toast(message || "Done"); refresh(); };

export async function databasesView(el, p, loaded) {
  const w = writable();
  const create = () => ask("Create database", [{ name: "name", label: "Name", required: true },
    { name: "encoding", label: isPg() ? "Encoding (optional)" : "Character set", value: isPg() ? "" : "utf8mb4" },
    isPg() ? { name: "owner", label: "Owner (optional)" } : { name: "collation", label: "Collation (optional)" }], "Create database",
    async v => { await api("createDatabase", v); finished("Database created"); });
  const force = isPg() ? [{ name: "force", label: "Disconnect other sessions using it", type: "checkbox" }] : [];
  const rename = d => ask("Rename " + d.name, [{ name: "newName", label: "New name", value: d.name, required: true }, ...force], "Rename database",
    async v => { await api("renameDatabase", { name: d.name, ...v }); if (A.db === d.name) location.hash = new URLSearchParams({ db: v.newName, v: "databases" }); finished("Renamed"); },
    { intro: !isPg() ? h("div", { class: "note" }, "MySQL and MariaDB cannot rename a database. Admiral creates the new one and moves every table; it refuses if there are views, routines, triggers or events.") : null });
  const drop = d => confirmName("Drop database", `Everything in ${d.name} will be deleted permanently.`, d.name, "Drop database",
    async v => { await api("dropDatabase", { name: d.name, ...v }); if (A.db === d.name) { A.db = ""; location.hash = "db=&v=databases"; } finished("Dropped"); }, force);
  fill(el, head("Databases", w ? button("Create database", create, "primary") : null),
    listTable([["Name", d => h("a", { href: "#" + new URLSearchParams({ db: d.name, v: "home" }) }, d.name)], ["Size", d => bytes(d.size ?? ""), "num"],
      [isPg() ? "Owner" : "Tables", d => isPg() ? d.owner : d.tables], ["Encoding", d => d.encoding], ["Collation", d => d.collation],
      ["", d => [button("Back up", () => download("dump", { db: d.name, schema: "" }), "small", "Download an SQL backup"), " ",
        w ? [button("Rename", () => rename(d), "small"), " ", button("Drop", () => drop(d), "small danger")] : null], "acts"]], loaded.databases));
}

export async function homeView(el, p, loaded) {
  const w = writable();
  const db = loaded.databases.find(d => d.name === A.db) || {};
  const total = loaded.tables.reduce((n, t) => n + Number(t.size || 0), 0);
  function createTable() {
    const rows = h("div", { class: "rows" });
    const addRow = (name = "", type = columnTypes()[0], primary = false, auto = false) => {
      const row = h("div", { class: "colrow" },
        h("input", { placeholder: "column name", value: name, "aria-label": "Column name" }),
        h("input", { value: type, list: "types", "aria-label": "Type" }),
        h("input", { placeholder: "default", "aria-label": "Default" }),
        ...[["primary", primary], ["auto", auto], ["null", !primary]].map(([text, on]) => h("label", { class: "actions" }, h("input", { type: "checkbox", checked: on }), text)),
        button("✕", () => row.remove(), "small", "Remove column"));
      rows.append(row);
    };
    addRow("id", isPg() ? "bigint" : "bigint", true, true);
    addRow();
    const name = h("input", { required: true });
    ask("Create table", [], "Create table", async () => {
      const columns = [...rows.children].map(r => {
        const [n, t, d, pk, auto, nul] = r.querySelectorAll("input");
        return { name: n.value.trim(), type: t.value.trim(), default: d.value.trim(), primary: pk.checked, autoIncrement: auto.checked, nullable: nul.checked };
      }).filter(c => c.name);
      await call("tableAction", { action: "create", table: name.value.trim(), columns });
      go({ v: "table", t: name.value.trim(), tab: "structure" }); finished("Table created");
    }, { wide: true, intro: h("div", { class: "form" }, h("label", {}, "Table name", name), typeList(), rows, h("div", {}, button("Add column", () => addRow()))) });
  }
  const schemas = h("div", {});
  fill(el, head(A.db, button("Show DDL", async () => { const r = await attempt(() => call("ddl")); if (r) showSql("Structure of " + (A.schema || A.db), r.sql); }),
      button("Download structure", () => download("dump", { data: false })), w ? button("Create table", createTable, "primary") : null),
    h("p", { class: "muted" }, [db.encoding, db.collation, db.owner ? "owner " + db.owner : "", db.size ? bytes(db.size) : "", db.comment].filter(Boolean).join(", ")),
    h("h2", {}, `Tables and views${A.schema ? " in " + A.schema : ""}`),
    listTable([["Name", t => h("a", { href: link({ v: "table", t: t.name }) }, t.name)], ["Type", t => t.type], ["Rows (estimate)", t => t.type.includes("view") ? "" : Number(t.row_estimate || 0).toLocaleString(), "num"],
      ["Size", t => t.size ? bytes(t.size) : "", "num"], isPg() ? ["Comment", t => t.comment || "", "wrap"] : ["Engine", t => t.engine || ""]], loaded.tables, "No tables yet. Create one, or import a file."),
    total ? h("p", { class: "muted" }, "Total " + bytes(total)) : null, schemas);
  if (isPg()) {
    const act = async args => { await call("schemaAction", args); finished(); };
    fill(schemas, h("div", { class: "head" }, h("h2", {}, "Schemas"), h("span", { class: "grow" }), w ? button("Create schema", () =>
      ask("Create schema", [{ name: "name", label: "Name", required: true }, { name: "owner", label: "Owner (optional)" }], "Create schema", v => act({ action: "create", ...v }))) : null),
      listTable([["Name", s => h("a", { href: link({ schema: s.name, v: "home" }) }, s.name)], ["Owner", s => s.owner], ["Relations", s => s.tables, "num"], ["Size", s => bytes(s.size), "num"],
        ["", s => w ? [button("Rename", () => ask("Rename schema " + s.name, [{ name: "newName", label: "New name", value: s.name, required: true }], "Rename", v => act({ action: "rename", name: s.name, ...v })), "small"), " ",
          button("Owner", () => ask("Change owner of " + s.name, [{ name: "owner", label: "New owner", value: s.owner, required: true }], "Change owner", v => act({ action: "owner", name: s.name, ...v })), "small"), " ",
          button("Drop", () => confirmName("Drop schema", `Drop the schema ${s.name}.`, s.name, "Drop schema", v => act({ action: "drop", name: s.name, ...v }),
            [{ name: "cascade", label: "Also drop everything in it (CASCADE)", type: "checkbox" }]), "small danger")] : null, "acts"]], loaded.schemas));
  }
}

export async function importView(el, p, loaded) {
  if (!writable()) return fill(el, head("Import"), h("div", { class: "note" }, "Admiral is in read-only mode."));
  const limit = A.info.maxUploadMb;
  const pick = input => {
    const f = input.files[0];
    if (!f) throw new Error("Choose a file first.");
    if (f.size > limit * 1048576) throw new Error(`The file is larger than ${limit} MB. Start Admiral with --max-upload to raise the limit.`);
    return f;
  };
  function section(title, intro, fields, label, run) {
    const out = h("div", {});
    const go_ = h("button", { class: "primary" }, label);
    return h("form", { class: "panel form", onsubmit: async e => {
      e.preventDefault(); go_.disabled = true; fill(out, h("p", { class: "muted" }, "Importing…"));
      try { fill(out, await run()); } catch (x) { fill(out, errorBox(x)); }
      go_.disabled = false;
    } }, h("h3", {}, title), h("div", { class: "muted" }, intro), fields, h("div", {}, go_), out);
  }
  const check = (text, on) => { const i = h("input", { type: "checkbox", checked: on }); return [i, h("label", { class: "check" }, i, text)]; };
  const sqlFile = h("input", { type: "file", accept: ".sql,text/plain" });
  const pasted = h("textarea", { rows: 4, class: "code", placeholder: "…or paste SQL here", spellcheck: "false" });
  const [stop, stopRow] = check("Stop at the first error", true);
  const [tx, txRow] = check(isPg() ? "Run everything in one transaction" : "Run in one transaction (does not undo CREATE or DROP)", isPg());
  const sql = section(`Import or restore SQL into ${A.db}`, `Runs a .sql file, such as an Admiral backup. Up to ${limit} MB. To restore into a new database, create it first and select it.`,
    [h("label", {}, "SQL file", sqlFile), pasted, stopRow, txRow], "Run import", async () => {
      const file = pasted.value.trim() && !sqlFile.files.length ? new Blob([pasted.value]) : pick(sqlFile);
      const r = await upload("import-sql", file, { stopOnError: stop.checked, transaction: tx.checked });
      refreshSoon();
      return [h("p", { class: r.failed ? "" : "ok" }, `${r.ran} of ${r.statements} statements succeeded in ${(r.ms / 1000).toFixed(1)} s.` + (r.rolledBack ? " Everything was rolled back." : "")),
        r.errors.map(e => h("div", {}, h("strong", {}, "Line " + e.line), errorBox(e)))];
    });
  const csvFile = h("input", { type: "file", accept: ".csv,.tsv,text/csv" });
  const target = h("select", {}, loaded.tables.filter(t => t.type === "table").map(t => h("option", { value: t.name }, t.name)), h("option", { value: "" }, "New table…"));
  const newName = h("input", { placeholder: "new table name" });
  const nameRow = h("label", {}, "New table name", newName);
  const showName = () => { nameRow.hidden = target.value !== ""; };
  target.addEventListener("change", showName); showName();
  const delimiter = h("select", {}, [[",", "Comma"], [";", "Semicolon"], ["tab", "Tab"], ["|", "Pipe"]].map(([v, t]) => h("option", { value: v }, t)));
  const nullText = h("input", { placeholder: "e.g. \\N or NULL" });
  const [header, headerRow] = check("First line holds column names", true);
  const [empty, emptyRow] = check("Treat empty fields as NULL", true);
  const [truncate, truncateRow] = check("Delete existing rows first", false);
  const csv = section("Import CSV", "All rows are imported, or none. A new table gets text columns.",
    [h("label", {}, "CSV file", csvFile), h("label", {}, "Into table", target), nameRow, h("label", {}, "Separator", delimiter), h("label", {}, "Text meaning NULL (optional)", nullText), headerRow, emptyRow, truncateRow],
    "Import CSV", async () => {
      const creating = target.value === "";
      const table = creating ? newName.value.trim() : target.value;
      if (!table) throw new Error("Name the new table.");
      const r = await upload("import-csv", pick(csvFile), { table, createTable: creating, delimiter: delimiter.value, header: header.checked, emptyIsNull: empty.checked, nullText: nullText.value, truncate: truncate.checked });
      refreshSoon();
      return h("p", { class: "ok" }, `Imported ${r.rows} rows into ${table}. `, h("a", { href: link({ v: "table", t: table }) }, "Open table"));
    });
  // Reload the table list on the next navigation, keeping the report on screen.
  function refreshSoon() { A.stale = true; }
  fill(el, head("Import", button("Refresh table list", () => refresh())), h("div", { class: "cards" }, sql, csv));
}

export async function exportView(el, p, loaded) {
  const boxes = loaded.tables.map(t => [t.name, h("input", { type: "checkbox", checked: true })]);
  const radio = (name, value, text, on) => h("label", { class: "check" }, h("input", { type: "radio", name, value, checked: on }), text);
  const [drop] = [h("input", { type: "checkbox" })];
  const whole = h("input", { type: "checkbox", checked: false });
  const form = h("form", { class: "panel form", onsubmit: e => {
    e.preventDefault();
    const what = form.querySelector("input[name=what]:checked").value;
    const chosen = boxes.filter(b => b[1].checked).map(b => b[0]);
    const all = chosen.length === boxes.length;
    if (!all && !chosen.length) return toast("Choose at least one table.", true);
    download("dump", { structure: what !== "data", data: what !== "structure", dropFirst: drop.checked,
      tables: all ? [] : chosen, schema: isPg() && all && whole.checked ? "" : A.schema });
  } }, h("h3", {}, "SQL backup of " + A.db), h("div", { class: "muted" }, "With every table selected, views, routines and triggers are included."),
    radio("what", "both", "Structure and data (backup)", true), radio("what", "structure", "Structure only", false), radio("what", "data", "Data only", false),
    h("label", { class: "check" }, drop, "Drop existing objects before creating them"),
    isPg() ? h("label", { class: "check" }, whole, "All schemas, not just " + A.schema) : null,
    h("div", { class: "actions" }, button("Select all", () => boxes.forEach(b => b[1].checked = true), "small"), button("Select none", () => boxes.forEach(b => b[1].checked = false), "small")),
    h("div", { class: "checks column" }, boxes.map(([n, c]) => h("label", {}, c, n))),
    h("div", {}, h("button", { class: "primary" }, "Download .sql")));
  const table = h("select", {}, loaded.tables.map(t => h("option", { value: t.name }, t.name)));
  const format = h("select", {}, [["csv", "CSV"], ["json", "JSON"], ["sql", "SQL INSERT statements"]].map(([v, t]) => h("option", { value: v }, t)));
  const delimiter = h("select", {}, [[",", "Comma"], [";", "Semicolon"], ["\t", "Tab"], ["|", "Pipe"]].map(([v, t]) => h("option", { value: v }, t)));
  const safe = h("input", { type: "checkbox", checked: true });
  const one = h("form", { class: "panel form", onsubmit: e => {
    e.preventDefault();
    if (!table.value) return toast("There is no table to export.", true);
    download("export", { table: table.value, format: format.value, delimiter: delimiter.value, formulaSafe: safe.checked });
  } }, h("h3", {}, "One table's data"), h("label", {}, "Table", table), h("label", {}, "Format", format), h("label", {}, "CSV separator", delimiter),
    h("label", { class: "check" }, safe, "Protect spreadsheets from cells that look like formulas"),
    h("div", {}, h("button", { class: "primary" }, "Download")),
    h("div", { class: "muted" }, "To export query results, run the query in the SQL editor and use its Export buttons."));
  fill(el, head("Export and backup"), h("div", { class: "cards" }, form, one));
}

// --- views, routines, triggers ---------------------------------------------------

function templates(kind) {
  const s = isPg();
  if (kind === "views") return "CREATE VIEW new_view AS\nSELECT 1 AS one;";
  if (kind === "routines") return s
    ? "CREATE FUNCTION new_function(a integer)\nRETURNS integer\nLANGUAGE plpgsql AS $$\nBEGIN\n  RETURN a + 1;\nEND\n$$;"
    : "CREATE PROCEDURE new_procedure(IN a INT)\nBEGIN\n  SELECT a + 1;\nEND";
  if (kind === "triggers") return s
    ? "CREATE FUNCTION touch_row() RETURNS trigger LANGUAGE plpgsql AS $$\nBEGIN\n  RETURN NEW;\nEND\n$$;\n\nCREATE TRIGGER new_trigger BEFORE UPDATE ON some_table\nFOR EACH ROW EXECUTE FUNCTION touch_row();"
    : "CREATE TRIGGER new_trigger BEFORE INSERT ON some_table\nFOR EACH ROW\nBEGIN\n  SET NEW.id = NEW.id;\nEND";
  if (kind === "events") return "CREATE EVENT new_event\nON SCHEDULE EVERY 1 DAY\nDO\nBEGIN\n  SELECT 1;\nEND";
  return "CREATE SEQUENCE new_sequence START 1;";
}

function codeDialog(title, value, label, save) {
  const editor = createEditor({ value, large: true, label: title });
  const out = h("div", {});
  const ok = button(label, async () => {
    ok.disabled = true; fill(out);
    try { await save(editor.value); d.close(); finished("Saved"); }
    catch (e) { fill(out, errorBox(e)); ok.disabled = false; }
  }, "primary");
  const d = dialog(title, h("div", { class: "form" }, editor.el, out, h("div", { class: "actions end" }, button("Cancel", () => d.close()), ok)), { wide: true });
  d.addEventListener("close", () => document.querySelectorAll(".suggest").forEach(x => x.remove()));
}

export async function objectsView(el, p) {
  const kind = p.tab || "views";
  const tabs = [["views", "Views"], ["routines", "Functions and procedures"], ["triggers", "Triggers"], isPg() ? ["sequences", "Sequences"] : ["events", "Events"]];
  const body = h("div", {});
  const w = writable();
  fill(el, head("Views and stored code", w ? button("New", () => codeDialog("New " + kind.slice(0, -1), templates(kind), "Create",
      sql => call("saveObject", { sql }))) : null),
    h("nav", { class: "tabs" }, tabs.map(([t, text]) => h("a", { href: link({ v: "objects", tab: t }), class: t === kind ? "on" : "" }, text))), body);
  await load(body, async () => {
    const r = await call("objects", { kind });
    if (kind === "sequences") return fill(body, listTable([["Name", o => o.name, "mono"], ["Type", o => o.type], ["Last value", o => o.last_value, "num"], ["Increment", o => o.increment_by, "num"]], r.objects, "No sequences."));
    const type = o => kind === "views" ? o.type : kind === "routines" ? o.type : kind.slice(0, -1);
    const ref = o => ({ type: type(o), name: o.name, id: o.id || "", table: o.table || "" });
    const edit = async o => {
      const d = await attempt(() => call("definition", ref(o)));
      if (!d) return;
      if (!w) return showSql(o.name, d.definition);
      codeDialog("Edit " + o.name, d.definition, "Save changes", sql => call("saveObject", { ...ref(o), sql, replace: true }));
    };
    const callSql = o => {
      const q = isPg() ? `"${o.name.replace(/"/g, '""')}"` : "`" + o.name.replace(/`/g, "``") + "`";
      A.pendingSql = o.type === "procedure" ? `CALL ${q}(${o.arguments ? "/* " + o.arguments + " */" : ""});` : `SELECT ${q}(${o.arguments ? "/* " + o.arguments + " */" : ""});`;
      go({ v: "sql" });
    };
    const cols = [["Name", o => o.name, "mono"]];
    if (kind === "views") cols.push(["Type", o => o.type], ["Owner", o => o.owner]);
    if (kind === "routines") cols.push(["Type", o => o.type], ["Arguments", o => o.arguments || "", "wrap mono"], ["Returns", o => o.returns || "", "wrap mono"]);
    if (kind === "triggers") cols.push(["Table", o => o.table], isPg() ? ["Status", o => o.status] : ["When", o => o.timing], isPg() ? ["Function", o => o.function] : ["", () => ""]);
    if (kind === "events") cols.push(["Status", o => o.status], ["Schedule", o => o.type]);
    cols.push(["", o => [button(w ? "Edit" : "View", () => edit(o), "small"), " ",
      kind === "views" ? [button("Rows", () => go({ v: "table", t: o.name }), "small"), " "] : null,
      kind === "routines" ? [button("Call", () => callSql(o), "small"), " "] : null,
      w && kind === "triggers" && isPg() ? [button(o.status === "disabled" ? "Enable" : "Disable", async () => {
        if (await attempt(() => call("toggleTrigger", { name: o.name, table: o.table, enable: o.status === "disabled" }))) refresh(); }, "small"), " "] : null,
      w ? button("Drop", () => confirm("Drop " + type(o), `Drop ${o.name}?`, "Drop", async () => { await call("dropObject", ref(o)); finished("Dropped"); }), "small danger") : null], "acts"]);
    fill(body, listTable(cols, r.objects, "None in this " + (isPg() ? "schema." : "database.")));
  });
}

// --- users and privileges ----------------------------------------------------

export async function usersView(el) {
  const body = h("div", {});
  const w = writable();
  const attributes = isPg() ? [{ name: "login", label: "Can sign in", type: "checkbox", value: true }, { name: "createdb", label: "Can create databases", type: "checkbox" },
    { name: "createrole", label: "Can create roles", type: "checkbox" }, { name: "superuser", label: "Superuser", type: "checkbox" }, { name: "replication", label: "Replication", type: "checkbox" }] : [];
  const hostField = isPg() ? [] : [{ name: "host", label: "Allowed from host", value: "%" }];
  const create = isRole => ask(isRole ? "Create role" : "Create user", [{ name: "name", label: "Name", required: true },
    ...(isRole && !isPg() ? [] : [...hostField, { name: "password", label: isRole ? "Password (optional)" : "Password", type: "password" }]),
    ...attributes.map(a => ({ ...a, value: a.name === "login" ? !isRole : a.value }))], "Create",
    async v => { await api("userAction", { action: "create", isRole, ...v }); finished("Created"); });
  fill(el, head("Users and roles", w ? [button("Create user", () => create(false), "primary"), button("Create role", () => create(true))] : null), body);
  await load(body, async () => {
    const r = await api("users");
    const who = u => ({ name: u.name, host: u.host, isRole: u.role === "Y" });
    const act = async (u, args) => { await api("userAction", { ...who(u), ...args }); finished(); };
    const actions = u => [button("Privileges", () => privileges(u), "small"), " ", w ? [
      button("Password", () => ask("Set password for " + u.name, [{ name: "password", label: "New password", type: "password", required: true }], "Set password", v => act(u, { action: "password", ...v })), "small"), " ",
      isPg() ? [button("Attributes", () => ask("Attributes of " + u.name, attributes.map(a => ({ ...a, value: u[a.name] })), "Save", v => act(u, { action: "options", ...v })), "small"), " "] : null,
      button("Membership", () => ask("Role membership of " + u.name, [{ name: "mode", label: "Action", type: "select", options: [["grantRole", "Add to role"], ["revokeRole", "Remove from role"]], value: "grantRole" },
        { name: "role", label: "Role name", required: true }, ...(isPg() ? [] : [{ name: "roleHost", label: "Role host (empty for MariaDB roles)", value: A.info.server.kind === "MariaDB" ? "" : "%" }])], "Apply",
        v => act(u, { action: v.mode, role: v.role, roleHost: v.roleHost }), { intro: u.member_of ? h("p", {}, "Member of: " + u.member_of) : null }), "small"), " ",
      u.role === "Y" ? null : [button(u.login ? "Lock" : "Unlock", () => attempt(() => act(u, { action: u.login ? "lock" : "unlock" })), "small"), " "],
      button("Drop", () => confirmName("Drop " + u.name, "The account will be removed.", u.name, "Drop", () => act(u, { action: "drop", confirm: u.name })), "small danger")] : null];
    const flags = u => isPg() ? ["superuser", "createdb", "createrole", "replication"].filter(k => u[k]).join(", ") : u.plugin || "";
    fill(body, r.limited ? h("div", { class: "note" }, "Your account may not list other users.") : null,
      listTable([["Name", u => u.name, "mono"], isPg() ? ["Member of", u => u.member_of || "", "wrap"] : ["Host", u => u.host, "mono"], [isPg() ? "Attributes" : "Authentication", flags, "wrap"],
        ["Can sign in", u => u.role === "Y" ? "role" : u.login ? "yes" : "no"], ["", actions, "acts"]], r.users));
  });

  async function privileges(u) {
    const box = h("div", {});
    const d = dialog("Privileges of " + u.name + (u.host ? "@" + u.host : ""), h("div", { class: "form" }, box,
      h("div", { class: "actions end" }, w ? [button("Grant", () => change(false), "primary"), button("Revoke", () => change(true), "danger")] : null, button("Close", () => d.close()))), { wide: true });
    const show = () => load(box, async () => {
      const r = await call("privileges", { name: u.name, host: u.host });
      if (r.grants) return fill(box, codeBlock(r.grants.map(g => g + ";").join("\n")));
      fill(box, h("h3", {}, "Databases (effective)"), listTable([["Database", x => x.database], ["Privileges", x => x.privileges || "none"]], r.databases),
        h("h3", {}, `Schemas in ${A.db}`), listTable([["Schema", x => x.schema], ["Privileges", x => x.privileges || "none"]], r.schemas),
        h("h3", {}, "Table grants"), listTable([["Table", x => x.schema + "." + x.table], ["Via", x => x.via], ["Privileges", x => x.privileges, "wrap"]], r.tables, "No explicit table grants."),
        h("h3", {}, "Owned tables"), listTable([["Table", x => x.schema + "." + x.table]], r.owned, "Owns no tables."));
    });
    function change(revoke) {
      const scopes = isPg() ? [["table", "One table"], ["allTables", `All tables in schema ${A.schema}`], ["schema", `Schema ${A.schema}`], ["database", `Database ${A.db}`]]
        : [["table", "One table"], ["database", `Database ${A.db}`], ["global", "Everything (global)"]];
      const privs = ["ALL PRIVILEGES", "SELECT", "INSERT", "UPDATE", "DELETE", "REFERENCES", "TRIGGER", "CREATE", ...(isPg() ? ["TRUNCATE", "USAGE", "CONNECT", "TEMPORARY", "EXECUTE"] : ["DROP", "ALTER", "INDEX", "CREATE VIEW", "SHOW VIEW", "EXECUTE", "CREATE ROUTINE", "EVENT", "PROCESS", "CREATE USER"])];
      ask((revoke ? "Revoke from " : "Grant to ") + u.name, [{ name: "scope", label: "On", type: "select", options: scopes, value: "table" },
        { name: "table", label: "Table (for one table)" }, { name: "privileges", label: "Privileges", type: "checks", options: privs },
        ...(revoke ? [] : [{ name: "withGrant", label: "Allow granting these to others", type: "checkbox" }])], revoke ? "Revoke" : "Grant",
        async v => { if (v.scope === "table" && !v.table) throw new Error("Name the table."); await call("grant", { name: u.name, host: u.host, revoke, ...v }); toast("Done"); show(); },
        { intro: h("p", { class: "muted" }, `Applies in database ${A.db || "(none selected)"}. Select another database first to manage access there.`), danger: revoke });
    }
    show();
  }
}

export async function serverView(el, p) {
  const tab = p.tab || "info";
  const body = h("div", {});
  fill(el, head("Server"), h("nav", { class: "tabs" }, [["info", "Information"], ["processes", "Sessions"], ["variables", "Settings"]]
    .map(([t, text]) => h("a", { href: link({ v: "server", tab: t }), class: t === tab ? "on" : "" }, text))), body);
  async function draw() {
    await load(body, async () => {
      if (tab === "info") {
        const r = await api("serverInfo");
        fill(body, listTable([["Property", i => i.name], ["Value", i => i.value, "wrap mono"]], r.info));
      } else if (tab === "processes") {
        const r = await api("processes");
        const kill = (x, queryOnly) => confirm(queryOnly ? "Cancel statement" : "End session", `${queryOnly ? "Cancel the statement of" : "End"} session ${x.id}?`, queryOnly ? "Cancel statement" : "End session",
          async () => { await api("kill", { id: Number(x.id), queryOnly }); toast("Done"); setTimeout(draw, 300); });
        fill(body, h("div", { class: "toolbar" }, button("Reload", draw)), listTable([["Id", x => x.id], ["User", x => x.user], ["Database", x => x.database], ["State", x => x.state], ["Time", x => x.duration, "num"], ["Statement", x => x.query, "wrap mono"],
          ["", x => writable() ? [button("Cancel", () => kill(x, true), "small"), " ", button("End", () => kill(x, false), "small danger")] : null, "acts"]], r.processes));
      } else {
        const r = await api("variables");
        const out = h("div", {});
        const search = h("input", { type: "search", placeholder: "Search settings", oninput: () => list() });
        const list = () => fill(out, listTable([["Name", v => v.name, "mono"], ["Value", v => v.value, "wrap mono"], ["Meaning", v => v.description, "wrap"]],
          r.variables.filter(v => (v.name + v.description).toLowerCase().includes(search.value.toLowerCase())), "No setting matches.", true));
        fill(body, h("div", { class: "toolbar" }, search), out); list();
      }
    });
  }
  await draw();
}
