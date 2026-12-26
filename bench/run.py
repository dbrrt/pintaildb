# /// script
# requires-python = ">=3.10"
# dependencies = ["duckdb==2.0.1"]
# ///
"""Compares pintaildb with DuckDB on TPC-H lineitem, and prints a Markdown table.

    uv run bench/run.py [--sf 1] [--threads 1 8] [--rounds 2] [--runs 5]

Both programs load the same CSV into memory and run the same SQL. Every result must
be equal, or the script stops. A time covers parsing, planning, running and handing
over the result. Rounds alternate between the programs, so that a busy moment does
not hit only one of them. DuckDB is only needed here, never by pintaildb itself.
"""
import argparse, csv, io, math, os, pathlib, platform, statistics, subprocess, sys, time
import duckdb

ROOT = pathlib.Path(__file__).resolve().parent.parent
COLUMNS = [
    ("l_orderkey", "BIGINT"), ("l_partkey", "BIGINT"), ("l_quantity", "DECIMAL(15,2)"),
    ("l_extendedprice", "DECIMAL(15,2)"), ("l_discount", "DECIMAL(15,2)"), ("l_tax", "DECIMAL(15,2)"),
    ("l_returnflag", "VARCHAR"), ("l_linestatus", "VARCHAR"), ("l_shipdate", "DATE"),
]
QUERIES = {
    "TPC-H Q1: 8 aggregates, 4 groups": """
        SELECT l_returnflag, l_linestatus, sum(l_quantity) AS sum_qty, sum(l_extendedprice) AS sum_base_price,
          sum(l_extendedprice * (1 - l_discount)) AS sum_disc_price,
          sum(l_extendedprice * (1 - l_discount) * (1 + l_tax)) AS sum_charge,
          avg(l_quantity) AS avg_qty, avg(l_extendedprice) AS avg_price, avg(l_discount) AS avg_disc, count(*) AS count_order
        FROM lineitem WHERE l_shipdate <= DATE '1998-09-02'
        GROUP BY l_returnflag, l_linestatus ORDER BY l_returnflag, l_linestatus""",
    "TPC-H Q6: selective filter, 1 sum": """
        SELECT sum(l_extendedprice * l_discount) AS revenue FROM lineitem
        WHERE l_shipdate >= DATE '1994-01-01' AND l_shipdate < DATE '1995-01-01'
          AND l_discount BETWEEN 0.05 AND 0.07 AND l_quantity < 24""",
    "Full scan: count, sum, min, max": """
        SELECT count(*) AS n, sum(l_quantity) AS q, min(l_shipdate) AS first, max(l_shipdate) AS last FROM lineitem""",
    "Group by l_partkey": """
        SELECT l_partkey, count(*) AS n, sum(l_extendedprice) AS s FROM lineitem
        GROUP BY l_partkey ORDER BY s DESC, l_partkey LIMIT 10""",
    "Group by l_orderkey": """
        SELECT l_orderkey, sum(l_quantity) AS q FROM lineitem
        GROUP BY l_orderkey ORDER BY q DESC, l_orderkey LIMIT 10""",
}


def same(ours, theirs):
    if len(ours) != len(theirs):
        return False
    for a, b in zip(ours, theirs):
        if len(a) != len(b):
            return False
        for x, y in zip(a, b):
            if isinstance(y, float):
                if not math.isclose(float(x), y, rel_tol=1e-12):
                    return False
            elif x != str(y):
                return False
    return True


def cpu():
    try:
        for line in open("/proc/cpuinfo"):
            if line.startswith("model name"):
                return line.split(":", 1)[1].strip()
    except OSError:
        pass
    return platform.processor() or platform.machine()


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--sf", type=float, default=1)
    p.add_argument("--threads", type=int, nargs="+", default=[1, 8])
    p.add_argument("--rounds", type=int, default=2)
    p.add_argument("--runs", type=int, default=5)
    a = p.parse_args()

    subprocess.run(["zig", "build", "-Doptimize=ReleaseFast"], cwd=ROOT, check=True)
    data = ROOT / "bench" / "data"
    data.mkdir(exist_ok=True)
    path = data / f"lineitem-sf{a.sf:g}.csv"
    if not path.exists():
        part = path.with_suffix(".part")
        gen = duckdb.connect()
        gen.execute(f"INSTALL tpch; LOAD tpch; CALL dbgen(sf={a.sf})")
        gen.execute(f"COPY (SELECT {', '.join(c for c, _ in COLUMNS)} FROM lineitem) TO '{part}' (HEADER, DELIMITER '|')")
        gen.close()
        part.rename(path)
    path.read_bytes()  # both programs read it from the page cache

    create = "CREATE TABLE lineitem (" + ", ".join(f"{c} {t} NOT NULL" for c, t in COLUMNS) + ");"
    copy = f"COPY lineitem FROM '{path}' (HEADER, DELIMITER '|');"
    script = data / "queries.sql"
    script.write_text(create + copy + ";\n".join(QUERIES.values()) + ";\n")

    con = duckdb.connect()
    expected, times, load = {}, {}, {}
    for threads in a.threads:
        for _ in range(a.rounds):
            out = subprocess.run(
                [ROOT / "zig-out/bin/pintaildb", "--threads", str(threads), "--repeat", str(a.runs), "--timer", script],
                capture_output=True, text=True)
            if out.returncode:
                sys.exit(out.stderr)
            timed = [line.split() for line in out.stderr.splitlines()]
            load.setdefault((threads, "pintaildb"), []).extend(int(t) / 1e6 for s, t in timed if s == "copy")
            selects = [int(t) / 1e6 for s, t in timed if s == "select"]
            rows = list(csv.reader(io.StringIO(out.stdout)))

            con.execute(f"SET threads={threads}")
            con.execute("DROP TABLE IF EXISTS lineitem")
            con.execute(create)
            begin = time.perf_counter()
            con.execute(copy)
            load.setdefault((threads, "duckdb"), []).append((time.perf_counter() - begin) * 1e3)
            for i, (name, query) in enumerate(QUERIES.items()):
                times.setdefault((name, threads, "pintaildb"), []).extend(selects[i * a.runs:][:a.runs])
                for _ in range(a.runs):
                    begin = time.perf_counter()
                    result = con.execute(query).fetchall()
                    times.setdefault((name, threads, "duckdb"), []).append((time.perf_counter() - begin) * 1e3)
                ours, rows = rows[1:1 + len(result)], rows[1 + len(result):]
                if not same(ours, result):
                    sys.exit(f"{name}: the results differ\npintaildb {ours}\nduckdb    {result}")
            if rows:
                sys.exit(f"pintaildb printed rows that DuckDB does not have: {rows[:3]}")

    commit = subprocess.run(["git", "rev-parse", "--short", "HEAD"], cwd=ROOT, capture_output=True, text=True)
    print(f"cpu: {cpu()}; load average {os.getloadavg()[0]:.1f}; commit {commit.stdout.strip() if commit.returncode == 0 else 'none'}")
    print(f"scale factor {a.sf:g}, DuckDB {duckdb.__version__}, median of {a.rounds * a.runs} runs (fastest to slowest)\n")
    cell = lambda v: f"{statistics.median(v):.1f} ({min(v):.1f} to {max(v):.1f})"
    print("| Query | Threads | pintaildb, ms | DuckDB, ms | DuckDB time / pintaildb time |\n| --- | ---: | ---: | ---: | ---: |")
    rows = [(n, t, times[n, t, "pintaildb"], times[n, t, "duckdb"]) for n in QUERIES for t in a.threads]
    rows += [("Load the CSV", t, load[t, "pintaildb"], load[t, "duckdb"]) for t in a.threads]
    for name, threads, ours, theirs in rows:
        ratio = statistics.median(theirs) / statistics.median(ours)
        print(f"| {name} | {threads} | {cell(ours)} | {cell(theirs)} | {ratio:.2f} |")


if __name__ == "__main__":
    main()
