# /// script
# requires-python = ">=3.10"
# dependencies = ["duckdb==2.0.1"]
# ///
"""The scoreboard: pintaildb against DuckDB on TPC-H data, as a Markdown table.

    uv run bench/run.py [--sf 1] [--threads 1 8] [--rounds 3] [--runs 5]
    uv run bench/run.py --suite tpch                       (the 22 queries, all tables)
    uv run bench/run.py --suite tpcds                      (99 queries, all tables)
    uv run bench/run.py --suite operators                  (windows, text, recursion and sorting)
    uv run bench/run.py --against <older pintaildb binary>
    uv run bench/run.py --record bench/results/<name>.json     (idle machine only)
    uv run bench/run.py --ratchet bench/results/<name>.json

Both programs load the same CSV into memory and run the same SQL, each in a process of
its own. Every result must be equal, or the script stops. A time covers parsing, planning,
running and handing over the result. Rounds alternate between the programs, so that a busy
moment does not hit only one of them. A cell is won when the whole 95% confidence interval
of the time ratio is below 1. DuckDB is only needed here, never by pintaildb itself.
"""
import argparse, csv, io, json, math, os, pathlib, platform, random, re, statistics, subprocess, sys, tempfile, time
import duckdb
import tpch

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
    "Group by l_partkey, l_shipdate": """
        SELECT l_partkey, l_shipdate, count(*) AS n, sum(l_extendedprice) AS s FROM lineitem
        GROUP BY l_partkey, l_shipdate ORDER BY s DESC, l_partkey, l_shipdate LIMIT 10""",
}

OPERATORS = {
    "Window: row_number of each customer": """
        SELECT max(n) AS m FROM (SELECT row_number() OVER (PARTITION BY o_custkey ORDER BY o_orderdate, o_orderkey) AS n FROM orders) x""",
    "Window: running sum": """
        SELECT max(n) AS m FROM (SELECT sum(o_totalprice) OVER (PARTITION BY o_custkey ORDER BY o_orderkey) AS n FROM orders) x""",
    "Window: rank of all rows": """
        SELECT max(n) AS m FROM (SELECT rank() OVER (ORDER BY o_totalprice) AS n FROM orders) x""",
    "Window: max of 101 rows": """
        SELECT sum(n) AS s FROM (SELECT max(o_totalprice) OVER (PARTITION BY o_orderstatus ORDER BY o_orderkey
          ROWS BETWEEN 50 PRECEDING AND 50 FOLLOWING) AS n FROM orders) x""",
    "Window: QUALIFY, first of each customer": """
        SELECT count(*) AS n, sum(o_orderkey) AS s FROM (SELECT o_orderkey FROM orders
          QUALIFY row_number() OVER (PARTITION BY o_custkey ORDER BY o_totalprice DESC, o_orderkey) = 1) x""",
    "Text: join three columns": """
        SELECT max(length(o_orderpriority || o_clerk || o_orderkey)) AS m FROM orders""",
    "Text: number to text": """
        SELECT max(o_orderkey::VARCHAR) AS m FROM orders""",
    "Text: text to number": """
        SELECT sum(right(o_clerk, 9)::INTEGER) AS s FROM orders""",
    "Text: replace and LIKE": """
        SELECT count(*) AS n FROM orders WHERE replace(o_comment, 'special', 'x') LIKE '%x%requests%'""",
    "Text: group by joined text": """
        SELECT o_orderpriority || o_orderstatus AS k, count(*) AS n FROM orders GROUP BY k ORDER BY k""",
    "Text: group by first letters": """
        SELECT left(o_comment, 3) AS k, count(*) AS n FROM orders GROUP BY k ORDER BY n DESC, k LIMIT 5""",
    "Recursion: 20,000 steps of one row": """
        WITH RECURSIVE t AS (SELECT 1 AS n UNION ALL SELECT n + 1 FROM t WHERE n < 20000) SELECT count(*) AS c, sum(n) AS s FROM t""",
    "Recursion: a tree of 1,000,000 rows": """
        WITH RECURSIVE t AS (SELECT 1 AS n UNION ALL SELECT n * 2 + x.range FROM t, range(2) x WHERE n < 500000)
        SELECT count(*) AS c, sum(n) AS s FROM t""",
    "Recursion: the same tree without repeats": """
        WITH RECURSIVE t AS (SELECT 1 AS n UNION SELECT n * 2 + x.range FROM t, range(2) x WHERE n < 500000)
        SELECT count(*) AS c, sum(n) AS s FROM t""",
    "Sort: all orders by price, 10 from the middle": """
        SELECT o_orderkey, o_totalprice FROM orders ORDER BY o_totalprice, o_orderkey LIMIT 10 OFFSET 700000""",
}


def cpu():
    try:
        for line in open("/proc/cpuinfo"):
            if line.startswith("model name"):
                return line.split(":", 1)[1].strip()
    except OSError:
        pass
    return platform.processor() or platform.machine()


def busy():
    """The share of all processors that other programs use right now, or None if unknown."""
    def ticks():
        fields = [int(x) for x in open("/proc/stat").readline().split()[1:9]]
        return sum(fields), fields[3] + fields[4]
    try:
        total, idle = ticks()
        time.sleep(0.5)
        total2, idle2 = ticks()
        return 1 - (idle2 - idle) / max(total2 - total, 1)
    except OSError:
        return None


def interval(ours, theirs, samples=2000):
    """The median time ratio, and its 95% interval from resampled runs."""
    rng = random.Random(1)
    ratios = sorted(
        statistics.median(rng.choices(ours, k=len(ours))) / statistics.median(rng.choices(theirs, k=len(theirs)))
        for _ in range(samples))
    return statistics.median(ours) / statistics.median(theirs), ratios[samples // 40], ratios[-samples // 40]


def verdict(low, high, samples):
    if samples < 3:
        return "too few runs"
    return "won" if high < 1 else "open" if low > 1 else "tie"


def measure(command):
    """Runs a program to its end: its stdout, its lines on stderr and its peak memory in MB."""
    with tempfile.TemporaryFile("w+") as out, tempfile.TemporaryFile("w+") as err:
        child = subprocess.Popen([str(c) for c in command], stdout=out, stderr=err)
        _, status, usage = os.wait4(child.pid, 0)
        child.returncode = os.waitstatus_to_exitcode(status)
        out.seek(0), err.seek(0)
        if child.returncode:
            sys.exit(f"{command[0]} failed: {err.read()}")
        return out.read(), err.read().splitlines(), usage.ru_maxrss / 1024


def run_pintaildb(binary, script, threads, runs):
    out, err, memory = measure([binary, "--threads", threads, "--repeat", runs, "--timer", script])
    timed = [line.split() for line in err]
    selects = [int(t) / 1e6 for s, t in timed if s == "select"]
    rows = list(csv.reader(io.StringIO(out)))
    return {
        "load": [sum(int(t) / 1e6 for s, t in timed if s == "copy")],
        "times": [selects[i:i + runs] for i in range(0, len(selects), runs)],
        "rows": rows, "memory": memory,
    }


def run_duckdb(suite, script, threads, runs, only):
    out, _, memory = measure([sys.executable, __file__, "--duckdb-worker", script, "--suite", suite, "--threads", threads, "--runs", runs, *(["--only", *only] if only else [])])
    return json.loads(out) | {"memory": memory}


def duckdb_worker(suite, script, threads, runs, only):
    con = duckdb.connect()
    con.execute(f"SET threads={threads}")
    answer = {"load": [0], "times": [], "results": []}
    for statement in pathlib.Path(script).read_text().split(";\n"):
        begin = time.perf_counter()
        if statement.startswith("COPY"):
            con.execute(statement)
            answer["load"][0] += (time.perf_counter() - begin) * 1e3
        elif statement.startswith("CREATE"):
            con.execute(statement)
    for name, query in queries_of(suite).items():
        if only and not name.endswith(tuple(only)):
            continue
        times = []
        for _ in range(runs):
            begin = time.perf_counter()
            result = con.execute(query).fetchall()
            times.append((time.perf_counter() - begin) * 1e3)
        answer["times"].append(times)
        answer["results"].append([[v if isinstance(v, float) else tpch.text(v) for v in row] for row in result])
    print(json.dumps(answer))


def queries_of(suite):
    if suite == "operators":
        return OPERATORS
    if suite == "lineitem":
        return QUERIES
    title = {"tpch": "TPC-H", "tpcds": "TPC-DS"}[suite]
    return {f"{title} {name}": q for name, q in tpch.queries(suite).items()}


def check(queries, ours, theirs):
    rows = ours["rows"]
    for name, result in zip(queries, theirs["results"]):
        mine, rows = rows[1:1 + len(result)], rows[1 + len(result):]
        if not tpch.same(mine, result):
            sys.exit(f"{name}: the results differ\npintaildb {mine[:3]}\nduckdb    {result[:3]}")
    if rows:
        sys.exit(f"pintaildb printed rows that DuckDB does not have: {rows[:3]}")


def alike(ours, theirs):
    """Whether two builds printed the same. Threads add doubles in any order, which can change the last digit."""
    def close(x, y):
        try:
            return x == y or math.isclose(float(x), float(y), rel_tol=1e-9)
        except ValueError:
            return False
    return len(ours) == len(theirs) and all(len(x) == len(y) and all(map(close, x, y)) for x, y in zip(ours, theirs))


def lineitem(sf):
    """The SQL that loads the 9 columns of lineitem that the small suite needs."""
    data = ROOT / "bench" / "data"
    data.mkdir(exist_ok=True)
    path = data / f"lineitem-sf{sf:g}.csv"
    if not path.exists():
        part = path.with_suffix(".part")
        gen = duckdb.connect()
        gen.execute(f"INSTALL tpch; LOAD tpch; CALL dbgen(sf={sf})")
        gen.execute(f"COPY (SELECT {', '.join(c for c, _ in COLUMNS)} FROM lineitem) TO '{part}' (HEADER, DELIMITER '|')")
        gen.close()
        part.rename(path)
    return ("CREATE TABLE lineitem (" + ", ".join(f"{c} {t} NOT NULL" for c, t in COLUMNS) + ");\n"
            f"COPY lineitem FROM '{path}' (HEADER, DELIMITER '|');\n")


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--suite", choices=["lineitem", "tpch", "tpcds", "operators"], default="lineitem")
    p.add_argument("--sf", type=float, default=1)
    p.add_argument("--threads", type=int, nargs="+", default=[1, 8])
    p.add_argument("--rounds", type=int, default=3)
    p.add_argument("--runs", type=int, default=5)
    p.add_argument("--only", nargs="+", metavar="TEXT", help="only queries whose name ends with one of these, such as Q13")
    p.add_argument("--against", help="compare with this pintaildb binary instead of DuckDB")
    p.add_argument("--record", help="write the raw times to this file")
    p.add_argument("--ratchet", help="fail if a cell that is won in this file is not won now")
    p.add_argument("--duckdb-worker", help=argparse.SUPPRESS)
    a = p.parse_args()
    if a.duckdb_worker:
        return duckdb_worker(a.suite, a.duckdb_worker, a.threads[0], a.runs, a.only)

    subprocess.run(["zig", "build", "-Doptimize=ReleaseFast"], cwd=ROOT, check=True)
    binary = ROOT / "zig-out/bin/pintaildb"
    queries = {n: q for n, q in queries_of(a.suite).items() if not a.only or n.endswith(tuple(a.only))}
    prepare = lineitem(a.sf) if a.suite == "lineitem" else (tpch.generate(a.sf, "tpcds" if a.suite == "tpcds" else "tpch") / "load.sql").read_text()
    if a.suite == "operators":
        prepare = "".join(s + ";\n" for s in prepare.split(";\n") if " orders " in s)
    for path in re.findall(r"FROM '([^']+)'", prepare):
        with open(path, "rb") as f:  # both programs read it from the page cache
            while f.read(1 << 24):
                pass
    script = ROOT / "bench" / "data" / f"{a.suite}.sql"
    script.write_text(prepare + ";\n".join(queries.values()) + ";\n")

    cells, load = {}, []
    for threads in a.threads:
        for turn in range(a.rounds):
            load.append(busy())
            runs = [lambda: run_pintaildb(binary, script, threads, a.runs),
                    lambda: run_pintaildb(a.against, script, threads, a.runs) if a.against else run_duckdb(a.suite, script, threads, a.runs, a.only)]
            order = (0, 1) if turn % 2 == 0 else (1, 0)
            done = {i: runs[i]() for i in order}
            if a.against and not alike(done[0]["rows"], done[1]["rows"]):
                sys.exit("the two binaries give different results")
            if not a.against:
                check(queries, done[0], done[1])
            for side in (0, 1):
                for name, times in zip(queries, done[side]["times"]):
                    cells.setdefault((name, threads), ([], []))[side].extend(times)
                cells.setdefault(("Load the CSV", threads), ([], []))[side].extend(done[side]["load"])
                cells.setdefault(("Peak memory, MB", threads), ([], []))[side].append(done[side]["memory"])

    known = [x for x in load if x is not None]
    idle = bool(known) and max(known) < 0.05
    commit = subprocess.run(["git", "describe", "--always", "--dirty"], cwd=ROOT, capture_output=True, text=True).stdout.strip()
    other = "the older build" if a.against else "DuckDB"
    state = "idle machine" if idle else "PROVISIONAL: other programs used up to " + (f"{max(known):.0%} of the machine" if known else "an unknown share")
    print(f"{cpu()}; pintaildb {commit}; DuckDB {duckdb.__version__}; scale factor {a.sf:g}; {state}\n")
    print(f"| Measured | Threads | pintaildb | {other} | pintaildb / {other} (95% interval) | |\n| --- | ---: | ---: | ---: | ---: | --- |")
    verdicts = {}
    for name in [*queries, "Load the CSV", "Peak memory, MB"]:
        for threads in a.threads:
            ours, theirs = cells[name, threads]
            ratio, low, high = interval(ours, theirs)
            verdicts[f"{name} @{threads}"] = verdict(low, high, len(ours))
            print(f"| {name} | {threads} | {statistics.median(ours):.1f} | {statistics.median(theirs):.1f} | {ratio:.2f} ({low:.2f} to {high:.2f}) | {verdict(low, high, len(ours))} |")

    if a.record:
        if not idle or a.against or commit.endswith("-dirty"):
            sys.exit("\nnot recorded: that needs an idle machine, a clean commit and DuckDB on the other side")
        pathlib.Path(a.record).parent.mkdir(parents=True, exist_ok=True)
        pathlib.Path(a.record).write_text(json.dumps({
            "commit": commit, "cpu": cpu(), "duckdb": duckdb.__version__, "sf": a.sf, "verdicts": verdicts,
            "cells": {f"{n} @{t}": {"pintaildb": o, "duckdb": d} for (n, t), (o, d) in cells.items()},
        }, indent=1) + "\n")
    if a.ratchet:
        before = json.loads(pathlib.Path(a.ratchet).read_text())["verdicts"]
        lost = [c for c, v in before.items() if v == "won" and verdicts.get(c, "won") != "won"]
        if lost:
            sys.exit("\nlost: " + ", ".join(lost))


if __name__ == "__main__":
    main()
