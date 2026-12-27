import * as duckdb from "https://cdn.jsdelivr.net/npm/@duckdb/duckdb-wasm@1.32.0/+esm";
import { registerFile, wasiImports } from "./wasi.js";

const BUNDLE = "https://cdn.jsdelivr.net/npm/@duckdb/duckdb-wasm@1.32.0/+esm";
const ROW_CAP = 200;
const HISTORY_CAP = 8;
const STORE_SQL = "scaupdb.play.sql";
const STORE_HISTORY = "scaupdb.play.history";

const statusEl = document.querySelector("#status");
const sqlEl = document.querySelector("#sql");
const outEl = document.querySelector("#out");
const runBtn = document.querySelector("#run");
const retryBtn = document.querySelector("#retry");
const csvBtn = document.querySelector("#csv");
const fileEl = document.querySelector("#file");
const fileNote = document.querySelector("#file-note");
const historyBox = document.querySelector("#history");
const historyList = document.querySelector("#history-list");

let db = null;
let conn = null;
let lastTable = null;
let lastNames = [];
let scaup = null;
let scaupMemory = null;

function setStatus(text) {
  statusEl.textContent = text;
}

function formatMs(ms) {
  if (!Number.isFinite(ms)) return "—";
  if (ms < 1) return `${ms.toFixed(2)} ms`;
  if (ms < 10) return `${ms.toFixed(2)} ms`;
  return `${ms.toFixed(1)} ms`;
}

function engineHead(kind, ms) {
  const head = document.createElement("div");
  head.className = "engine";
  const img = document.createElement("img");
  img.src = kind === "duck" ? "duckdb.svg" : "../logo.svg";
  img.alt = "";
  img.width = 28;
  img.height = 28;
  const copy = document.createElement("div");
  const title = document.createElement("h2");
  title.textContent = kind === "duck" ? "DuckDB" : "scaupdb";
  const tech = document.createElement("p");
  tech.className = "tech";
  tech.textContent = kind === "duck" ? "DuckDB-Wasm 1.32.0" : "scaupdb Wasm · 1 thread";
  copy.append(title, tech);
  head.append(img, copy);
  if (ms != null) {
    const time = document.createElement("p");
    time.className = "latency";
    time.textContent = formatMs(ms);
    head.append(time);
  }
  return head;
}

/** The message, and the line of the query with a mark under the place that is wrong. */
function errorNode(message) {
  const box = document.createElement("div");
  box.className = "failure";
  let code = [];
  const flush = () => {
    if (!code.length) return;
    const pre = document.createElement("pre");
    pre.textContent = code.join("\n");
    pre.tabIndex = 0;
    box.append(pre);
    code = [];
  };
  for (const line of message.split("\n")) {
    if (/^LINE \d+: /.test(line) || code.length === 1) {
      code.push(line);
      continue;
    }
    flush();
    if (!line.trim()) continue;
    const p = document.createElement("p");
    p.className = box.childElementCount ? "hint" : "fail";
    p.textContent = line;
    box.append(p);
  }
  flush();
  return box;
}

function showError(err) {
  lastTable = null;
  csvBtn.hidden = true;
  outEl.innerHTML = "";
  const pair = document.createElement("div");
  pair.className = "pair";
  const duckBox = document.createElement("section");
  duckBox.append(engineHead("duck"), errorNode(err && err.message ? err.message : String(err)));
  pair.append(duckBox);
  outEl.append(pair);
}

function cell(value) {
  if (value === null || value === undefined) return "NULL";
  if (typeof value === "bigint") return value.toString();
  if (typeof value === "number" && !Number.isInteger(value)) {
    return String(Number(value.toPrecision(12)));
  }
  return String(value);
}

function typeName(field) {
  const type = field && field.type;
  if (!type) return "";
  if (typeof type.toString === "function") return type.toString();
  return String(type);
}

function csvEscape(value) {
  const text = cell(value);
  if (/[",\n\r]/.test(text)) return `"${text.replaceAll('"', '""')}"`;
  return text;
}

function tableCsv(table, names) {
  const lines = [names.map(csvEscape).join(",")];
  for (const row of table.toArray()) {
    lines.push(names.map((name) => csvEscape(row[name])).join(","));
  }
  return `${lines.join("\n")}\n`;
}

function tableNode(names, rows, types) {
  const wrap = document.createElement("table");
  const head = document.createElement("thead");
  const hr = document.createElement("tr");
  for (const name of names) {
    const th = document.createElement("th");
    th.scope = "col";
    th.append(name);
    if (types && types[name]) {
      const type = document.createElement("span");
      type.className = "type";
      type.textContent = types[name];
      th.append(type);
    }
    hr.append(th);
  }
  head.append(hr);
  const body = document.createElement("tbody");
  for (const row of rows.slice(0, ROW_CAP)) {
    const tr = document.createElement("tr");
    for (const name of names) {
      const td = document.createElement("td");
      td.textContent = cell(row[name]);
      tr.append(td);
    }
    body.append(tr);
  }
  wrap.append(head, body);
  return wrap;
}

function parseCsv(text) {
  const lines = text.replace(/\n$/, "").split("\n");
  if (!lines[0]) return { names: [], rows: [] };
  const names = lines[0].split(",");
  const rows = lines.slice(1).filter(Boolean).map((line) => {
    const cells = line.split(",");
    const row = {};
    names.forEach((name, i) => {
      row[name] = cells[i] === "" ? null : cells[i];
    });
    return row;
  });
  return { names, rows };
}

function sameCell(left, right) {
  const a = cell(left);
  const b = cell(right);
  if (a === b) return true;
  const an = Number(a);
  const bn = Number(b);
  return a !== "" && b !== "" && Number.isFinite(an) && Number.isFinite(bn) && an === bn;
}

function sameResult(duckRows, duckNames, other) {
  if (!other || other.error) return false;
  if (duckNames.join() !== other.names.join()) return false;
  if (duckRows.length !== other.rows.length) return false;
  return duckRows.every((row, i) => duckNames.every((name) => sameCell(row[name], other.rows[i][name])));
}

function showTable(table, ms, scaupResult, scaupMs) {
  lastTable = table;
  lastNames = table.schema.fields.map((field) => field.name);
  outEl.innerHTML = "";
  const rows = table.toArray();
  const types = {};
  for (const field of table.schema.fields) types[field.name] = typeName(field);
  const pair = document.createElement("div");
  pair.className = "pair";
  const duckBox = document.createElement("section");
  duckBox.append(engineHead("duck", ms), tableNode(lastNames, rows, types));
  const duckTime = document.createElement("p");
  duckTime.className = "time";
  duckTime.textContent = `${rows.length} ${rows.length === 1 ? "row" : "rows"}`;
  duckBox.append(duckTime);
  pair.append(duckBox);
  if (scaupResult) {
    const box = document.createElement("section");
    box.append(engineHead("us", scaupResult.error ? null : scaupMs));
    if (scaupResult.error) {
      box.append(errorNode(scaupResult.error));
    } else {
      box.append(tableNode(scaupResult.names, scaupResult.rows));
      const time = document.createElement("p");
      time.className = "time";
      time.textContent = `${scaupResult.rows.length} ${scaupResult.rows.length === 1 ? "row" : "rows"}`;
      box.append(time);
    }
    pair.append(box);
  }
  if (scaupResult && !scaupResult.error && Number.isFinite(ms) && Number.isFinite(scaupMs) && scaupMs > 0) {
    const faster = ms / scaupMs;
    const note = document.createElement("p");
    note.className = "race-note";
    note.textContent = faster >= 1.05
      ? `scaupdb ${formatMs(scaupMs)} · DuckDB ${formatMs(ms)} · ${faster.toFixed(1)}× faster`
      : `scaupdb ${formatMs(scaupMs)} · DuckDB ${formatMs(ms)}`;
    outEl.append(note);
  }
  outEl.append(pair);
  if (rows.length > ROW_CAP) {
    const cap = document.createElement("p");
    cap.className = "cap";
    cap.textContent = `Showing the first ${ROW_CAP} rows.`;
    outEl.append(cap);
  }
  if (scaupResult && !scaupResult.error && !sameResult(rows, lastNames, scaupResult)) {
    const mark = document.createElement("p");
    mark.className = "mismatch";
    mark.textContent = "The two results differ.";
    outEl.append(mark);
  }
  csvBtn.hidden = false;
}

function runScaup(sql) {
  if (!scaup) return { error: "scaupdb is not ready." };
  const data = new TextEncoder().encode(sql);
  if (data.length > scaup.scaupdb_sql_cap()) return { error: "the SQL is too long" };
  new Uint8Array(scaupMemory.buffer, scaup.scaupdb_sql_ptr(), data.length).set(data);
  const n = scaup.scaupdb_query(data.length);
  if (n < 0) {
    const err = new TextDecoder().decode(
      new Uint8Array(scaupMemory.buffer, scaup.scaupdb_err_ptr(), scaup.scaupdb_err_len()),
    );
    return { error: err };
  }
  const text = new TextDecoder().decode(new Uint8Array(scaupMemory.buffer, scaup.scaupdb_out_ptr(), n));
  return parseCsv(text);
}

function readHistory() {
  try {
    return JSON.parse(sessionStorage.getItem(STORE_HISTORY) || "[]");
  } catch {
    return [];
  }
}

function writeHistory(sql) {
  const next = [sql, ...readHistory().filter((item) => item !== sql)].slice(0, HISTORY_CAP);
  sessionStorage.setItem(STORE_HISTORY, JSON.stringify(next));
  drawHistory(next);
}

function drawHistory(items = readHistory()) {
  historyList.innerHTML = "";
  historyBox.hidden = items.length === 0;
  for (const sql of items) {
    const li = document.createElement("li");
    const button = document.createElement("button");
    button.type = "button";
    button.textContent = sql.replace(/\s+/g, " ");
    button.onclick = () => {
      sqlEl.value = sql;
      rememberSql();
      run();
    };
    li.append(button);
    historyList.append(li);
  }
}

function rememberSql() {
  sessionStorage.setItem(STORE_SQL, sqlEl.value);
  const hash = `#${encodeURIComponent(sqlEl.value)}`;
  if (location.hash !== hash) history.replaceState(null, "", hash);
}

function restoreSql() {
  const fromHash = location.hash.length > 1 ? decodeURIComponent(location.hash.slice(1)) : "";
  const stored = sessionStorage.getItem(STORE_SQL) || "";
  if (fromHash) sqlEl.value = fromHash;
  else if (stored) sqlEl.value = stored;
}

function statements(sql) {
  return sql
    .split(";")
    .map((part) => part.trim())
    .filter(Boolean);
}

async function start() {
  retryBtn.hidden = true;
  runBtn.disabled = true;
  setStatus("Loading DuckDB…");
  if (!BUNDLE.includes("@duckdb/duckdb-wasm@1.32.0")) {
    throw new Error("The DuckDB bundle URL is not pinned.");
  }
  const bundle = await duckdb.selectBundle(duckdb.getJsDelivrBundles());
  if (!bundle.mainModule.includes("@duckdb/duckdb-wasm@1.32.0")) {
    throw new Error("The DuckDB Wasm file is not pinned.");
  }
  const workerUrl = URL.createObjectURL(
    new Blob([`importScripts("${bundle.mainWorker}");`], { type: "text/javascript" }),
  );
  const worker = new Worker(workerUrl);
  db = new duckdb.AsyncDuckDB(new duckdb.ConsoleLogger(), worker);
  await db.instantiate(bundle.mainModule, bundle.pthreadWorker);
  URL.revokeObjectURL(workerUrl);
  await db.open({
    query: { castBigIntToDouble: true, castDecimalToDouble: true },
  });
  conn = await db.connect();
  await conn.query(`CREATE TABLE sales (city VARCHAR, sold BIGINT, price DECIMAL(10,2));
    INSERT INTO sales VALUES ('Bern', 3, 1.50), ('Basel', 1, 2.25), ('Bern', 2, 0.80);`);
  runBtn.disabled = false;
  const version = await conn.query("SELECT version() AS version");
  statusEl.dataset.ready = `DuckDB ${version.toArray()[0].version} is ready.`;
  setStatus(statusEl.dataset.ready);
}

async function run() {
  if (!conn) return;
  const sql = sqlEl.value.trim();
  if (!sql) return;
  rememberSql();
  writeHistory(sql);
  runBtn.disabled = true;
  setStatus("Running…");
  const scaupBegin = performance.now();
  const scaupResult = runScaup(sql);
  const scaupMs = performance.now() - scaupBegin;
  try {
    let table = null;
    const begin = performance.now();
    for (const statement of statements(sql)) {
      table = await conn.query(statement);
    }
    const duckMs = performance.now() - begin;
    showTable(table, duckMs, scaupResult, scaupMs);
    delete statusEl.dataset.fail;
    setStatus(statusEl.dataset.ready || "DuckDB is ready.");
  } catch (err) {
    showError(err);
    if (scaupResult) {
      const pair = outEl.querySelector(".pair");
      const box = document.createElement("section");
      box.append(engineHead("us", scaupResult.error ? null : scaupMs));
      if (scaupResult.error) {
        box.append(errorNode(scaupResult.error));
      } else {
        box.append(tableNode(scaupResult.names, scaupResult.rows));
      }
      pair.append(box);
    }
    statusEl.dataset.fail = "1";
    setStatus("The query failed.");
  } finally {
    runBtn.disabled = false;
  }
}

runBtn.onclick = run;
retryBtn.onclick = () => start().catch((err) => {
  retryBtn.hidden = false;
  runBtn.disabled = true;
  setStatus("DuckDB failed to load.");
  showError(err);
});
csvBtn.onclick = () => {
  if (!lastTable) return;
  const blob = new Blob([tableCsv(lastTable, lastNames)], { type: "text/csv" });
  const url = URL.createObjectURL(blob);
  const a = document.createElement("a");
  a.href = url;
  a.download = "result.csv";
  a.click();
  URL.revokeObjectURL(url);
};
fileEl.onchange = async () => {
  const file = fileEl.files && fileEl.files[0];
  if (!file || !db) return;
  const bytes = new Uint8Array(await file.arrayBuffer());
  registerFile(file.name, bytes);
  await db.registerFileBuffer(file.name, bytes);
  fileNote.replaceChildren();
  fileNote.append("Registered ");
  const named = document.createElement("code");
  named.textContent = file.name;
  const query = document.createElement("code");
  query.textContent = `FROM '${file.name}'`;
  fileNote.append(named, ". Query it with ", query, ".");
  sqlEl.value = `SELECT * FROM '${file.name}'`;
  rememberSql();
};
sqlEl.addEventListener("input", rememberSql);
sqlEl.addEventListener("keydown", (event) => {
  if ((event.metaKey || event.ctrlKey) && event.key === "Enter") {
    event.preventDefault();
    run();
  }
});
for (const button of document.querySelectorAll("[data-sql]")) {
  button.onclick = () => {
    sqlEl.value = button.dataset.sql;
    run();
  };
}
window.addEventListener("hashchange", () => {
  restoreSql();
});

async function loadProbe() {
  const probeEl = document.querySelector("#probe");
  try {
    const probeBytes = await fetch("probe.wasm").then((response) => {
      if (!response.ok) throw new Error("The probe module is missing.");
      return response.arrayBuffer();
    });
    const probe = await WebAssembly.instantiate(probeBytes);
    if (probe.instance.exports.answer() !== 42) throw new Error("The scaupdb probe did not return 42.");
    const bytes = await fetch("scaupdb.wasm").then((response) => {
      if (!response.ok) throw new Error("The scaupdb module is missing.");
      return response.arrayBuffer();
    });
    const imports = { wasi_snapshot_preview1: wasiImports(() => scaupMemory) };
    const loaded = await WebAssembly.instantiate(bytes, imports);
    scaup = loaded.instance.exports;
    scaupMemory = scaup.memory;
    const seeded = runScaup(`CREATE TABLE sales (city VARCHAR, sold BIGINT, price DECIMAL(10,2));
      INSERT INTO sales VALUES ('Bern', 3, 1.50), ('Basel', 1, 2.25), ('Bern', 2, 0.80);`);
    if (seeded.error) throw new Error(seeded.error);
    probeEl.dataset.ready = "1";
    probeEl.textContent = "scaupdb is ready.";
  } catch (err) {
    probeEl.textContent = err && err.message ? err.message : String(err);
  }
}

restoreSql();
drawHistory();
loadProbe();
start().catch((err) => {
  retryBtn.hidden = false;
  runBtn.disabled = true;
  setStatus("DuckDB failed to load.");
  showError(err);
});
