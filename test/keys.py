# /// script
# requires-python = ">=3.10"
# dependencies = ["duckdb==2.0.1"]
# ///
"""Compares queries that ask which keys there are, on random tables: DISTINCT, count(DISTINCT),
FULL JOIN of such results, and whether another row with the same key has another value.

    uv run test/keys.py [--seconds 60] [--seed 0] [--binary zig-out/bin/scaupdb]
"""
import argparse, concurrent.futures, csv, itertools, pathlib, random, subprocess, sys, time
import duckdb

ROOT = pathlib.Path(__file__).resolve().parent.parent
TYPES = {
    "BIGINT": "CAST({} AS BIGINT)",
    "VARCHAR": "CAST({} AS VARCHAR)",
    "DOUBLE": "CAST({} AS DOUBLE)",
    "DECIMAL(9,2)": "CAST({} AS DECIMAL(9,2))",
    "BOOLEAN": "{} % 2 = 0",
    "DATE": "DATE '2020-01-01' + CAST({} AS INTEGER)",
    "TIMESTAMP": "TIMESTAMP '2020-01-01 00:00:00' + INTERVAL 1 DAY * {}",
}
OTHER = "FROM t a, t b WHERE a.k = b.k AND a.v <> b.v"
KEYS = [
    "SELECT count(*), count(k), sum(k), sum(g), min(k), max(g) FROM (SELECT DISTINCT k, g FROM t)",
    "SELECT count(*), count(k), sum(k), count(v), min(v), max(v) FROM (SELECT k, v FROM t GROUP BY k, v)",
    "SELECT count(*), count(k), sum(k), min(wide), max(wide) FROM (SELECT DISTINCT k, g, wide FROM t)",
    "SELECT count(DISTINCT wide), count(DISTINCT k), count(DISTINCT id) FROM t",
    "SELECT g, count(DISTINCT k) FROM t GROUP BY g ORDER BY g LIMIT 20",
    "SELECT count(*), sum(k), sum(id) FROM (SELECT DISTINCT id, k FROM t WHERE id % 3 > 0)",
    "SELECT count(*), count(x.k), count(y.k), sum(x.k), sum(y.g) FROM (SELECT DISTINCT k, g FROM t WHERE id % 2 = 0) x FULL JOIN (SELECT DISTINCT k, g FROM t WHERE id % 3 = 0) y ON x.k = y.k AND x.g = y.g",
]
# These compare all rows of a key with each other.
PAIRS = [
    "SELECT count(*), sum(id) FROM t a WHERE EXISTS (SELECT 1 FROM t b WHERE a.k = b.k AND a.v <> b.v)",
    "SELECT count(*), sum(id) FROM t a WHERE NOT EXISTS (SELECT 1 FROM t b WHERE a.k = b.k AND b.v <> a.v)",
    "SELECT count(*), sum(id) FROM t a WHERE EXISTS (SELECT 1 FROM t b WHERE a.k = b.k AND a.v <> b.v AND b.g > 0)",
    f"SELECT count(*), sum(k) FROM (SELECT DISTINCT a.k {OTHER})",
    f"WITH w AS (SELECT a.k, a.v AS x, b.v AS y {OTHER}) SELECT count(*), sum(id) FROM t WHERE k IN (SELECT k FROM w)",
    f"WITH w AS (SELECT a.k, a.v AS x, b.v AS y {OTHER} AND a.id < 40000 AND b.id < 40000) SELECT count(*), sum(id) FROM t WHERE k IN (SELECT k FROM w)",
]


def text(v):
    return "NULL" if v is None else str(v).lower() if isinstance(v, bool) else str(v)


def same(theirs, mine):
    if isinstance(theirs, float):
        return mine != "NULL" and abs(theirs - float(mine)) <= 1e-9 * max(1, abs(theirs))
    return text(theirs) == mine


def check(binary, seed):
    r = random.Random(seed)
    rows, keys = r.choice([0, 1, 50, 3000, 60_000, 60_000, 250_000]), r.choice([1, 7, 900, 40_000, 10**7])
    type_ = r.choice(list(TYPES))

    def number(n):
        return f"((i * {r.choice([2654435761, 40503, 97])} + {n}) % 1000003)"

    def some(share, value):
        return f"CASE WHEN {number(5)} % 1000 < {share * 1000} THEN NULL ELSE {value} END"

    value = TYPES[type_].format(f"({number(3)} % {r.choice([1, 2, 3, 50])})")
    table = f"""CREATE TABLE t AS SELECT i AS id, {some(r.choice([0, 0, 0.05, 0.9]), f"{number(1)} % {keys}")} AS k,
        {some(r.choice([0, 0, 0.1, 0.95, 1]), value)} AS v, CAST({number(2)} % {r.choice([1, 5, 3000])} - 2 AS BIGINT) AS g,
        {number(7)} * {r.choice([1, 10**12])} AS wide FROM range({rows}) r(i)"""
    queries = KEYS + (PAIRS if rows / keys <= 60 else [])
    out = subprocess.run([binary, "--threads", str(r.choice([1, 2, 8])), "-c", ";".join([table, *queries])], capture_output=True, text=True, timeout=60)
    if out.returncode:
        return f"seed {seed}: {out.stderr.strip()[-600:]}"
    lines = out.stdout.splitlines()
    con = duckdb.connect(config={"threads": 2})
    con.execute(table)
    at = 0
    for q in queries:
        theirs = con.execute(q).fetchall()
        mine = list(csv.reader(lines[at + 1 : at + 1 + len(theirs)]))
        at += 1 + len(theirs)
        if len(mine) != len(theirs) or not all(same(x, y) for a, b in zip(theirs, mine) for x, y in zip(a, b, strict=True)):
            return f"seed {seed}: {q}\n  {mine[:3]} for {theirs[:3]}\n  {table}"


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--seconds", type=float, default=60)
    p.add_argument("--seed", type=int, default=0)
    p.add_argument("--binary", default=str(ROOT / "zig-out/bin/scaupdb"))
    a = p.parse_args()
    end, seeds, wrong, done = time.monotonic() + a.seconds, itertools.count(a.seed), [], 0
    with concurrent.futures.ThreadPoolExecutor(4) as pool:

        def work():
            results = []
            while time.monotonic() < end:
                results.append(check(a.binary, next(seeds)))
            return results

        for f in [pool.submit(work) for _ in range(4)]:
            done += len(f.result())
            wrong += [w for w in f.result() if w]
    for w in wrong[:5]:
        print("WRONG:", w)
    print(f"{done - len(wrong)} of {done} tables are equal")
    sys.exit(bool(wrong) or done == 0)


if __name__ == "__main__":
    main()
