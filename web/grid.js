// One table: its rows, structure, definition and operations; and relationship diagrams.
import { A, h, fill, call, download, toast, attempt, errorBox, load, ask, confirm, confirmName, dialog, button, cellText, bytes, listTable, writable, isPg, link, go } from "./util.js";
import { codeBlock } from "./editor.js";
import { refresh } from "./app.js";

const memory = new Map();   // sort, filters and page per table

export async function tableView(el, p, loaded) {
  const table = p.t, tab = p.tab || "data";
  const meta = loaded.tables.find(t => t.name === table);
  if (!meta) return fill(el, errorBox({ message: `There is no table called ${table} here.` }));
  const body = h("div", {});
  fill(el, h("div", { class: "head" }, h("h1", {}, table), h("span", { class: "muted" }, [meta.type, meta.size ? bytes(meta.size) : "", meta.engine || ""].filter(Boolean).join(", "))),
    meta.comment ? h("p", { class: "muted" }, meta.comment) : null,
    h("nav", { class: "tabs" }, [["data", "Data"], ["structure", "Structure"], ["ddl", "Definition"], ["operations", "Operations"]]
      .map(([t, text]) => h("a", { href: link({ v: "table", t: table, tab: t }), class: t === tab ? "on" : "" }, text))), body);
  if (tab === "structure") return structureTab(body, table, loaded);
  if (tab === "ddl") return ddlTab(body, table);
  if (tab === "operations") return operationsTab(body, table, meta);
  return dataTab(body, table, meta);
}

const openSql = sql => { A.pendingSql = sql; go({ v: "sql" }); };

export function showSql(title, sql) {
  const d = dialog(title, h("div", { class: "form" }, codeBlock(sql), h("div", { class: "actions end" },
    button("Copy", () => attempt(() => navigator.clipboard.writeText(sql), "Copied")),
    button("Open in SQL editor", () => { d.close(); openSql(sql); }),
    button("Close", () => d.close(), "primary"))), { wide: true });
}

async function dataTab(el, table, meta) {
  const key = [A.db, A.schema, table].join("\n");
  const view = memory.get(key) || { page: 0, size: 50, sort: "", dir: "asc", filters: [] };
  memory.set(key, view);
  const filterBox = h("div", { class: "rows" });
  const out = h("div", {});
  fill(el, filterBox, out);
  let data, seq = 0;
  const selected = new Set();
  const canEdit = () => writable() && data.editable;

  async function reload() {
    const mine = ++seq;
    try {
      const r = await call("browse", { table, ...view });
      if (mine !== seq) return;
      data = r; selected.clear(); draw();
    } catch (e) { if (mine === seq) fill(out, errorBox(e), button("Clear filters and sorting", () => { Object.assign(view, { page: 0, sort: "", filters: [] }); drawFilters(); reload(); })); }
  }

  function drawFilters() {
    const columns = data ? data.columns.map(c => c.name) : view.filters.map(f => f.column);
    fill(filterBox, view.filters.map((f, i) => {
      const value = h("input", { value: f.value, "aria-label": "Value", oninput: e => { f.value = e.target.value; },
        onkeydown: e => { if (e.key === "Enter") { view.page = 0; reload(); } } });
      value.hidden = f.op.startsWith("is ");
      return h("div", { class: "actions" },
        h("select", { "aria-label": "Column", value: f.column, onchange: e => { f.column = e.target.value; } }, columns.map(c => h("option", { value: c }, c))),
        h("select", { "aria-label": "Operator", value: f.op, onchange: e => { f.op = e.target.value; value.hidden = f.op.startsWith("is "); } },
          ["=", "!=", "<", ">", "<=", ">=", "contains", "like", "not like", "is null", "is not null"].map(o => h("option", { value: o }, o))),
        value, button("Remove", () => { view.filters.splice(i, 1); view.page = 0; drawFilters(); reload(); }, "small"));
    }), view.filters.length ? h("div", {}, button("Apply filters", () => { view.page = 0; reload(); }, "primary")) : null);
  }

  function draw() {
    if (!filterBox.childElementCount && view.filters.length) drawFilters();
    const pages = data.total === null ? null : Math.max(1, Math.ceil(data.total / data.size));
    const checks = [];
    const bar = h("div", { class: "toolbar" });
    const need = h("span", { class: "muted" });
    const deleteButton = button("Delete rows", () => removeRows(), "danger");
    const sync = () => { deleteButton.disabled = !selected.size; need.textContent = selected.size ? `${selected.size} selected` : ""; };
    const kind = h("select", { "aria-label": "Generate SQL", onchange: async e => {
      const k = e.target.value; e.target.value = "";
      const r = await attempt(() => call("generate", { table, kind: k, keys: [...selected].map(i => data.keys[i]) }));
      if (r) showSql(`Generated ${k.toUpperCase()}`, r.sql);
    } }, [["", "Generate SQL…"], ["select", "SELECT"], ["insert", "INSERT"], ["update", "UPDATE"], ["delete", "DELETE"]].map(([v, t]) => h("option", { value: v }, t)));
    fill(bar, button("Filter", () => { view.filters.push({ column: data.columns[0].name, op: "=", value: "" }); drawFilters(); }),
      button("Reload", reload),
      writable() && meta.type !== "materialized view" ? button("Insert row", insertRow) : null,
      canEdit() ? deleteButton : null, kind,
      button("Export CSV", () => download("export", { table, format: "csv" })), need, h("span", { class: "grow" }),
      h("span", { class: "muted" }, data.total === null ? "Row count unknown" : `${data.estimated ? "About " : ""}${Number(data.total).toLocaleString()} rows`),
      button("‹ Previous", () => { view.page--; reload(); }), h("span", {}, `Page ${data.page + 1}${pages ? " of " + pages : ""}`),
      button("Next ›", () => { view.page++; reload(); }),
      h("select", { "aria-label": "Rows per page", value: String(view.size), onchange: e => { view.size = Number(e.target.value); view.page = 0; reload(); } },
        [25, 50, 100, 250, 500, 1000].map(n => h("option", { value: n }, n + " per page"))));
    const [prev, next] = [...bar.querySelectorAll("button")].filter(b => /Previous|Next/.test(b.textContent));
    prev.disabled = data.page === 0;
    next.disabled = pages ? data.page + 1 >= pages : data.rows.length < data.size;

    const selectable = data.editable;
    const head = h("tr", {}, selectable ? h("th", {}, h("input", { type: "checkbox", "aria-label": "Select all", onchange: e => {
      checks.forEach((c, i) => { c.checked = e.target.checked; c.closest("tr").classList.toggle("selected", c.checked); c.checked ? selected.add(i) : selected.delete(i); }); sync(); } })) : null,
      data.columns.map(c => h("th", { "aria-sort": view.sort === c.name ? (view.dir === "asc" ? "ascending" : "descending") : null },
        button(c.name + (view.sort === c.name ? (view.dir === "asc" ? " ▲" : " ▼") : ""), () => {
          if (view.sort !== c.name) { view.sort = c.name; view.dir = "asc"; }
          else if (view.dir === "asc") view.dir = "desc"; else view.sort = "";
          view.page = 0; reload();
        }), h("small", {}, (c.key ? "key, " : "") + c.type))));
    const rows = data.rows.map((row, i) => {
      const tr = h("tr", {});
      if (selectable) {
        const c = h("input", { type: "checkbox", "aria-label": "Select row", onchange: () => { c.checked ? selected.add(i) : selected.delete(i); tr.classList.toggle("selected", c.checked); sync(); } });
        checks.push(c); tr.append(h("td", {}, c));
      }
      row.forEach((v, j) => {
        const col = data.columns[j];
        const td = h("td", { class: "v" + (/int|numeric|decimal|float|double|real/.test(col.type) && !col.type.includes("[") ? " num" : ""),
          title: canEdit() && !col.generated ? "Double-click to edit" : null }, cellText(v));
        td.addEventListener("dblclick", () => editCell(td, i, j));
        tr.append(td);
      });
      return tr;
    });
    fill(out, bar, !data.editable ? h("div", { class: "note" }, "This table has no primary or unique key, so its rows cannot be edited here.") : null,
      h("div", { class: "scroll tall" }, h("table", {}, h("thead", {}, head), h("tbody", {}, rows)),
        !data.rows.length ? h("div", { class: "empty" }, view.filters.length ? "No rows match these filters." : "This table has no rows.") : null),
      canEdit() && data.rows.length ? h("div", { class: "muted" }, "Double-click a cell to edit it.") : null);
    sync();
  }

  async function editCell(td, i, j) {
    const col = data.columns[j], row = data.rows[i];
    if (td.classList.contains("editing")) return;
    let value = row[j];
    if (value !== null && typeof value === "object") {
      const r = await attempt(() => call("cell", { table, column: col.name, key: data.keys[i] }));
      if (!r) return;
      if (r.binary) return void dialog(`${col.name}: binary, ${bytes(r.length)}`, h("div", { class: "form" }, h("div", { class: "codebox" }, h("pre", {}, r.hex.replace(/(.{64})/g, "$1\n"))), h("div", { class: "muted" }, "Binary values are read-only here.")), { wide: true });
      value = r.value;
    }
    if (!canEdit() || col.generated) {
      if (value !== null && String(value).length > 80) dialog(col.name, h("div", { class: "codebox" }, h("pre", {}, String(value))), { wide: true });
      return;
    }
    const original = value === null ? "" : typeof value === "boolean" ? (value ? "true" : "false") : String(value);
    const big = original.length > 60 || original.includes("\n");
    const input = h(big ? "textarea" : "input", { class: "code", rows: big ? 6 : null, value: original, "aria-label": "New value for " + col.name });
    const message = h("div", {});
    const close = () => { td.classList.remove("editing"); fill(td, cellText(row[j])); };
    async function save(next) {
      if (next === value || (next !== null && value !== null && next === original)) return close();
      try {
        await call("update", { table, column: col.name, value: next, key: data.keys[i] });
        toast("Saved");
        await reload();
      } catch (e) { fill(message, errorBox(e)); }
    }
    input.addEventListener("keydown", e => {
      if (e.key === "Escape") { e.preventDefault(); close(); }
      else if (e.key === "Enter" && (!big || e.ctrlKey || e.metaKey)) { e.preventDefault(); save(input.value); }
    });
    td.classList.add("editing");
    fill(td, input, h("div", { class: "actions" }, button("Save", () => save(input.value), "small primary"),
      col.nullable ? button("Set NULL", () => save(null), "small") : null, button("Cancel", close, "small")), message);
    input.focus();
  }

  function insertRow() {
    const fields = data.columns.filter(c => !c.generated);
    const rows = fields.map(c => {
      const mode = h("select", { "aria-label": c.name + " mode" }, h("option", { value: "default" }, "Default"), h("option", { value: "value" }, "Value"),
        c.nullable ? h("option", { value: "null" }, "NULL") : null);
      const input = h("input", { class: "code", "aria-label": c.name, oninput: () => { mode.value = "value"; } });
      return { c, mode, input, node: h("label", {}, `${c.name} (${c.type})`, h("div", { class: "pair" }, input, mode)) };
    });
    ask("Insert a row into " + table, [], "Insert row", async () => {
      const values = {};
      for (const r of rows) if (r.mode.value !== "default") values[r.c.name] = r.mode.value === "null" ? null : r.input.value;
      await call("insert", { table, values });
      toast("Row inserted"); reload();
    }, { intro: h("div", { class: "form" }, rows.map(r => r.node)) });
  }

  function removeRows() {
    const keys = [...selected].map(i => data.keys[i]);
    confirm("Delete rows", `Delete ${keys.length} row${keys.length === 1 ? "" : "s"} from ${table}? This cannot be undone.`, "Delete rows", async () => {
      await call("delete", { table, keys }); toast("Deleted"); reload();
    });
  }
  fill(out, h("p", { class: "muted" }, "Loading…"));
  await reload();
}

export const columnTypes = () => isPg()
  ? ["integer", "bigint", "smallint", "numeric(12,2)", "real", "double precision", "boolean", "text", "varchar(255)", "date", "timestamp", "timestamptz", "uuid", "jsonb", "bytea"]
  : ["int", "bigint", "smallint", "decimal(12,2)", "float", "double", "tinyint(1)", "text", "varchar(255)", "date", "datetime", "timestamp", "json", "longblob"];
export const typeList = () => h("datalist", { id: "types" }, columnTypes().map(t => h("option", { value: t })));

async function structureTab(el, table, loaded) {
  await load(el, async () => {
    const s = await call("structure", { table });
    const again = () => { refresh(); };
    const act = (name, args) => async () => { await call(name, { table, ...args }); toast("Done"); again(); };
    const names = s.columns.map(c => c.name);

    const addColumn = () => ask("Add column", [{ name: "name", label: "Name", required: true },
      { name: "type", label: "Type", required: true, value: columnTypes()[0] }, { name: "nullable", label: "Allow NULL", type: "checkbox", value: true },
      { name: "default", label: "Default (SQL expression)", placeholder: "e.g. 0, 'new', now()" }], "Add column",
      v => act("tableAction", { action: "addColumn", column: v })());

    const indexForm = old => ask(old ? "Modify index " + old.name : "Create index", [
      { name: "name", label: "Name", value: old && !old.primary ? old.name : "" },
      { name: "columns", label: "Columns, comma separated, in order", value: old ? old.columns.join(", ") : "", hint: "Columns: " + names.join(", ") + (isPg() ? "" : ". Prefix length: name(20)") },
      { name: "expression", label: "Or an expression", placeholder: isPg() ? "lower(email)" : "(price * 2)" },
      { name: "method", label: "Method", type: "select", options: ["", ...(isPg() ? ["btree", "hash", "gin", "gist", "brin"] : ["BTREE", "HASH", "FULLTEXT", "SPATIAL"])], value: "" },
      { name: "unique", label: "Unique", type: "checkbox", value: old?.unique }, { name: "primary", label: "Primary key", type: "checkbox", value: old?.primary }],
      old ? "Save index" : "Create index", v => act("indexAction", { action: old ? "replace" : "create", name: old?.name,
        index: { ...v, columns: v.columns.split(",").map(x => x.trim()).filter(Boolean) } })(),
      { intro: old && isPg() && /WHERE|\(\(/.test(old.definition) ? h("div", { class: "note" }, "This index has an expression or condition. Check the definition before replacing it: " + old.definition) : null });

    const foreignKey = () => {
      const others = loaded.tables.filter(t => t.type === "table").map(t => t.name);
      const rules = ["", "CASCADE", "RESTRICT", "SET NULL", "NO ACTION"];
      ask("Add foreign key", [{ name: "name", label: "Constraint name (optional)" },
        { name: "columns", label: "Columns here, comma separated", required: true, hint: "Columns: " + names.join(", ") },
        { name: "refTable", label: "References table", type: "select", options: others, value: others[0] },
        { name: "refColumns", label: "Referenced columns", required: true, value: "id" },
        { name: "onDelete", label: "On delete", type: "select", options: rules }, { name: "onUpdate", label: "On update", type: "select", options: rules }], "Add foreign key",
        v => act("tableAction", { ...v, action: "addForeignKey", columns: v.columns.split(",").map(x => x.trim()).filter(Boolean), refColumns: v.refColumns.split(",").map(x => x.trim()).filter(Boolean) })());
    };
    const w = writable();
    const diagram = h("div", {});
    const outgoing = s.foreignKeys;
    fill(el,
      h("div", { class: "head" }, h("h2", {}, "Columns"), h("span", { class: "grow" }), w ? button("Add column", addColumn) : null),
      listTable([["Name", c => c.name, "mono"], ["Type", c => c.type, "mono"], ["Null", c => c.nullable ? "yes" : "no"],
        ["Default", c => c.default === null ? "" : c.default, "wrap mono"], ["Extra", c => [c.key, c.extra].filter(Boolean).join(", ")], ["Comment", c => c.comment, "wrap"],
        ["", c => w ? [button("Rename", () => ask("Rename column " + c.name, [{ name: "newName", label: "New name", value: c.name, required: true }], "Rename", v => act("tableAction", { action: "renameColumn", name: c.name, newName: v.newName })()), "small"), " ",
          button("Drop", () => confirmName("Drop column", `Dropping ${c.name} deletes its data.`, c.name, "Drop column", act("tableAction", { action: "dropColumn", name: c.name })), "small danger")] : null, "acts"]], s.columns),
      h("div", { class: "head" }, h("h2", {}, "Indexes"), h("span", { class: "grow" }), w ? button("Create index", () => indexForm(null)) : null),
      listTable([["Name", i => i.name, "mono"], ["Columns", i => i.columns.join(", "), "wrap mono"], ["Kind", i => [i.primary ? "primary" : i.unique ? "unique" : "", i.method].filter(Boolean).join(" ")],
        ["Size", i => bytes(i.size || "")], ["Definition", i => i.definition || "", "wrap mono"],
        ["", i => w ? [button("Modify", () => indexForm(i), "small"), " ", button("Drop", () => confirm("Drop index", `Drop index ${i.name}?`, "Drop index", act("indexAction", { action: "drop", name: i.name })), "small danger")] : null, "acts"]], s.indexes, "No indexes."),
      h("div", { class: "head" }, h("h2", {}, "Foreign keys"), h("span", { class: "grow" }), w ? button("Add foreign key", foreignKey) : null),
      listTable([["Name", f => f.name, "mono"], ["From", f => `${f.from_table} (${f.from_columns})`, "wrap mono"], ["To", f => `${f.to_table} (${f.to_columns})`, "wrap mono"], ["Rules", f => f.definition, "wrap mono"],
        ["", f => w && f.from_table === table && f.from_schema === (A.schema || A.db) ? button("Drop", () => confirm("Drop foreign key", `Drop ${f.name}?`, "Drop", act("tableAction", { action: "dropForeignKey", name: f.name })), "small danger") : null, "acts"]], outgoing, "No relationships."),
      s.constraints.length ? [h("h2", {}, "Constraints"), listTable([["Name", c => c.name, "mono"], ["Definition", c => c.definition, "wrap mono"],
        ["", c => w ? button("Drop", () => confirm("Drop constraint", `Drop ${c.name}?`, "Drop", act("tableAction", { action: "dropConstraint", name: c.name })), "small danger") : null, "acts"]], s.constraints)] : null,
      s.triggers.length ? [h("h2", {}, "Triggers"), listTable([["Name", t => t.name, "mono"], ["Definition", t => t.definition, "wrap mono"]], s.triggers)] : null,
      outgoing.length ? [h("h2", {}, "Relationship diagram"), diagram] : null);
    if (outgoing.length) drawDiagram(diagram, await call("relations"), table);
  });
}

async function ddlTab(el, table) {
  await load(el, async () => {
    const r = await call("ddl", { table });
    fill(el, h("div", { class: "toolbar" }, button("Download structure", () => download("dump", { tables: [table], data: false })),
      button("Download with data", () => download("dump", { tables: [table] })),
      button("Open in SQL editor", () => openSql(r.sql))), codeBlock(r.sql));
  });
}

function operationsTab(el, table, meta) {
  if (!writable()) return fill(el, h("div", { class: "note" }, "Admiral is in read-only mode."));
  const isView = meta.type.includes("view");
  const act = (args, then) => async () => { await call("tableAction", { table, ...args }); toast("Done"); then(); };
  const cascade = isPg() ? [{ name: "cascade", label: "Also drop or empty dependent objects (CASCADE)", type: "checkbox" }] : [];
  fill(el, h("div", { class: "actions" },
    button("Rename", () => ask("Rename " + table, [{ name: "newName", label: "New name", value: table, required: true }], "Rename",
      v => act({ action: "rename", newName: v.newName }, () => { go({ v: "table", t: v.newName }); refresh(); })())),
    !isView ? button("Empty table", () => confirmName("Empty table", `Every row of ${table} will be deleted.`, table, "Empty table",
      v => act({ action: "truncate", cascade: v.cascade }, () => go({ v: "table", t: table }))(), cascade), "danger") : null,
    button("Drop " + meta.type, () => confirmName("Drop " + meta.type, `${table} will be removed permanently.`, table, "Drop",
      v => act({ action: "drop", kind: meta.type, cascade: v.cascade }, () => { go({ v: "home" }); refresh(); })(), cascade), "danger")));
}

// --- relationship diagram --------------------------------------------------------

const NS = "http://www.w3.org/2000/svg";
function svg(tag, attrs, ...kids) {
  const el = document.createElementNS(NS, tag);
  for (const [k, v] of Object.entries(attrs)) el.setAttribute(k, v);
  el.append(...kids);
  return el;
}

export function drawDiagram(el, data, focus) {
  const here = data.schema;
  const links = data.foreignKeys.filter(f => f.from_schema === here && f.to_schema === here);
  let tables = data.tables;
  if (focus) {
    const near = new Set([focus]);
    links.forEach(f => { if (f.from_table === focus) near.add(f.to_table); if (f.to_table === focus) near.add(f.from_table); });
    tables = tables.filter(t => near.has(t.name));
  }
  if (!tables.length) return fill(el, h("div", { class: "empty" }, "There are no tables to draw."));
  const limit = tables.length > 150;
  if (limit) tables = tables.slice(0, 150);
  const byName = new Map(tables.map(t => [t.name, t]));
  const shown = links.filter(f => byName.has(f.from_table) && byName.has(f.to_table));
  const level = new Map();
  const depth = (name, seen) => {
    if (level.has(name)) return level.get(name);
    if (seen.has(name)) return 0;
    seen.add(name);
    let d = 0;
    shown.filter(f => f.from_table === name && f.to_table !== name).forEach(f => { d = Math.max(d, depth(f.to_table, seen) + 1); });
    seen.delete(name); level.set(name, d); return d;
  };
  tables.forEach(t => depth(t.name, new Set()));
  const linked = new Set(shown.flatMap(f => [f.from_table, f.to_table]));
  const W = 230, GAP = 90, ROW = 18, HEAD = 26, MAXH = 1400;
  const boxes = new Map();
  const columns = [];
  const ordered = [...tables].sort((a, b) => (linked.has(b.name) - linked.has(a.name)) || level.get(a.name) - level.get(b.name) || a.name.localeCompare(b.name));
  const lane = new Map();
  for (const t of ordered) {
    const fks = new Set(shown.filter(f => f.from_table === t.name).flatMap(f => f.from_columns.split(", ")));
    const list = t.columns.filter((c, i) => i < 12 || fks.has(c));
    const height = HEAD + ROW * (list.length + (list.length < t.columns.length ? 1 : 0)) + 6;
    const group = linked.has(t.name) ? "l" + level.get(t.name) : "free";
    let col = lane.get(group);
    if (col === undefined || columns[col] + height > MAXH) { col = columns.push(12) - 1; lane.set(group, col); }
    boxes.set(t.name, { t, list, fks, x: 12 + col * (W + GAP), y: columns[col], height });
    columns[col] += height + 24;
  }
  const width = columns.length * (W + GAP) + 12, height = Math.max(...columns) + 12;
  const root = svg("svg", { width, height, viewBox: `0 0 ${width} ${height}`, role: "img", "aria-label": "Table relationships" });
  const rowY = (b, column) => { const i = b.list.indexOf(column); return b.y + HEAD + ROW * (i < 0 ? 0 : i) + 11; };
  for (const f of shown) {
    const a = boxes.get(f.from_table), b = boxes.get(f.to_table);
    const right = b.x > a.x;
    const x1 = right ? a.x + W : a.x, x2 = b.x < a.x ? b.x + W : b.x === a.x ? b.x : b.x;
    const y1 = rowY(a, f.from_columns.split(", ")[0]), y2 = rowY(b, f.to_columns.split(", ")[0]);
    const bend = a.x === b.x ? -50 : (x2 - x1) / 2;
    const path = svg("path", { class: "edge", d: a.x === b.x ? `M${x1},${y1} C${x1 + bend},${y1} ${x2 + bend},${y2} ${x2},${y2}` : `M${x1},${y1} C${x1 + bend},${y1} ${x2 - bend},${y2} ${x2},${y2}` });
    path.append(svg("title", {}, `${f.name}: ${f.from_table}(${f.from_columns}) → ${f.to_table}(${f.to_columns})`));
    root.append(path, svg("circle", { class: "end", cx: x2, cy: y2, r: 4 }));
  }
  const clip = s => s.length > 28 ? s.slice(0, 27) + "…" : s;
  for (const b of boxes.values()) {
    const title = svg("text", { class: "title-text", x: b.x + 9, y: b.y + 17 }, clip(b.t.name));
    title.style.fill = "var(--bar-ink)";
    title.addEventListener("click", () => go({ v: "table", t: b.t.name, tab: "structure" }));
    root.append(svg("rect", { class: "box" + (b.t.name === focus ? " focus" : ""), x: b.x, y: b.y, width: W, height: b.height, rx: 5 }),
      svg("rect", { class: "title", x: b.x + 1, y: b.y + 1, width: W - 2, height: HEAD - 2, rx: 4 }), title,
      ...b.list.map((c, i) => svg("text", { class: b.fks.has(c) ? "fk" : "", x: b.x + 9, y: b.y + HEAD + ROW * i + 15 }, clip(c))));
    if (b.list.length < b.t.columns.length) root.append(svg("text", { x: b.x + 9, y: b.y + HEAD + ROW * b.list.length + 15 }, `… ${b.t.columns.length - b.list.length} more`));
  }
  fill(el, limit ? h("div", { class: "note" }, "Showing the first 150 tables.") : null, h("div", { class: "diagram" }, root));
}

export async function diagramView(el) {
  const body = h("div", {});
  fill(el, h("div", { class: "head" }, h("h1", {}, "Relationships"), h("span", { class: "muted" }, A.schema || A.db)), body);
  await load(body, async () => {
    const r = await call("relations");
    const holder = h("div", {});
    fill(body, holder, h("h2", {}, "Foreign keys"), listTable([["Name", f => f.name, "mono"], ["From", f => `${f.from_schema}.${f.from_table} (${f.from_columns})`, "wrap mono"],
      ["To", f => `${f.to_schema}.${f.to_table} (${f.to_columns})`, "wrap mono"], ["Rules", f => f.definition, "wrap mono"]], r.foreignKeys, "No foreign keys in this schema."));
    drawDiagram(holder, r);
  });
}
