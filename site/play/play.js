import * as duckdb from "https://cdn.jsdelivr.net/npm/@duckdb/duckdb-wasm@1.32.0/+esm";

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

function setStatus(text) {
  statusEl.textContent = text;
}

function showError(err) {
  lastTable = null;
  csvBtn.hidden = true;
  outEl.innerHTML = "";
  const p = document.createElement("p");
  p.className = "fail";
  p.textContent = err && err.message ? err.message : String(err);
  outEl.append(p);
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

function showTable(table, ms) {
  lastTable = table;
  lastNames = table.schema.fields.map((field) => field.name);
  outEl.innerHTML = "";
  const rows = table.toArray();
  const shown = rows.slice(0, ROW_CAP);
  const wrap = document.createElement("table");
  const head = document.createElement("thead");
  const hr = document.createElement("tr");
  for (const field of table.schema.fields) {
    const th = document.createElement("th");
    th.scope = "col";
    th.append(field.name);
    const type = document.createElement("span");
    type.className = "type";
    type.textContent = typeName(field);
    th.append(type);
    hr.append(th);
  }
  head.append(hr);
  const body = document.createElement("tbody");
  for (const row of shown) {
    const tr = document.createElement("tr");
    for (const name of lastNames) {
      const td = document.createElement("td");
      td.textContent = cell(row[name]);
      tr.append(td);
    }
    body.append(tr);
  }
  wrap.append(head, body);
  const time = document.createElement("p");
  time.className = "time";
  time.textContent = `${rows.length} ${rows.length === 1 ? "row" : "rows"} in ${ms.toFixed(1)} ms`;
  outEl.append(wrap, time);
  if (rows.length > ROW_CAP) {
    const cap = document.createElement("p");
    cap.className = "cap";
    cap.textContent = `Showing the first ${ROW_CAP} rows.`;
    outEl.append(cap);
  }
  csvBtn.hidden = false;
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
  const begin = performance.now();
  try {
    let table = null;
    for (const statement of statements(sql)) {
      table = await conn.query(statement);
    }
    showTable(table, performance.now() - begin);
    setStatus(statusEl.dataset.ready || "DuckDB is ready.");
  } catch (err) {
    showError(err);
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
    const bytes = await fetch("probe.wasm").then((response) => {
      if (!response.ok) throw new Error("The probe module is missing.");
      return response.arrayBuffer();
    });
    const { instance } = await WebAssembly.instantiate(bytes);
    const answer = instance.exports.answer();
    probeEl.textContent = answer === 42
      ? "The scaupdb probe returned 42. The engine is not in this shell yet."
      : `The scaupdb probe returned ${answer}.`;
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
