// SQL highlighting, completion, formatting and the editor page.
import { A, h, fill, api, call, download, toast, attempt, errorBox, store, keep, button, cellText, isPg, ask, dialog } from "./util.js";
import { refresh } from "./app.js";

const KEYWORDS = new Set(("add all alter analyze and any as asc auto_increment before after begin between bigint binary blob boolean both by call cascade case cast char check collate column commit constraint create cross current_date current_time current_timestamp database databases date datetime decimal declare default deferrable delete delimiter desc describe distinct do double drop each else elseif end engine enum escape except exists explain false fetch float for foreign from full function grant group having if ignore ilike in index inner insert int integer intersect interval into is join json jsonb key language lateral leading left like limit lock materialized modify natural not null numeric offset on only or order outer over partition primary procedure references rename replace restrict return returning returns revoke right rollback row rows schema select serial set show smallint start table tables temporary text then timestamp tinyint to trailing transaction trigger true truncate union unique unsigned update use user using values varchar view when where while window with").split(" "));
const FUNCTIONS = "count sum avg min max coalesce nullif concat lower upper length substring trim replace round floor ceil abs now date_trunc extract to_char string_agg array_agg group_concat json_extract ifnull greatest least row_number rank dense_rank lag lead".split(" ");

export function tokenize(sql, mysql) {
  const out = [];
  let i = 0;
  const n = sql.length;
  const push = (type, end) => { out.push({ type, text: sql.slice(i, end) }); i = end; };
  const until = (from, mark) => { const j = sql.indexOf(mark, from); return j < 0 ? n : j + mark.length; };
  while (i < n) {
    const c = sql[i], d = sql[i + 1];
    if (/\s/.test(c)) { let j = i + 1; while (j < n && /\s/.test(sql[j])) j++; push("w", j); }
    else if ((c === "-" && d === "-") || (mysql && c === "#")) { let j = sql.indexOf("\n", i); push("c", j < 0 ? n : j); }
    else if (c === "/" && d === "*") push("c", until(i + 2, "*/"));
    else if (c === "'" || c === '"' || c === "`") {
      const escapes = (mysql && c !== "`") || (c === "'" && /[eE]/.test(sql[i - 1] || "") && !/\w/.test(sql[i - 2] || ""));
      let j = i + 1;
      while (j < n) {
        if (escapes && sql[j] === "\\") j += 2;
        else if (sql[j] === c) { if (sql[j + 1] === c) j += 2; else { j++; break; } }
        else j++;
      }
      push(c === "'" || (mysql && c === '"') ? "s" : "q", Math.min(j, n));
    }
    else if (!mysql && c === "$" && /^\$([A-Za-z_]\w*)?\$/.test(sql.slice(i, i + 70))) {
      const tag = sql.slice(i).match(/^\$([A-Za-z_]\w*)?\$/)[0]; push("s", until(i + tag.length, tag));
    }
    else if (/[0-9]/.test(c)) { let j = i + 1; while (j < n && /[0-9a-zA-Z_.]/.test(sql[j])) j++; push("n", j); }
    else if (/[A-Za-z_\u0080-￿]/.test(c)) {
      let j = i + 1; while (j < n && /[A-Za-z0-9_$\u0080-￿]/.test(sql[j])) j++;
      const word = sql.slice(i, j).toLowerCase();
      push(KEYWORDS.has(word) ? "k" : sql[j] === "(" ? "f" : "i", j);
    }
    else push("p", i + 1);
  }
  return out;
}

export function highlight(sql) {
  const f = document.createDocumentFragment();
  if (sql.length > 150000) { f.append(sql); return f; }
  for (const t of tokenize(sql, !isPg()))
    f.append("ksncfq".includes(t.type) ? h("span", { class: "t-" + t.type }, t.text) : t.text);
  return f;
}
export const codeBlock = sql => h("div", { class: "codebox" }, h("pre", {}, highlight(sql)));

/** Re-lays out whitespace and capitalises clause words; nothing else changes. */
export function format(sql) {
  const mysql = !isPg();
  if (/^\s*delimiter\s/im.test(sql)) throw new Error("Scripts using DELIMITER are left as written.");
  const tokens = [];
  let gap = false;
  for (const t of tokenize(sql, mysql)) {
    if (t.type === "w") gap = true; else { tokens.push({ ...t, gap }); gap = false; }
  }
  const starts = new Set("select from where having limit offset union except intersect values returning set window".split(" "));
  const joins = new Set(["join", "left", "right", "inner", "full", "cross", "natural"]);
  const upper = new Set([...starts, ...joins, ..."insert into update delete create alter drop table and or on as by group order outer not null is in like between exists case when then else end distinct asc desc with".split(" ")]);
  let out = "", depth = 0, between = false;
  const parens = [], clause = [""];
  const line = extra => { out = out.replace(/[ \t]+$/, ""); if (out && !out.endsWith("\n")) out += "\n"; out += "  ".repeat(depth + extra); };
  tokens.forEach((t, i) => {
    const word = t.type === "k" ? t.text.toLowerCase() : "";
    const prev = i ? tokens[i - 1] : null, prevWord = prev && prev.type === "k" ? prev.text.toLowerCase() : "";
    const next = tokens[i + 1] && tokens[i + 1].text.toLowerCase();
    let broke = false;
    if (t.text === ")") { const sub = parens.pop(); if (sub) { depth--; clause.pop(); line(0); broke = true; } }
    if (prev && prev.type === "c" && !prev.text.startsWith("/*")) { line(0); broke = true; }
    if (word && !broke) {
      const afterDot = prev && prev.text === ".";
      if (!afterDot && ((starts.has(word) && !(word === "from" && prevWord === "delete") && !(word === "set" && clause.at(-1) === "alter")) ||
          ((word === "group" || word === "order") && next === "by" && !parensInline()) ||
          ["insert", "update", "delete"].includes(word) && (!prev || prev.text === ";" || prev.text === ")") ||
          (joins.has(word) && !joins.has(prevWord) && prevWord !== "outer" && !(next === "(")))) {
        if (out && !(prev && prev.text === "(" && !parens.at(-1))) { line(0); broke = true; }
      } else if ((word === "and" && !between) || word === "or") { if (!parensInline()) { line(1); broke = true; } }
      if (word === "between") between = true; else if (word === "and") between = false;
      if (["select", "from", "where", "set", "values", "order", "group", "alter"].includes(word)) clause[clause.length - 1] = word;
    }
    if (!broke && out && !out.endsWith("\n") && !out.endsWith("  ") && t.gap) out += " ";
    out += word && upper.has(word) && !(prev && prev.text === ".") && next !== "." ? t.text.toUpperCase() : t.text;
    if (t.text === "(") { const sub = next === "select" || next === "with"; parens.push(sub); if (sub) { depth++; clause.push(""); line(0); } }
    else if (t.text === "," && !parensInline() && clause.at(-1) === "select") line(1);
    else if (t.text === ";") { depth = 0; parens.length = 0; clause.length = 1; clause[0] = ""; out += "\n"; line(0); }
  });
  function parensInline() { return parens.length > 0 && !parens.at(-1); }
  return out.trim() + "\n";
}

// --- completion ----------------------------------------------------------------

const catalog = new Map();
export const forgetCompletions = () => catalog.clear();
function completions() {
  const key = A.db;
  if (!catalog.has(key)) {
    const data = { tables: [], functions: [] };
    catalog.set(key, data);
    call("completion").then(r => Object.assign(data, r)).catch(() => catalog.delete(key));
  }
  return catalog.get(key);
}
const quoteName = name => {
  if (/^[a-z_][a-z0-9_$]*$/.test(name) || (!isPg() && /^\w+$/.test(name))) return name;
  return isPg() ? '"' + name.replace(/"/g, '""') + '"' : "`" + name.replace(/`/g, "``") + "`";
};
const bare = s => s.replace(/^["`]|["`]$/g, "");

function suggestionsFor(sql, at, forced) {
  const before = sql.slice(0, at);
  const word = before.match(/[A-Za-z_]\w*$/)?.[0] || "";
  const head = before.slice(0, before.length - word.length);
  const qualifier = head.match(/(["`]?[\w$]+["`]?)\.$/)?.[1];
  if (!word && !qualifier && !forced) return null;
  const last = tokenize(before, !isPg()).at(-1);
  if (last && (last.type === "s" || last.type === "c")) return null;
  const data = completions();
  const start = before.lastIndexOf(";") + 1, end = sql.indexOf(";", at);
  const statement = sql.slice(start, end < 0 ? sql.length : end);
  const refs = new Map();
  const re = /\b(?:from|join|update|into)\s+((?:["`]?[\w$]+["`]?\.)?["`]?[\w$]+["`]?)(?:\s+(?:as\s+)?(?!(?:where|join|on|set|left|right|inner|group|order|limit|values|cross|full)\b)([A-Za-z_]\w*))?/gi;
  for (const m of statement.matchAll(re)) {
    const name = bare(m[1].split(".").pop());
    const table = data.tables.find(t => t.name.toLowerCase() === name.toLowerCase() && (!isPg() || t.schema === A.schema))
      || data.tables.find(t => t.name.toLowerCase() === name.toLowerCase());
    if (table) { refs.set(name.toLowerCase(), table); if (m[2]) refs.set(m[2].toLowerCase(), table); }
  }
  const items = [];
  const push = (text, kind, insert = text) => items.push({ text, kind, insert });
  if (qualifier) {
    const q = bare(qualifier).toLowerCase();
    const table = refs.get(q) || data.tables.find(t => t.name.toLowerCase() === q);
    if (table) table.columns.forEach(c => push(c, "column", quoteName(c)));
    else data.tables.filter(t => t.schema.toLowerCase() === q).forEach(t => push(t.name, "table", quoteName(t.name)));
  } else {
    const wantsTable = /\b(from|join|update|into|table|describe)\s+$/i.test(head);
    const tables = () => data.tables.forEach(t => push(t.name, isPg() && t.schema !== A.schema ? t.schema : "table",
      (isPg() && t.schema !== A.schema && t.schema !== "public" ? quoteName(t.schema) + "." : "") + quoteName(t.name)));
    if (wantsTable) tables();
    else {
      new Set(refs.values()).forEach(t => t.columns.forEach(c => push(c, t.name, quoteName(c))));
      refs.forEach((t, alias) => alias !== t.name.toLowerCase() && push(alias, "alias"));
      tables();
      KEYWORDS.forEach(k => push(k.toUpperCase(), "keyword"));
      FUNCTIONS.concat(data.functions).forEach(f => push(f, "function", f + "("));
    }
  }
  const w = word.toLowerCase();
  const seen = new Set();
  const found = items.filter(x => x.text.toLowerCase().startsWith(w) && x.text.toLowerCase() !== w && !seen.has(x.insert) && seen.add(x.insert)).slice(0, 12);
  return found.length ? { items: found, from: at - word.length } : null;
}

export function createEditor({ value = "", onRun, onChange, large = false, label = "SQL" } = {}) {
  const layer = h("pre", { "aria-hidden": "true" });
  const area = h("textarea", { "aria-label": label, spellcheck: "false", autocapitalize: "off", autocomplete: "off", wrap: "off", value });
  const el = h("div", { class: "editor" + (large ? " large" : "") }, layer, area);
  let popup = null, state = null, chosen = 0;
  const paint = () => { fill(layer, highlight(area.value), "\n "); sync(); };
  const sync = () => { layer.scrollTop = area.scrollTop; layer.scrollLeft = area.scrollLeft; };
  const close = () => { popup?.remove(); popup = null; state = null; };
  function caret() {
    const before = area.value.slice(0, area.selectionStart).split("\n");
    const probe = h("span", { class: "mono" }, "0".repeat(20));
    layer.append(probe); probe.style.fontSize = "13px";
    const width = probe.getBoundingClientRect().width / 20; probe.remove();
    const box = area.getBoundingClientRect();
    const column = before.at(-1).replace(/\t/g, "  ").length;
    return { x: box.left + 12 + column * width - area.scrollLeft, y: box.top + 10 + before.length * 20 - area.scrollTop };
  }
  function draw() {
    fill(popup, state.items.map((s, i) => h("div", { class: i === chosen ? "on" : "", role: "option",
      onmousedown: e => { e.preventDefault(); chosen = i; accept(); } }, h("span", {}, s.text), h("small", {}, s.kind))));
    popup.children[chosen].scrollIntoView({ block: "nearest" });
  }
  function suggest(forced) {
    const s = area.selectionStart === area.selectionEnd ? suggestionsFor(area.value, area.selectionStart, forced) : null;
    if (!s) return close();
    state = s; chosen = 0;
    if (!popup) { popup = h("div", { class: "suggest", role: "listbox" }); (el.closest("dialog") || document.body).append(popup); }
    const p = caret();
    popup.style.left = Math.max(8, Math.min(p.x, innerWidth - 300)) + "px";
    popup.style.top = (p.y + 250 > innerHeight ? Math.max(8, p.y - 24 - Math.min(240, state.items.length * 23 + 8)) : p.y + 2) + "px";
    draw();
  }
  function accept() {
    const text = state.items[chosen].insert;
    area.setRangeText(text, state.from, area.selectionStart, "end");
    close(); changed(); area.focus();
  }
  function changed() { paint(); onChange?.(area.value); }
  area.addEventListener("input", e => { changed(); if (e.inputType?.startsWith("insert") && e.inputType !== "insertFromPaste") suggest(false); else if (popup) suggest(false); });
  area.addEventListener("scroll", () => { sync(); close(); });
  area.addEventListener("blur", close);
  area.addEventListener("mousedown", close);
  area.addEventListener("keydown", e => {
    if (popup) {
      if (e.key === "ArrowDown" || e.key === "ArrowUp") { e.preventDefault(); chosen = (chosen + (e.key === "ArrowDown" ? 1 : state.items.length - 1)) % state.items.length; return draw(); }
      if ((e.key === "Enter" && !e.ctrlKey && !e.metaKey) || e.key === "Tab") { e.preventDefault(); return accept(); }
      if (e.key === "Escape") { e.preventDefault(); return close(); }
      if (["ArrowLeft", "ArrowRight", "Home", "End"].includes(e.key)) close();
    }
    if (e.key === "Enter" && (e.ctrlKey || e.metaKey)) { e.preventDefault(); close(); onRun?.(); }
    else if (e.key === " " && e.ctrlKey) { e.preventDefault(); suggest(true); }
    else if (e.key === "Tab" && !e.shiftKey) { e.preventDefault(); area.setRangeText("  ", area.selectionStart, area.selectionEnd, "end"); changed(); }
  });
  completions();
  paint();
  return {
    el,
    get value() { return area.value; },
    set value(v) { area.value = v; changed(); },
    selection: () => area.value.slice(area.selectionStart, area.selectionEnd),
    cursor: () => area.selectionStart,
    focus: () => area.focus(),
    goto(line, column) {
      const lines = area.value.split("\n");
      const at = lines.slice(0, line - 1).reduce((n, l) => n + l.length + 1, 0) + Math.max(0, column - 1);
      area.focus(); area.setSelectionRange(at, at + (/^\w+/.exec(area.value.slice(at))?.[0].length || 1));
      area.scrollTop = Math.max(0, (line - 4) * 20); sync();
    },
  };
}

function statementAt(sql, at) {
  let from = 0, offset = 0;
  const tokens = tokenize(sql, !isPg());
  for (const t of tokens) {
    offset += t.text.length;
    if (t.type === "p" && t.text === ";") { if (offset >= at) return sql.slice(from, offset - 1); from = offset; }
  }
  const rest = sql.slice(from);
  return rest.trim() ? rest : sql.slice(sql.lastIndexOf(";", from - 2) + 1, from);
}

const secret = /\b(password|identified\s+(by|with))\b/i;

export async function sqlView(el) {
  const owner = `${A.info.server.kind} ${A.info.server.user}@${A.info.server.address}`;
  const draftKey = "draft." + owner;
  let value = A.pendingSql || store(draftKey, "");
  A.pendingSql = "";
  const results = h("div", {});
  const keepGoing = h("input", { type: "checkbox" });
  let runId = "", offset = 0;
  const editor = createEditor({ value, onRun: () => run(), onChange: v => keep(draftKey, secret.test(v) ? "" : v) });
  const runButton = button("Run", () => run(), "primary", "Ctrl+Enter runs the selection, or everything");
  const stop = button("Stop", () => attempt(() => api("cancel", { runId }), "Cancel requested"), "danger");
  stop.disabled = true;

  async function run(sql) {
    if (runId) return;
    const selected = editor.selection();
    sql = sql || (selected.trim() ? selected : editor.value);
    if (!sql.trim()) return toast("Write a statement first.", true);
    offset = selected.trim() && sql === selected ? editor.value.slice(0, editor.value.indexOf(selected)).split("\n").length - 1 : 0;
    runId = Math.random().toString(36).slice(2) + Date.now().toString(36);
    runButton.disabled = true; stop.disabled = false;
    fill(results, h("p", { class: "muted" }, "Running…"));
    let outcome = "failed";
    try {
      const r = await call("run", { sql, runId, continueOnError: keepGoing.checked });
      outcome = r.failed ? "failed" : "ok";
      show(r);
      if (r.results.some(x => x.ok && /^(create|drop|alter|rename)/i.test(x.sql.trim()))) forgetCompletions();
    } catch (e) { fill(results, errorBox(e)); }
    runId = ""; runButton.disabled = false; stop.disabled = true;
    remember(sql, outcome);
  }

  function show(r) {
    fill(results, h("p", { class: r.failed ? "" : "ok" },
      `${r.ran} of ${r.statements} statement${r.statements === 1 ? "" : "s"} run in ${r.ms.toFixed(1)} ms` + (r.failed ? `, ${r.failed} failed.` : ".")),
      r.note ? h("div", { class: "note" }, r.note) : null,
      r.results.map(x => {
        const head = h("header", {}, h("strong", { class: x.ok ? "ok" : "" }, x.ok ? "Done" : "Failed"),
          h("code", { title: x.sql }, x.sql.replace(/\s+/g, " ").slice(0, 200)), h("span", { class: "muted" }, x.ms.toFixed(1) + " ms"));
        if (!x.ok) return h("section", { class: "result" }, head, errorBox(x.error),
          x.error.line ? button(`Go to line ${x.error.line + offset}`, () => editor.goto(x.error.line + offset, x.error.column), "small") : null);
        if (!x.columns) return h("section", { class: "result" }, head,
          h("div", {}, `${x.affected} row${x.affected === 1 ? "" : "s"} affected` + (x.lastInsertId ? `, last insert id ${x.lastInsertId}.` : ".")));
        for (const format of ["csv", "json", "sql"])
          head.append(button("Export " + format.toUpperCase(), () => download("export", { sql: x.sql, format }), "small", "Runs the statement again and downloads every row"));
        return h("section", { class: "result" }, head,
          h("div", { class: "muted" }, x.truncated ? `Showing ${x.rows.length} of ${x.total} rows. Export to get them all.` : `${x.total} row${x.total === 1 ? "" : "s"}`),
          h("div", { class: "scroll" }, h("table", {}, h("thead", {}, h("tr", {}, x.columns.map(c => h("th", {}, c.name, h("small", {}, c.type))))),
            h("tbody", {}, x.rows.map(row => h("tr", {}, row.map(v => h("td", { class: "v", title: typeof v === "string" ? v.slice(0, 1000) : null }, cellText(v)))))))));
      }));
  }

  function remember(sql, outcome) {
    if (sql.length > 20000) return;
    const text = secret.test(sql) ? "-- statement with a password, not recorded" : sql;
    const history = store("history", []).filter(x => !(x.sql === text && x.owner === owner));
    history.unshift({ sql: text, owner, db: A.db, at: Date.now(), outcome });
    keep("history", history.slice(0, 200));
  }

  function picker(title, key, empty) {
    const box = h("div", { class: "list" });
    const search = h("input", { type: "search", placeholder: "Search", oninput: () => draw() });
    const d = dialog(title, h("div", { class: "form" }, search, box, h("div", { class: "actions end" },
      key === "history" ? button("Clear history", () => { keep("history", store("history", []).filter(x => x.owner !== owner)); draw(); }, "danger") : null,
      button("Close", () => d.close()))), { wide: true });
    function draw() {
      const all = store(key, []);
      const mine = all.filter(x => x.owner === owner && (x.sql + (x.name || "")).toLowerCase().includes(search.value.toLowerCase()));
      fill(box, mine.slice(0, 100).map(x => h("article", {},
        h("div", { class: "muted" }, x.name || new Date(x.at).toLocaleString(), ` — ${x.db || "no database"}`, x.outcome === "failed" ? " — failed" : ""),
        h("pre", {}, x.sql),
        h("div", { class: "actions" }, button("Open", () => { editor.value = x.sql; d.close(); editor.focus(); }, "small"),
          key === "saved" ? button("Delete", () => { keep(key, store(key, []).filter(y => !(y.name === x.name && y.owner === owner))); draw(); }, "small danger") : null))),
        !mine.length ? h("div", { class: "empty" }, empty) : null);
    }
    draw();
  }

  fill(el, h("div", { class: "head" }, h("h1", {}, "SQL editor"), h("span", { class: "muted" }, A.db ? `on ${A.db}${A.schema ? ", schema " + A.schema : ""}` : "no database selected")),
    editor.el,
    h("div", { class: "toolbar" }, runButton, stop,
      button("Explain", () => { const s = (editor.selection().trim() || statementAt(editor.value, editor.cursor())).trim().replace(/;$/, ""); if (s) run("EXPLAIN " + s); }),
      button("Format", () => attempt(() => { editor.value = format(editor.value); })),
      button("History", () => picker("Query history", "history", "Statements you run appear here.")),
      button("Saved", () => picker("Saved queries", "saved", "Save a query to find it here.")),
      button("Save", () => ask("Save query", [{ name: "name", label: "Name", required: true }], "Save", v => {
        if (secret.test(editor.value)) throw new Error("This text contains a password, so it is not stored.");
        keep("saved", [{ name: v.name, sql: editor.value, owner, db: A.db, at: Date.now() }, ...store("saved", []).filter(x => !(x.name === v.name && x.owner === owner))]);
      })),
      h("label", { class: "actions" }, keepGoing, "Continue after errors"),
      h("span", { class: "grow" }), button("Refresh names", () => { refresh(); }, "link")),
    h("div", { class: "muted" }, "Ctrl+Enter runs. Ctrl+Space suggests."), results);
  editor.focus();
}
