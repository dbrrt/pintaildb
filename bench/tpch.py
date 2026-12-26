# /// script
# requires-python = ">=3.10"
# dependencies = ["duckdb==2.0.1"]
# ///
"""Runs the 22 TPC-H or the 99 TPC-DS queries, as DuckDB ships them, and compares every result with
DuckDB.

    uv run bench/tpch.py --sf 0.1 [--suite tpcds] [--binary zig-out/bin/pintaildb] [--threads 1 8]

Rows that ORDER BY leaves in any order are compared in any order.
"""
import argparse, concurrent.futures, csv, io, math, pathlib, subprocess, sys, tempfile
import duckdb

ROOT = pathlib.Path(__file__).resolve().parent.parent
GENERATORS = {"tpch": "dbgen", "tpcds": "dsdgen"}


def generate(sf, suite="tpch"):
    """CSV files of all tables, and the SQL that creates and loads them."""
    data = ROOT / "bench" / "data" / f"{suite}-sf{sf:g}"
    if not (data / "load.sql").exists():
        # In a process of its own: Linux counts the peak memory of a process for its children too.
        subprocess.run([sys.executable, __file__, "--generate", "--suite", suite, "--sf", str(sf)], check=True)
    return data


def write_data(sf, suite, data):
    con = duckdb.connect()
    con.execute(f"INSTALL {suite}; LOAD {suite}; CALL {GENERATORS[suite]}(sf={sf})")
    data.mkdir(parents=True, exist_ok=True)
    script = ""
    for t, in con.execute("SELECT table_name FROM duckdb_tables() ORDER BY 1").fetchall():
        path = data / f"{t}.csv"
        con.execute(f"COPY {t} TO '{path}' (HEADER, DELIMITER '|')")
        columns = con.execute(f"DESCRIBE {t}").fetchall()
        script += f"CREATE TABLE {t} (" + ", ".join(f'"{c[0]}" {c[1]}' + (" NOT NULL" if suite == "tpch" else "") for c in columns) + ");\n"
        script += f"COPY {t} FROM '{path}' (HEADER, DELIMITER '|');\n"
    (data / "load.sql").write_text(script)


def queries(suite="tpch"):
    con = duckdb.connect()
    con.execute(f"INSTALL {suite}; LOAD {suite}")
    return {f"Q{n}": q.strip().rstrip(";") for n, q in con.execute(f"SELECT query_nr, query FROM {suite}_queries() ORDER BY 1").fetchall()}


def text(v):
    return "NULL" if v is None else {True: "true", False: "false"}[v] if isinstance(v, bool) else str(v)


def close(x, y):
    if isinstance(y, float):
        try:
            return math.isclose(float(x), y, rel_tol=1e-9, abs_tol=1e-12) or (math.isnan(float(x)) and math.isnan(y))
        except ValueError:
            return False
    return x == text(y)


def same(ours, theirs):
    if len(ours) != len(theirs):
        return False
    if all(len(a) == len(b) and all(map(close, a, b)) for a, b in zip(ours, theirs)):
        return True
    key = lambda row: [text(v)[:8] if isinstance(v, float) else text(v) for v in row]
    order = sorted(range(len(theirs)), key=lambda i: key(theirs[i]))
    mine = sorted(ours, key=lambda row: [v[:8] if isinstance(t, float) else v for v, t in zip(row, theirs[0])])
    return all(len(a) == len(theirs[i]) and all(map(close, a, theirs[i])) for a, i in zip(mine, order))


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--suite", choices=GENERATORS, default="tpch")
    p.add_argument("--sf", type=float, default=0.1)
    p.add_argument("--binary", default=str(ROOT / "zig-out/bin/pintaildb"))
    p.add_argument("--threads", type=int, nargs="+", default=[1, 8])
    p.add_argument("--jobs", type=int, default=4, help="queries to check at the same time")
    p.add_argument("--only", nargs="*")
    p.add_argument("--stored", action="store_true", help="read the tables from a database file")
    p.add_argument("--generate", action="store_true", help=argparse.SUPPRESS)
    a = p.parse_args()
    if a.generate:
        return write_data(a.sf, a.suite, ROOT / "bench" / "data" / f"{a.suite}-sf{a.sf:g}")
    data = generate(a.sf, a.suite)
    load = (data / "load.sql").read_text()
    con = duckdb.connect()
    con.execute(load)
    folder = tempfile.TemporaryDirectory()
    stored = f"{folder.name}/stored.db"
    if a.stored:
        subprocess.run([a.binary, "--database", stored, data / "load.sql"], check=True)
    jobs = []
    tables = [t for t, in con.execute("SELECT table_name FROM duckdb_tables()").fetchall()]
    for name, query in queries(a.suite).items():
        if a.only and name not in a.only:
            continue
        expected = con.execute(query).fetchall()
        used = "".join(s + ";\n" for s in load.split(";\n") if s and any(f" {t} " in s and t in query for t in tables))
        script = data / f"{name}.sql"
        if a.stored:
            script = pathlib.Path(folder.name) / f"{name}.sql"
            used = f"ATTACH '{stored}' AS stored (READ_ONLY); USE stored;\n"
        script.write_text(used + query + ";")
        jobs += [(name, threads, script, expected) for threads in a.threads]

    def check(job):
        name, threads, script, expected = job
        try:
            out = subprocess.run([a.binary, "--threads", str(threads), script], capture_output=True, text=True, timeout=120)
        except subprocess.TimeoutExpired:
            return f"{name} @{threads}: TIMEOUT"
        rows = list(csv.reader(io.StringIO(out.stdout)))[1:]
        if out.returncode:
            lines = [l for l in out.stderr.splitlines() if "panic" in l or "src/" in l] or [out.stderr.strip()]
            return f"{name} @{threads}: FAILED " + " | ".join(l.strip()[:200] for l in lines[:4])
        if not same(rows, expected):
            return f"{name} @{threads}: WRONG, {len(rows)} rows for {len(expected)}\n  pintaildb {rows[:2]}\n  duckdb    {expected[:2]}"

    with concurrent.futures.ThreadPoolExecutor(a.jobs) as pool:
        problems = [p for p in pool.map(check, jobs) if p]
    print("\n".join(problems))
    wrong = len(problems)
    print(f"{len(jobs)} results are equal" if not wrong else f"{wrong} differences")
    sys.exit(wrong > 0)


if __name__ == "__main__":
    main()
