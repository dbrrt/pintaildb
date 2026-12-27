# /// script
# requires-python = ">=3.10"
# dependencies = ["duckdb==2.0.1"]
# ///
"""Files in both directions: DuckDB reads what scaupdb writes, and both read the same files in many ways.

    uv run test/files.py [--binary zig-out/bin/scaupdb] [-v]
"""
import argparse, concurrent.futures as cf, csv, datetime, decimal, gzip, io, os, pathlib, subprocess, sys, tempfile
import duckdb

p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
p.add_argument("--binary", default=str(pathlib.Path(__file__).resolve().parent.parent / "zig-out/bin/scaupdb"))
p.add_argument("-v", action="store_true")
a = p.parse_args()
binary = str(pathlib.Path(a.binary).resolve())

FILES = {
    "a.csv": "a,s\n1,nil\n,\nnil,\"\"\n3,\"nil\"\n", "b.csv": "a,s\n1,nil\nnil,\n3,\"nil\"\n", "e1.csv": "a,b\n1,\n", "e2.csv": "a,b\n1,5\n",
    "c1.csv": "a,b\n1,x\n", "c2.csv": "b,a\ny,2\n", "c3.csv": "a,b\n1.5,z\n", "c4.csv": "a,c\n5,6\n", "c5.csv": "a\n1\n",
    "d1.csv": "a\n2024-01-01\n", "d2.csv": "a\n2024-01-01 10:00:00\n", "d3.csv": "a\n5\n", "s.csv": "# c\nhello\na,b\n1,2\n",
    "p/y=2024/m=01/a.csv": "v\n1\n", "p/y=x/m=02/a.csv": "v\n2\n", "r/v=7/a.csv": "v,w\n1,2\n", "r/b.csv": "v,w\n5,6\n", "h/k=a%2Fb/x.csv": "n\n1\n", "h/k=__HIVE_DEFAULT_PARTITION__/x.csv": "n\n2\n",
    "m1.json": '{"a":1,"b":"x"}\n{"a":2}\n', "m2.json": '{"b":"y","c":true}\n', "m3.json": '{"a":1.5}\n', "dt.json": '{"d":"2024-01-01"}\n{"d":"2024-01-01 10:00:00"}\n', "ts.json": '[{"d":"2024-01-01 10:00:00","e":"2024-02-01"}, {"d":null}]', "dup.json": '{"a":1,"a":2}\n', "mix.json": '{"a":1}\n5\n', "nums.json": "1\n2\n", "bad.json": '{"a":1}\n{"a":\n', "ea.json": "[]", "none.json": "", "arr2.json": '[{"a":1},{"a":2}]\n[{"a":3}]', "any.json": '{"a":true}\n{"a":1}\n{"a":"x"}\n{"a":[1]}\n{"a":null}\n', "cat.json": '{"a":"x"}{"a":"y"}', "comma.json": '{"a":1},\n{"a":2}\n', "nl.json": 'null\n{"a":1}\n', "esc.json": '{"a":"\\u00e9\\n\\ud83d\\ude00\\"","A":1,"b c":2}', "jp/y=1/q.json": '{"a":1}\n',
    "crlf.csv": "a,b\r\n1,nil\r\nnil,2\r\n",
}
BOTH = """
FROM read_csv('a.csv', nullstr='nil')
FROM read_csv('a.csv', nullstr=['nil',''])
FROM 'a.csv'
FROM read_csv('b.csv', nullstr='nil')
FROM read_csv('b.csv', nullstr='nil', all_varchar=true)
FROM read_csv('crlf.csv', nullstr='nil')
FROM read_csv(['e1.csv','e2.csv'])
FROM read_csv(['e2.csv','e1.csv'])
FROM read_csv(['d1.csv','d3.csv'])
FROM read_csv(['c1.csv','c2.csv'])
FROM read_csv(['c1.csv','c3.csv'])
FROM read_csv(['c1.csv','c4.csv'])
FROM read_csv(['c5.csv','c1.csv'])
FROM read_csv(['c1.csv','c5.csv'])
FROM read_csv(['c1.csv','c3.csv','c4.csv'], union_by_name=true)
FROM 'c[12].csv'
FROM 'c?.csv'
FROM 'nothing*.csv'
FROM read_csv(['c1.csv','c1.csv'], filename=true)
FROM read_csv('c1.csv', filename='f')
FROM read_csv([])
FROM 'p/**/*.csv'
FROM read_csv('p/y=2024/m=01/a.csv')
FROM read_csv('p/*/*/a.csv', filename=true)
FROM read_csv('p/*/*/a.csv', hive_partitioning=false)
FROM 'r/*/*.csv'
FROM 'r/**/*.csv'
FROM read_csv('r/**/*.csv', hive_partitioning=true)
FROM 'h/*/x.csv'
SELECT k, sum(n) FROM 'h/**/*.csv' GROUP BY k
FROM read_csv('s.csv', skip=2)
FROM read_csv('s.csv', skip=2, header=true)
FROM read_csv('c1.csv', skip=1, header=false)
FROM read_csv('e2.csv', names=['x','y'])
FROM read_csv('e2.csv', names=['x','y'], header=false)
FROM read_csv('e2.csv', names=['x'])
FROM read_csv('e2.csv', names=['x','y','z'])
FROM read_csv('c1.csv', columns={'x':'INTEGER','y':'VARCHAR'})
FROM read_csv('c1.csv', columns={'x':'INTEGER'})
FROM read_csv('c1.csv', types={'a':'VARCHAR'})
FROM read_csv('c1.csv', dtypes=['DOUBLE','VARCHAR'])
FROM read_csv('c1.csv', types={'zz':'VARCHAR'})
FROM read_csv('c1.csv', nullstr=['x','1'])
FROM read_csv('c1.csv', nope=true)
FROM 'm.csv.gz'
CREATE TABLE k (a INTEGER, b VARCHAR); COPY k FROM 'e*.csv'; FROM k
CREATE TABLE k (a INTEGER, b VARCHAR); COPY k (b) FROM 'c5.csv'; FROM k
CREATE TABLE k (a INTEGER, b VARCHAR); COPY k (b, a) FROM 'c2.csv' (HEADER); FROM k
CREATE TABLE k (a INTEGER, b VARCHAR); COPY k FROM 'b.csv' (HEADER, NULL 'nil'); FROM k
CREATE TABLE k (a INTEGER, b VARCHAR); COPY k FROM 'm.csv.gz' (HEADER)
CREATE TABLE k AS SELECT 'nil' AS a, '' AS b, NULL AS c; COPY k TO 'o.csv' (NULL 'nil'); FROM read_csv('o.csv', nullstr='', all_varchar=true, header=true)
COPY (SELECT 1 AS a, 2 AS b) TO 'x1' (FORMAT csv, PARTITION_BY (a, b))
COPY (SELECT 1 AS a, 2 AS b) TO 'p' (FORMAT csv, PARTITION_BY (a))
COPY (SELECT i % 3 AS a, i AS b FROM range(10) t(i)) TO 'x2' (FORMAT csv, PARTITION_BY (a)); SELECT a, sum(b) FROM 'x2/*/*.csv' GROUP BY a
COPY (SELECT i % 3 AS a, i AS b FROM range(10) t(i)) TO 'x3' (FORMAT parquet, PARTITION_BY (a)); SELECT a, sum(b) FROM 'x3/*/*.parquet' GROUP BY a
FROM read_parquet(['q1.parquet','q2.parquet'])
FROM read_parquet(['q1.parquet','q3.parquet'])
FROM read_parquet(['q3.parquet','q1.parquet'])
FROM read_parquet(['q1.parquet','q2.parquet'], union_by_name=true)
FROM read_parquet(['q1.parquet','q3.parquet'], union_by_name=true)
FROM read_parquet(['q2.parquet','q1.parquet'])
FROM read_parquet('q[13].parquet', filename=true)
SELECT filename FROM read_parquet('q[13].parquet', filename=true) WHERE a > 1
FROM read_json(['m1.json','m2.json'])
FROM read_json(['m1.json','m3.json'])
FROM read_json(['m2.json','m1.json'], union_by_name=true)
FROM 'dt.json'
FROM 'ts.json'
FROM 'dup.json'
FROM 'mix.json'
FROM 'nums.json'
FROM 'bad.json'
FROM 'ea.json'
FROM 'none.json'
FROM 'any.json'
FROM 'cat.json'
FROM 'comma.json'
FROM 'nl.json'
FROM 'esc.json'
FROM read_json('m1.json', columns={'a':'VARCHAR','c':'INTEGER'})
FROM read_json('m1.json', columns={'b':'INTEGER'})
FROM read_json('any.json', columns={'a':'VARCHAR'})
FROM read_json('m3.json', columns={'a':'INTEGER'})
FROM read_json('esc.json', columns={'a':'VARCHAR'})
FROM read_json('m1.json', filename=true)
FROM read_json('jp/*/q.json')
SELECT * FROM (SELECT b ->> '$.x[1].y' AS v FROM (VALUES ('{"x":[1,{"y":"é"}]}'), (NULL), ('{}'), ('{"x":[]}')) t(b))
SELECT json_extract('[1 , 2.50, 1e2, true ]', '$') AS a, json_extract('[1,2,3]', '$[#-1]') AS b, json_type('-1') AS c, json_type('[1]', '$[4]') AS d, json_array_length('{"a":[1,2]}', '$.a') AS e, json_valid('[1,]') AS f, json_valid('01') AS g
SELECT json_extract('{"a":1}', '$.') AS a
SELECT count(*), sum(i), min(d), max(s) FROM 'groups.parquet' WHERE i BETWEEN 5000 AND 5010
SELECT count(*), sum(i) FROM 'groups.parquet' WHERE i > 7000.5 AND 8000 >= i
SELECT count(*), sum(i) FROM 'groups.parquet' WHERE d = DATE '2020-01-05' OR i < 10
SELECT count(*), sum(i) FROM 'groups.parquet' WHERE d < DATE '2020-01-01' + INTERVAL 2 DAY AND s <> 'x'
SELECT count(*), sum(i) FROM 'groups.parquet' WHERE n < 100
SELECT count(*), sum(i) FROM 'groups.parquet' WHERE p >= 99.99
SELECT count(*), sum(i) FROM 'groups.parquet' WHERE ts > DATE '2020-01-03'
SELECT count(*), sum(i) FROM 'groups.parquet' WHERE i = 20000
SELECT (SELECT count(*) FROM 'groups.parquet' g WHERE g.i = x.v) AS n FROM (VALUES (5), (3000)) x(v)
SELECT count(*), count(g.i) FROM range(3) r(k) LEFT JOIN 'groups.parquet' g ON g.i = r.k WHERE g.i < 2
SELECT g.i FROM (VALUES (1), (2)) r(k) POSITIONAL JOIN 'groups.parquet' g WHERE g.i > 100
""".strip().splitlines()
# What scaupdb writes for these, DuckDB has to read back as it was.
TABLES = {
    "mixed": "SELECT i, CASE WHEN i % 7 = 0 THEN NULL ELSE i * 1000003 END AS n, (i % 200)::DECIMAL(9,2) / 3 AS p, DATE '2020-01-01' + (i % 900)::INTEGER AS d, TIMESTAMP '2020-01-01' + INTERVAL (i) SECOND AS ts, i % 3 = 0 AS b, i / 7 AS x, CASE WHEN i % 5 = 0 THEN NULL ELSE 'text ' || i % 11 END AS few, 'ü' || i * 7919 AS many FROM range({n}) t(i)",
    "nulls": "SELECT NULL::INTEGER AS a, NULL::VARCHAR AS b, NULL::DOUBLE AS c, i AS d FROM range({n}) t(i)",
    "small": "SELECT (i % 100)::TINYINT AS a, (i % 1000)::SMALLINT AS b, i::INTEGER AS c, 'one' AS s, '' AS e, true AS t FROM range({n}) t(i)",
}


def cell(v):
    if v is None: return "NULL"
    if isinstance(v, bool): return str(v).lower()
    if isinstance(v, (float, decimal.Decimal)): return f"{float(v):.10g}"
    return str(v)


def text(v):
    try: return f"{float(v):.10g}" if v not in ("NULL", "") and not v[0].isalpha() and "_" not in v else v
    except ValueError: return v


def ours(folder, q):
    r = subprocess.run([binary, "--threads", "3", "-c", q], capture_output=True, text=True, timeout=60, cwd=folder)
    if r.returncode: return ("ERR " if r.returncode == 1 else "CRASH ") + r.stderr[:300]
    rows = list(csv.reader(io.StringIO(r.stdout)))
    return rows[0] if rows else [], sorted([text(v) for v in x] for x in rows[1:])


def theirs(folder, q):
    con = duckdb.connect()
    here = os.getcwd()
    os.chdir(folder)
    try:
        r = con.execute(q)
        names = [d[0].replace('count_star()', 'count(*)') for d in r.description]
        return names, sorted([text(cell(v)) for v in x] for x in r.fetchall())
    except duckdb.Error as e:
        return "ERR " + str(e)[:300]
    finally:
        os.chdir(here)


bad = done = 0


def report(what, mine, other):
    global bad, done
    done += 1
    same = mine == other or (isinstance(mine, str) and isinstance(other, str) and mine.startswith("ERR"))
    if isinstance(mine, tuple) and isinstance(other, tuple) and mine[1] == other[1] == []: same = True
    if a.v and isinstance(mine, str): print("  refused:", mine[:140].replace("\n", " "), "<=", what)
    if not same:
        bad += 1
        print(">", what, "\n   scaupdb", str(mine)[:400], "\n   DuckDB ", str(other)[:400])


with tempfile.TemporaryDirectory() as folder:
    sides = [pathlib.Path(folder, x) for x in "od"]
    for side in sides:
        for name, content in FILES.items():
            (side / name).parent.mkdir(parents=True, exist_ok=True)
            (side / name).write_bytes(content.encode())
        (side / "m.csv.gz").write_bytes(gzip.compress(b"a\n1\n") + gzip.compress(b"2\n"))
        for name, q in {"q1": "SELECT 1 AS a", "q2": "SELECT 'x' AS a, 2 AS b", "q3": "SELECT 2.5 AS a"}.items():
            duckdb.sql(f"COPY ({q}) TO '{side}/{name}.parquet'")
        duckdb.sql(f"COPY (SELECT i, 10000 - i AS n, DATE '2020-01-01' + (i // 1000)::INTEGER AS d, TIMESTAMP '2020-01-01' + INTERVAL (i) MINUTE AS ts, (i / 100)::DECIMAL(9,2) AS p, 's' || i % 9 AS s FROM range(10000) t(i)) TO '{side}/groups.parquet' (ROW_GROUP_SIZE 2048)")
    queries = [q for q in BOTH if q]
    with cf.ThreadPoolExecutor(5) as pool:
        mine = list(pool.map(lambda q: ours(sides[0], q), queries))
    for q, m in zip(queries, mine): report(q, m, theirs(sides[1], q))

    jobs = [(name, n, how) for name in TABLES for n in (0, 1, 9, 5000) for how in ("snappy", "gzip", "zstd", "lz4", "uncompressed")]
    jobs += [("mixed", 300_000, how) for how in ("snappy", "zstd")] + [("mixed", 20_000, "zstd, ROW_GROUP_SIZE 777"), ("mixed", 20_000, "snappy, ROW_GROUP_SIZE 5001")]

    def write(job):
        name, n, how = job
        path = sides[0] / f"{name}-{n}-{how.replace(' ', '')}.parquet"
        r = subprocess.run([binary, "--threads", "3", "-c", f"COPY ({TABLES[name].format(n=n)}) TO '{path}' (COMPRESSION {how})"], capture_output=True, text=True, timeout=60)
        return path, r.stderr

    with cf.ThreadPoolExecutor(4) as pool:
        written = list(pool.map(write, jobs))
    for (name, n, how), (path, problem) in zip(jobs, written):
        q = TABLES[name].format(n=n)
        if problem: report(f"{name} {n} {how}", "ERR " + problem, "")
        else:
            try:
                # Decimals divide differently, so that column is compared rounded.
                sides_ = [f"SELECT {'* REPLACE (round(p::DOUBLE, 4) AS p, round(x, 9) AS x)' if name == 'mixed' else '*'} FROM {t}" for t in (f"({q})", f"'{path}'")]
                both = duckdb.execute(f"SELECT count(*) FROM (({sides_[0]} EXCEPT ALL {sides_[1]}) UNION ALL ({sides_[1]} EXCEPT ALL {sides_[0]}))").fetchone()[0]
                types = [str(t) for t in duckdb.sql(f"FROM '{path}'").types]
                wanted = [str(t) for t in duckdb.sql(q).types]
                report(f"{name} {n} {how}", (both, [t for t, w in zip(types, wanted) if t != w and not t.startswith("DECIMAL") and not w.startswith("DECIMAL")]), (0, []))
            except duckdb.Error as e:
                report(f"{name} {n} {how}", "CRASH in DuckDB: " + str(e)[:300], "")
print(done - bad, "of", done, "alike")
sys.exit(bad > 0)
