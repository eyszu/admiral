// Small DOM, network and dialog helpers shared by the interface.
export const A = { info: null, db: "", schema: "", pendingSql: "", onExpired: null };

export function h(tag, props, ...kids) {
  const el = document.createElement(tag);
  for (const [k, v] of Object.entries(props || {})) {
    if (v === null || v === undefined || v === false) continue;
    if (k.startsWith("on")) el.addEventListener(k.slice(2), v);
    else if (k === "class") el.className = v;
    else if (k === "value" || k === "checked" || k === "selected") el[k] = v;
    else el.setAttribute(k, v === true ? "" : v);
  }
  // A select's value only sticks once its options exist.
  add(el, kids);
  if (tag === "select" && props && props.value !== undefined) el.value = props.value;
  return el;
}
export function add(el, kids) {
  for (const k of kids.flat(Infinity)) {
    if (k === null || k === undefined || k === false) continue;
    el.append(k instanceof Node ? k : document.createTextNode(String(k)));
  }
  return el;
}
export const fill = (el, ...kids) => { el.replaceChildren(); return add(el, kids); };

export class Failure extends Error {
  constructor(error, status) { super(error.message || "request failed"); this.error = error; this.status = status; }
}

async function answer(response) {
  let data;
  try { data = await response.json(); }
  catch { throw new Failure({ message: `Admiral answered ${response.status}` }, response.status); }
  if (!response.ok) {
    const error = typeof data.error === "string" ? { message: data.error } : data.error || {};
    if (response.status === 401 && A.info && A.info.authed && A.onExpired) A.onExpired();
    if (response.status === 409 && /not connected/.test(error.message) && A.onExpired) A.onExpired();
    throw new Failure(error, response.status);
  }
  if (data.csrf) A.info = data;
  return data;
}
async function send(url, options) {
  let response;
  try { response = await fetch(url, options); }
  catch { throw new Failure({ message: "Cannot reach Admiral. Is it still running?" }, 0); }
  return answer(response);
}
export const session = () => send("/api/session", {});
export const api = (name, args = {}) => send("/api/" + name, {
  method: "POST", headers: { "Content-Type": "application/json", "X-CSRF": A.info.csrf }, body: JSON.stringify(args),
});
/** API call about the current database and schema. */
export const call = (name, args = {}) => api(name, { db: A.db, schema: A.schema, ...args });

export function upload(kind, file, args) {
  const body = new FormData();
  body.append("args", JSON.stringify({ db: A.db, schema: A.schema, ...args }));
  body.append("file", file, "upload");
  return send("/api/upload/" + kind, { method: "POST", headers: { "X-CSRF": A.info.csrf }, body });
}

/** A real form post, so the browser streams the file to disk. */
export function download(kind, args) {
  const form = h("form", { method: "post", action: "/download/" + kind, target: "_blank" },
    h("input", { type: "hidden", name: "csrf", value: A.info.csrf }),
    h("input", { type: "hidden", name: "args", value: JSON.stringify({ db: A.db, schema: A.schema, ...args }) }));
  document.body.append(form);
  form.submit();
  form.remove();
}

export function toast(message, bad = false) {
  const el = h("div", { class: "toast" + (bad ? " bad" : "") }, message);
  document.getElementById("toasts").append(el);
  setTimeout(() => el.remove(), bad ? 9000 : 3500);
}

export function errorBox(e) {
  const x = e.error || e;
  return h("div", { class: "error", role: "alert" }, h("strong", {}, x.message || String(e)),
    x.report && x.report !== x.message ? h("pre", {}, x.report) : x.hint ? h("div", {}, x.hint) : null);
}

/** Runs an action, reporting failure as a toast. */
export async function attempt(fn, success) {
  try { const r = await fn(); if (success) toast(success); return r; }
  catch (e) { toast(e.message, true); return undefined; }
}

export async function load(el, fn) {
  fill(el, h("p", { class: "muted" }, "Loading…"));
  try { await fn(); } catch (e) { fill(el, errorBox(e)); }
}

export function dialog(title, content, { wide = false } = {}) {
  const d = h("dialog", { class: wide ? "wide" : "" }, h("h3", {}, title), content);
  document.body.append(d);
  d.addEventListener("close", () => d.remove());
  d.showModal();
  return d;
}

function control(f) {
  if (f.type === "select")
    return h("select", { name: f.name, value: f.value ?? "" },
      f.options.map(o => typeof o === "string" ? h("option", { value: o }, o) : h("option", { value: o[0] }, o[1])));
  if (f.type === "textarea") return h("textarea", { name: f.name, rows: f.rows || 4, class: "code", spellcheck: "false", value: f.value ?? "" });
  if (f.type === "checks")
    return h("div", { class: "checks" + (f.column ? " column" : "") }, f.options.map(o =>
      h("label", {}, h("input", { type: "checkbox", name: f.name, value: o, checked: (f.value || []).includes(o) }), o)));
  return h("input", { name: f.name, type: f.type || "text", value: f.value ?? "", required: f.required, placeholder: f.placeholder,
    autocomplete: f.type === "password" ? "new-password" : "off", spellcheck: "false" });
}

/** A dialog with fields. Resolves true once `submit` succeeds, false on cancel. */
export function ask(title, fields, label, submit, { danger = false, intro = null, wide = false } = {}) {
  return new Promise(resolve => {
    const out = h("div", {});
    const controls = fields.map(f => {
      const c = control(f);
      let node;
      if (f.type === "checkbox") { c.checked = !!f.value; node = h("label", { class: "check" }, c, f.label); }
      else if (f.type === "checks") node = h("div", {}, h("div", { class: "muted" }, f.label), c);
      else node = h("label", {}, f.label, c, f.hint ? h("small", {}, f.hint) : null);
      return [f, c, node];
    });
    const go = h("button", { type: "submit", class: danger ? "danger" : "primary" }, label);
    let done = false;
    const form = h("form", { class: "form", onsubmit: async ev => {
      ev.preventDefault();
      const values = {};
      for (const [f, c] of controls)
        values[f.name] = f.type === "checkbox" ? c.checked
          : f.type === "checks" ? [...c.querySelectorAll("input:checked")].map(i => i.value) : c.value;
      go.disabled = true;
      fill(out);
      try { await submit(values); done = true; d.close(); }
      catch (e) { fill(out, errorBox(e)); go.disabled = false; }
    } }, intro, controls.map(c => c[2]), out,
      h("div", { class: "actions end" }, h("button", { type: "button", onclick: () => d.close() }, "Cancel"), go));
    const d = dialog(title, form, { wide });
    d.addEventListener("close", () => resolve(done));
  });
}

export const confirm = (title, text, label, action) => ask(title, [], label, action, { danger: true, intro: h("p", {}, text) });

export const confirmName = (title, text, name, label, action, extra = []) =>
  ask(title, [{ name: "confirm", label: `Type ${name} to confirm`, required: true }, ...extra], label, v => {
    if (v.confirm !== name) throw new Error("The name does not match.");
    return action(v);
  }, { danger: true, intro: h("p", {}, text) });

export function bytes(n) {
  if (n === null || n === undefined || n === "") return "";
  let v = Number(n), i = 0;
  const units = ["B", "KB", "MB", "GB", "TB"];
  while (v >= 1024 && i < 4) { v /= 1024; i++; }
  return (i ? v.toFixed(v < 10 ? 1 : 0) : v) + " " + units[i];
}

export function cellText(v) {
  if (v === null) return h("span", { class: "null" }, "NULL");
  if (typeof v === "object") {
    if (v.$bin !== undefined) return h("span", { class: "bin" }, `binary, ${bytes(v.$bin)}: ${v.hex.slice(0, 24)}…`);
    if (v.$long !== undefined) return v.$long.slice(0, 300) + "…";
    return JSON.stringify(v);
  }
  const s = String(v);
  return s.length > 300 ? s.slice(0, 300) + "…" : s;
}

/** A read-only table. `cols` are [title, row => content, class]. */
export function listTable(cols, rows, empty = "Nothing here yet.", tall = false) {
  if (!rows.length) return h("div", { class: "scroll" }, h("div", { class: "empty" }, empty));
  return h("div", { class: "scroll" + (tall ? " tall" : "") }, h("table", {},
    h("thead", {}, h("tr", {}, cols.map(c => h("th", {}, c[0])))),
    h("tbody", {}, rows.map(r => h("tr", {}, cols.map(c => h("td", { class: c[2] || "" }, c[1](r))))))));
}
export const button = (label, onclick, cls = "", title) => h("button", { type: "button", class: cls, onclick, title }, label);
export const writable = () => !A.info.readOnly;

export function store(key, fallback) {
  try { const v = localStorage.getItem("admiral." + key); return v === null ? fallback : JSON.parse(v); }
  catch { return fallback; }
}
export function keep(key, value) {
  try { localStorage.setItem("admiral." + key, JSON.stringify(value)); } catch { /* private window */ }
}
export const isPg = () => A.info.server.driver === "postgres";
export const link = params => "#" + new URLSearchParams({ db: A.db, schema: A.schema, ...params });
export const go = params => { location.hash = link(params); };
