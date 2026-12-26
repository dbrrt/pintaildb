# /// script
# requires-python = ">=3.10"
# dependencies = ["duckdb==2.0.1"]
# ///
"""Compares database files of pintaildb and DuckDB: how long it takes to write, open and change
them, the first query after opening, and their size.

    uv run bench/store.py [--sf 1] [--threads 8] [--rounds 7]

Both take turns, and both read files that the system has in memory. The time is that of the
statements, without the start of the program.
"""
import argparse, pathlib, statistics, subprocess, tempfile, time
import duckdb
from tpch import ROOT, generate, queries, same

import csv, io


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--sf", type=float, default=1)
    p.add_argument("--threads", type=int, default=8)
    p.add_argument("--rounds", type=int, default=7)
    p.add_argument("--binary", default=str(ROOT / "zig-out/bin/pintaildb"))
    p.add_argument("--folder", help="where to put the files, for example on another disk")
    a = p.parse_args()
    data = generate(a.sf)
    load = (data / "load.sql").read_text()
    with tempfile.TemporaryDirectory(dir=a.folder) as folder:
        folder = pathlib.Path(folder)

        def ours(name, script):
            """Milliseconds of ATTACH and all that comes after, and the last result."""
            path = folder / "script.sql"
            path.write_text(f"ATTACH '{folder / name}' AS x; USE x;\n" + script)
            out = subprocess.run([a.binary, "--threads", str(a.threads), "--timer", path], capture_output=True, text=True, check=True)
            times = [int(l.split()[1]) for l in out.stderr.splitlines()]
            return sum(times) / 1e6, list(csv.reader(io.StringIO(out.stdout)))[1:]

        def theirs(name, script):
            start = time.perf_counter()
            con = duckdb.connect(str(folder / name), config={"threads": a.threads})
            rows = con.execute(script).fetchall()
            spent = time.perf_counter() - start
            con.close()
            return spent * 1e3, rows

        def row(what, x, y, unit="ms"):
            x, y = statistics.median(x), statistics.median(y)
            print(f"| {what} | {x:.2f} | {y:.2f} | {x / y:.2f} |", flush=True)

        print(f"DuckDB {duckdb.__version__}, scale factor {a.sf:g}, {a.threads} threads, medians in ms\n")
        print("| Measured | pintaildb | DuckDB | pintaildb / DuckDB |\n| --- | ---: | ---: | ---: |")
        times = [(ours(f"p{i}.db", load)[0], theirs(f"d{i}.db", load + "CHECKPOINT;")[0]) for i in range(2)]
        row("Load the CSV into a file", *zip(*times))
        row("Size, MB", [(folder / "p0.db").stat().st_size / 1e6], [(folder / "d0.db").stat().st_size / 1e6])
        q = queries()
        steps = {
            "Open, and count the rows of a table": "SELECT count(*) FROM lineitem",
            "Open, and find one order": "SELECT * FROM orders WHERE o_orderkey = 3000001",
            **{f"Open, and TPC-H {n}": q[n] for n in ("Q1", "Q3", "Q6", "Q9", "Q18")},
            "Open, and all 22 TPC-H queries": ";\n".join(q.values()),
        }
        for what, script in steps.items():
            times = []
            for _ in range(a.rounds if "all" not in what else 3):
                x, mine = ours("p0.db", script)
                y, rows = theirs("d0.db", script)
                if ";" not in script and not same(mine, rows):
                    raise SystemExit(f"{what}: the results are different")
                times.append((x, y))
            row(what, *zip(*times))
        for db in (ours, theirs):
            db({ours: "p1.db", theirs: "d1.db"}[db], "CREATE TABLE small (a BIGINT, s VARCHAR)")
        insert = "INSERT INTO small VALUES (1, 'one'), (2, 'two');\n" * 50
        times = [(ours("p1.db", insert)[0] / 50, theirs("d1.db", insert)[0] / 50) for _ in range(a.rounds)]
        row("One of 50 small commits", *zip(*times))


if __name__ == "__main__":
    main()
