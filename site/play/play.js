import * as duckdb from "https://cdn.jsdelivr.net/npm/@duckdb/duckdb-wasm@1.32.0/+esm";

const statusEl = document.querySelector("#status");
const sqlEl = document.querySelector("#sql");
const outEl = document.querySelector("#out");
const runBtn = document.querySelector("#run");
const retryBtn = document.querySelector("#retry");

let conn = null;

function setStatus(text) {
  statusEl.textContent = text;
}

function showError(err) {
  outEl.innerHTML = "";
  const p = document.createElement("p");
  p.className = "fail";
  p.textContent = err && err.message ? err.message : String(err);
  outEl.append(p);
}

function cell(value) {
  if (value === null || value === undefined) return "NULL";
  if (typeof value === "bigint") return value.toString();
  return String(value);
}

function showTable(table, ms) {
  outEl.innerHTML = "";
  const names = table.schema.fields.map((field) => field.name);
  const rows = table.toArray();
  const wrap = document.createElement("table");
  const head = document.createElement("thead");
  const hr = document.createElement("tr");
  for (const name of names) {
    const th = document.createElement("th");
    th.scope = "col";
    th.textContent = name;
    hr.append(th);
  }
  head.append(hr);
  const body = document.createElement("tbody");
  for (const row of rows) {
    const tr = document.createElement("tr");
    for (const name of names) {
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
}

async function start() {
  retryBtn.hidden = true;
  runBtn.disabled = true;
  setStatus("Loading DuckDB…");
  const bundle = await duckdb.selectBundle(duckdb.getJsDelivrBundles());
  const workerUrl = URL.createObjectURL(
    new Blob([`importScripts("${bundle.mainWorker}");`], { type: "text/javascript" }),
  );
  const worker = new Worker(workerUrl);
  const db = new duckdb.AsyncDuckDB(new duckdb.ConsoleLogger(), worker);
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
  runBtn.disabled = true;
  setStatus("Running…");
  const begin = performance.now();
  try {
    const table = await conn.query(sql);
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

start().catch((err) => {
  retryBtn.hidden = false;
  runBtn.disabled = true;
  setStatus("DuckDB failed to load.");
  showError(err);
});
