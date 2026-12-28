# /// script
# requires-python = ">=3.10"
# dependencies = ["duckdb==2.0.1"]
# ///
"""Runs scripts that change and define tables in scaupdb and in DuckDB, and compares the last result.

    uv run test/statements.py [--binary zig-out/bin/scaupdb] [-v]

Each script runs in memory, and then in an attached database file, which is closed and opened again
in the middle. If DuckDB gives an error, scaupdb has to give one too, in its own words. -v shows them.
"""
import argparse, concurrent.futures as cf, csv, io, pathlib, re, subprocess, sys, tempfile
import duckdb

p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
p.add_argument("--binary", default=str(pathlib.Path(__file__).resolve().parent.parent / "zig-out/bin/scaupdb"))
p.add_argument("-v", action="store_true")
a = p.parse_args()
B = a.binary
K="CREATE TABLE k(i INTEGER PRIMARY KEY, j INTEGER CHECK (j <> 13), s VARCHAR DEFAULT 'd'); INSERT INTO k VALUES (1,1,'a'),(2,2,'b'),(3,NULL,NULL);"
END="; SELECT * FROM k ORDER BY ALL"
C=[
K+"INSERT INTO k VALUES (1,5,'x')", K+"INSERT INTO k VALUES (7,5,'x'),(7,6,'y')", K+"INSERT INTO k VALUES (NULL,5,'x')", K+"INSERT INTO k VALUES (9,13,'x')",
K+"UPDATE k SET i = 2 WHERE i = 1", K+"UPDATE k SET i = i + 1"+END, K+"UPDATE k SET i = 5 - i"+END, K+"UPDATE k SET j = 13 WHERE i = 2", K+"UPDATE k SET i = 4"+END,
K+"UPDATE k SET j = DEFAULT, s = DEFAULT WHERE i < 3"+END, K+"UPDATE k SET i = NULL WHERE i = 1",
K+"INSERT INTO k VALUES (1,9,'z'),(4,4,'q'),(4,5,'r') ON CONFLICT DO NOTHING"+END,
K+"INSERT INTO k VALUES (1,9,'z'),(4,4,'q') ON CONFLICT (i) DO UPDATE SET j = k.j + excluded.j, s = excluded.s"+END,
K+"INSERT INTO k VALUES (1,9,'z') ON CONFLICT (i) DO UPDATE SET j = 13"+END,
K+"INSERT INTO k VALUES (1,9,'z'),(2,9,'z') ON CONFLICT (i) DO UPDATE SET j = 7 WHERE k.j = 2"+END,
K+"INSERT INTO k VALUES (4,1,'z'),(4,2,'y') ON CONFLICT (i) DO UPDATE SET j = excluded.j"+END,
K+"INSERT INTO k VALUES (1,9,'z') ON CONFLICT (j) DO NOTHING", K+"INSERT OR REPLACE INTO k (i, j) VALUES (1, 50)"+END,
K+"INSERT INTO k (j) VALUES (3)", K+"INSERT INTO k (i, i) VALUES (3, 3)", K+"INSERT INTO k VALUES (8)", K+"INSERT INTO k (i) VALUES (8)"+END,
K+"INSERT INTO k BY NAME SELECT 5 AS i, 'n' AS s"+END, K+"INSERT INTO k BY NAME SELECT 5 AS zz",
K+"BEGIN; DELETE FROM k; INSERT INTO k VALUES (9,9,'n'); ROLLBACK"+END,
K+"BEGIN; UPDATE k SET j = 0; DROP TABLE k; ROLLBACK"+END, K+"BEGIN; ALTER TABLE k RENAME TO kk; CREATE TABLE k(z INTEGER); ROLLBACK"+END,
K+"BEGIN; ALTER TABLE k ADD COLUMN q INTEGER DEFAULT 1; UPDATE k SET q = 2; COMMIT"+END, K+"BEGIN; CREATE VIEW w AS SELECT 1; ROLLBACK; SELECT * FROM w",
K+"BEGIN; TRUNCATE k; COMMIT; INSERT INTO k VALUES (1,1,'again')"+END, K+"BEGIN; CREATE OR REPLACE TABLE k AS SELECT 1 AS i; ROLLBACK; INSERT INTO k VALUES (1,1,'x')",
"BEGIN; BEGIN","COMMIT","ROLLBACK",
K+"DELETE FROM k USING k AS o WHERE k.i = o.i + 1"+END, K+"DELETE FROM k AS x WHERE x.i = 2 RETURNING i, x.s", K+"UPDATE k AS x SET j = x.i * 10 WHERE x.i > 1 RETURNING *",
K+"UPDATE k SET j = o.j FROM k AS o WHERE k.i = o.i + 1"+END, K+"DELETE FROM k WHERE i IN (SELECT i FROM k WHERE j = 1)"+END, K+"DELETE FROM k WHERE j > (SELECT avg(j) FROM k)"+END,
K+"INSERT INTO k SELECT i + 10, j, s FROM k RETURNING i"
,K+"MERGE INTO k USING (VALUES (1,10),(5,50)) z(a,b) ON k.i = z.a WHEN MATCHED AND k.j = 99 THEN DELETE WHEN MATCHED THEN UPDATE SET j = b WHEN NOT MATCHED AND b > 60 THEN INSERT VALUES (a,b,'m') WHEN NOT MATCHED THEN INSERT (i) VALUES (a)"+END,
K+"MERGE INTO k USING k AS z ON k.i = z.j WHEN MATCHED THEN DO NOTHING WHEN NOT MATCHED THEN INSERT VALUES (z.i + 100, z.j, z.s)"+END,
K+"MERGE INTO k AS t USING (SELECT 2 AS a) z ON t.i = z.a WHEN MATCHED THEN DELETE"+END,
K+"MERGE INTO k USING (VALUES (7),(7)) z(a) ON k.i = z.a WHEN NOT MATCHED THEN INSERT (i) VALUES (a)",
"CREATE TABLE q(a INTEGER, b INTEGER, UNIQUE(a, b)); INSERT INTO q VALUES (1,NULL),(1,NULL),(1,2); INSERT INTO q VALUES (1,2)",
"CREATE TABLE q(a INTEGER UNIQUE, b INTEGER UNIQUE); INSERT INTO q VALUES (1,1); INSERT INTO q VALUES (2,1) ON CONFLICT DO NOTHING; SELECT * FROM q",
"CREATE TABLE q(a INTEGER UNIQUE, b INTEGER UNIQUE); INSERT INTO q VALUES (1,1); INSERT INTO q VALUES (2,1) ON CONFLICT (a) DO NOTHING; SELECT * FROM q",
"CREATE MACRO f(a) AS f(a) + 1; SELECT f(1)", "CREATE MACRO f(a) AS a + 1; CREATE MACRO g(a) AS f(a) * f(2); SELECT g(3), g(f(1))", "CREATE MACRO f(a) AS a+1; SELECT f(1,2)",
"CREATE MACRO f(a, b := 3) AS a+b; SELECT f(1), f(1, b := 5), f(1, 9)", "CREATE MACRO f(a) AS (SELECT max(range) FROM range(a)); SELECT f(5)", "CREATE MACRO f(x) AS x * 2; SELECT f(1 + 2), sum(f(i)) FROM range(4) t(i)",
"CREATE MACRO f(n) AS TABLE SELECT * FROM range(n) t(v); SELECT a.v, b.v FROM f(2) a, f(3) AS b ORDER BY ALL", "CREATE MACRO f() AS 5; DROP MACRO f; SELECT f()",
"CREATE VIEW a AS SELECT 1 AS x; CREATE VIEW b AS SELECT x + 1 AS y FROM a; SELECT b.y, a.x FROM a, b", "CREATE VIEW a AS SELECT 1 AS x; CREATE OR REPLACE VIEW a AS SELECT 2 AS z; FROM a",
"CREATE VIEW a AS SELECT 1 AS x; WITH a AS (SELECT 7 AS x) SELECT * FROM a", "CREATE VIEW a AS SELECT 1 AS x; CREATE TABLE a(i INTEGER)", "CREATE TABLE a(i INTEGER); CREATE VIEW a AS SELECT 1", "CREATE VIEW a AS SELECT * FROM nothing",
"CREATE VIEW a AS SELECT 1; DROP TABLE a", "CREATE TABLE a(i INTEGER); DROP VIEW a", "CREATE VIEW a AS WITH c AS (SELECT 3 AS n) SELECT * FROM c ORDER BY n LIMIT 1; SELECT n FROM a", "CREATE VIEW IF NOT EXISTS a AS SELECT 1 AS x; CREATE VIEW IF NOT EXISTS a AS SELECT 2 AS x; FROM a",
"CREATE TABLE q(i INTEGER); CREATE VIEW a AS SELECT * FROM q; DROP TABLE q; SELECT * FROM a", "CREATE TABLE q(i INTEGER); CREATE VIEW a(z) AS SELECT * FROM q; INSERT INTO q VALUES (4); SELECT z FROM a", "CREATE VIEW a AS SELECT 5 AS n; SELECT n FROM a AS b(m)", "CREATE VIEW a AS SELECT 5 AS n; SELECT m FROM a AS b(m)",
"CREATE SEQUENCE q; SELECT currval('q')", "CREATE SEQUENCE q MAXVALUE 2; SELECT nextval('q') FROM range(3)", "CREATE SEQUENCE q START 5 INCREMENT -2; SELECT nextval('q'), nextval('q') FROM range(2)", "CREATE SEQUENCE q; CREATE TABLE z(i INTEGER DEFAULT nextval('q'), s VARCHAR); INSERT INTO z (s) VALUES ('a'), ('b'); INSERT INTO z (s) VALUES ('c'); SELECT * FROM z",
"PREPARE q AS SELECT ?::INT + ?; EXECUTE q(1)", "PREPARE q AS SELECT $1 + $1; EXECUTE q(4)", "PREPARE q AS SELECT $a || $b; EXECUTE q(b := 'x', a := 'y')", "EXECUTE q(1)", "CREATE TABLE z(i INTEGER); PREPARE q AS INSERT INTO z VALUES ($1); EXECUTE q(5); EXECUTE q(6); SELECT * FROM z", "PREPARE q AS SELECT * FROM range(10) LIMIT ?; EXECUTE q(2)",
"SET VARIABLE a = 'it''s, x'; SELECT getvariable('a'), getvariable('b')", "SET VARIABLE a = DATE '2024-01-02'; SELECT getvariable('a') + 1", "SET VARIABLE a = (SELECT max(range) FROM range(5)); SELECT getvariable('a')", "SET VARIABLE a = NULL; SELECT getvariable('a')", "SET VARIABLE a = 1.25; SELECT getvariable('a') * 2",
"CREATE TABLE k(i INTEGER); ALTER TABLE k DROP COLUMN i", K+"ALTER TABLE k DROP COLUMN i", K+"ALTER TABLE k ADD COLUMN s INTEGER", K+"ALTER TABLE k ADD COLUMN IF NOT EXISTS s INTEGER"+END, K+"ALTER TABLE k ALTER s SET NOT NULL", K+"ALTER TABLE k ALTER s SET DEFAULT 'new'; INSERT INTO k (i) VALUES (8)"+END, K+"ALTER TABLE k ALTER s DROP DEFAULT; INSERT INTO k (i) VALUES (8)"+END, "CREATE TABLE k(s VARCHAR); INSERT INTO k VALUES ('1'),('x'); ALTER TABLE k ALTER s TYPE INTEGER", "CREATE TABLE k(s VARCHAR); INSERT INTO k VALUES ('1'),('22'); ALTER TABLE k ALTER s TYPE INTEGER USING length(s)"+END, "ALTER TABLE nope RENAME TO x", "ALTER TABLE IF EXISTS nope RENAME TO x; SELECT 1", K+"CREATE TABLE o(i INTEGER); ALTER TABLE k RENAME TO o", "CREATE TABLE k(i INTEGER PRIMARY KEY); ALTER TABLE k RENAME i TO n; INSERT INTO k VALUES (1); INSERT INTO k VALUES (1)",
"CREATE SCHEMA s; CREATE TABLE s.k(i INTEGER); DROP SCHEMA s", "CREATE SCHEMA s; CREATE TABLE s.k(i INTEGER); DROP SCHEMA s CASCADE; SELECT * FROM s.k", "CREATE SCHEMA s; CREATE TABLE s.k(i INTEGER); CREATE TABLE k(i INTEGER); INSERT INTO s.k VALUES (1); SELECT count(*) FROM k", "CREATE SCHEMA s; CREATE SCHEMA s", "CREATE TABLE s.k(i INTEGER)", "CREATE SCHEMA s; CREATE TABLE s.k(i INTEGER); INSERT INTO s.k VALUES (2); UPDATE s.k SET i = k.i + 1; SELECT k.i FROM s.k",
"CREATE TABLE k(i INTEGER, i INTEGER)", "CREATE TABLE k(i INTEGER PRIMARY KEY, j INTEGER PRIMARY KEY)", "CREATE TABLE k(i INTEGER, UNIQUE (z))", "CREATE TABLE k(i INTEGER DEFAULT 'x'); INSERT INTO k DEFAULT VALUES", "CREATE TABLE k(d DATE DEFAULT '2024-01-01', n DECIMAL(5,2) DEFAULT 1.5); INSERT INTO k DEFAULT VALUES; FROM k",
"CREATE TABLE k(i TINYINT); INSERT INTO k VALUES (100); UPDATE k SET i = i + 100", "CREATE TABLE k AS SELECT 1 AS a, 2 AS b; DELETE FROM k RETURNING a + b AS c", "CREATE TABLE k(a, b, c) AS SELECT 1, 2", "CREATE TABLE k(a) AS SELECT 1, 2; FROM k", "INSERT INTO nope VALUES (1)", "CREATE TEMP TABLE x AS SELECT 1 AS a; SELECT table_type FROM information_schema.tables",
K+"SELECT * FROM pragma_table_info('k')", K+"SELECT column_name, column_default, is_nullable FROM information_schema.columns ORDER BY ordinal_position", K+"PRAGMA table_info('k')",
]
FILES=[
"CREATE SCHEMA s; CREATE TABLE s.k(i INTEGER); INSERT INTO s.k VALUES (3); SELECT k.i FROM memory.s.k",
"CREATE SCHEMA s; CREATE TABLE s.k(i INTEGER); CREATE VIEW s.v AS SELECT i + 1 AS n FROM k; INSERT INTO s.k VALUES (1); SELECT n FROM s.v",
"CREATE SCHEMA s; CREATE VIEW s.v AS SELECT 1 AS n; DROP SCHEMA s", "CREATE SCHEMA s; CREATE VIEW s.v AS SELECT 1 AS n; DROP SCHEMA s CASCADE; SELECT * FROM s.v",
"CREATE SCHEMA s; CREATE TYPE s.mood AS ENUM ('a', 'b'); CREATE TABLE s.k(m mood DEFAULT 'b'); INSERT INTO s.k DEFAULT VALUES; SELECT m, 'a'::s.mood FROM s.k",
"CREATE TYPE mood AS ENUM ('a', 'b'); CREATE TABLE k(m mood); INSERT INTO k VALUES ('b'), ('a'); INSERT INTO k VALUES ('c')", "CREATE TYPE mood AS ENUM ('a', 'b'); CREATE TYPE mood AS INTEGER",
"CREATE SEQUENCE q START 5 INCREMENT 3; SELECT nextval('q'); SELECT nextval('q'); SELECT currval('q'), nextval('q')", "CREATE SEQUENCE q MAXVALUE 2; SELECT nextval('q'); SELECT nextval('q'); SELECT nextval('q')",
"CREATE SEQUENCE q; BEGIN; SELECT nextval('q'); SELECT nextval('q'); ROLLBACK; SELECT nextval('q')", "CREATE SEQUENCE q; CREATE TABLE k(i INTEGER DEFAULT nextval('q')); DROP SEQUENCE q", "CREATE SEQUENCE q; DROP SEQUENCE q; SELECT nextval('q')",
"CREATE SEQUENCE q; SELECT nextval('q'); BEGIN; DROP SEQUENCE q; ROLLBACK; SELECT nextval('q')", "CREATE SEQUENCE q; SELECT nextval('q'); CREATE OR REPLACE SEQUENCE q START 7; SELECT nextval('q')",
"CREATE MACRO f(a, b := 2) AS a * b; CREATE TABLE k(i INTEGER CHECK (f(i) > 4), j INTEGER DEFAULT f(3)); INSERT INTO k (i) VALUES (3); SELECT * FROM k", "CREATE MACRO f(a, b := 2) AS a * b; CREATE TABLE k(i INTEGER CHECK (f(i) > 4)); INSERT INTO k VALUES (1)",
"CREATE MACRO f(a) AS a * 2; CREATE TABLE k(i INTEGER DEFAULT f(1)); DROP MACRO f", "CREATE MACRO f(n) AS TABLE SELECT * FROM range(n) t(v); SELECT sum(v) FROM f(4)",
"BEGIN; CREATE VIEW v AS SELECT 1 AS x; CREATE TYPE t AS INTEGER; CREATE SCHEMA s; CREATE MACRO f() AS 1; CREATE SEQUENCE q; ROLLBACK; CREATE VIEW v AS SELECT 2 AS x; CREATE TYPE t AS INTEGER; CREATE SCHEMA s; CREATE MACRO f() AS 3; CREATE SEQUENCE q; SELECT x, f(), nextval('q') FROM v",
"CREATE TABLE k(i INTEGER); CREATE VIEW v AS SELECT * FROM k; BEGIN; DROP VIEW v; DROP TABLE k; ROLLBACK; INSERT INTO k VALUES (3); SELECT * FROM v",
K+"ALTER TABLE k RENAME TO m; INSERT INTO m (i) VALUES (1)", K+"ALTER TABLE k RENAME TO m; INSERT INTO m (i, j) VALUES (8, 13)", K+"ALTER TABLE k ADD COLUMN q INTEGER DEFAULT 6; INSERT INTO k (i) VALUES (9)"+END, K+"ALTER TABLE k ADD COLUMN q INTEGER DEFAULT 6; INSERT INTO k (i, j) VALUES (9, 13)",
"CREATE TABLE k(i INTEGER, j INTEGER, PRIMARY KEY (i, j)); INSERT INTO k VALUES (1, 1), (1, 2); INSERT INTO k VALUES (1, 2)", "CREATE TABLE k(i INTEGER CHECK (z > 1))", "CREATE TABLE k(i INTEGER DEFAULT nope(1))", "CREATE TABLE k(i INTEGER DEFAULT nextval('nope'))",
]
def split(q): return [x for x in re.findall(r"(?:'(?:[^']|'')*'|[^;'])+", q) if x.strip()]
# What belongs to the session, or to a transaction that is open, does not outlive it.
PC="CREATE TABLE p(i INTEGER PRIMARY KEY, n VARCHAR); CREATE TABLE c(i INTEGER REFERENCES p(i), z INTEGER); INSERT INTO p VALUES (1,'a'),(2,'b'),(3,'c'); INSERT INTO c VALUES (1,1),(NULL,2),(2,3);"
G="CREATE TABLE g(x INTEGER, y INTEGER GENERATED ALWAYS AS (x + 1), z AS (y * 2.5) VIRTUAL, w VARCHAR DEFAULT 'd'); INSERT INTO g VALUES (1, 'a'); INSERT INTO g (x) VALUES (5);"
M="CREATE TABLE m(i INTEGER PRIMARY KEY, j INTEGER); INSERT INTO m VALUES (1,1),(2,2),(3,3);"
SRC="(VALUES (1,10),(4,40)) s(i,j)"
def e(q): return q+"; SELECT * FROM "+q.split("CREATE TABLE ")[1].split("(")[0]+" ORDER BY ALL"
C+=[
# foreign keys
PC+"INSERT INTO c VALUES (9,9)", PC+"INSERT INTO c VALUES (3,9); SELECT * FROM c ORDER BY ALL", PC+"DELETE FROM p WHERE i = 1", PC+"DELETE FROM p WHERE i = 3; SELECT * FROM p ORDER BY ALL",
PC+"UPDATE c SET i = 3 WHERE i = 1; SELECT * FROM c ORDER BY ALL", PC+"UPDATE c SET i = 7 WHERE i = 1", PC+"UPDATE p SET i = 8 WHERE i = 1", PC+"UPDATE p SET n = 'q'; SELECT * FROM p ORDER BY ALL",
PC+"DROP TABLE p", PC+"DROP TABLE c; DROP TABLE p; SELECT 1", PC+"TRUNCATE p", PC+"DELETE FROM c; DELETE FROM p; SELECT count(*) FROM p",
PC+"ALTER TABLE c RENAME COLUMN i TO k", PC+"ALTER TABLE p RENAME COLUMN i TO k", PC+"ALTER TABLE p DROP COLUMN i", PC+"CREATE OR REPLACE TABLE p(i INTEGER)",
PC+"BEGIN; DELETE FROM c; ROLLBACK; SELECT * FROM c ORDER BY ALL", PC+"INSERT INTO c SELECT i, 5 FROM p; SELECT count(*) FROM c",
"CREATE TABLE p(i INTEGER); CREATE TABLE c(i INTEGER REFERENCES p(i))", "CREATE TABLE p(i INTEGER PRIMARY KEY); CREATE TABLE c(i VARCHAR REFERENCES p(i))", "CREATE TABLE c(i INTEGER REFERENCES nothing(i))",
"CREATE TABLE p(i INTEGER PRIMARY KEY); CREATE TABLE c(i INTEGER REFERENCES p ON DELETE CASCADE)", "CREATE TABLE p(i INTEGER, j INTEGER, UNIQUE (i, j)); CREATE TABLE c(a INTEGER, b INTEGER, FOREIGN KEY (a, b) REFERENCES p(i, j)); INSERT INTO p VALUES (1,2); INSERT INTO c VALUES (1,2),(1,NULL); SELECT * FROM c ORDER BY ALL",
"CREATE TABLE p(i INTEGER, j INTEGER, UNIQUE (i, j)); CREATE TABLE c(a INTEGER, b INTEGER, FOREIGN KEY (a, b) REFERENCES p(i, j)); INSERT INTO p VALUES (1,2); INSERT INTO c VALUES (2,1)",
"CREATE TABLE c(i INTEGER PRIMARY KEY, up INTEGER REFERENCES c(i)); INSERT INTO c VALUES (1,NULL); INSERT INTO c VALUES (2,1); SELECT * FROM c ORDER BY ALL", "CREATE TABLE c(i INTEGER PRIMARY KEY, up INTEGER REFERENCES c(i)); INSERT INTO c VALUES (1,5)",
# generated columns
e(G), G+"SELECT typeof(y) FROM g LIMIT 1", G+"INSERT INTO g VALUES (1,2,3,'a')", G+"INSERT INTO g (x, y) VALUES (1, 2)", G+"UPDATE g SET y = 1", e(G+"UPDATE g SET x = x * 10"), e(G+"UPDATE g SET w = 'n' WHERE y = 2"),
G+"UPDATE g SET x = 3 WHERE x = 1 RETURNING *", G+"DELETE FROM g WHERE y = 6; SELECT * FROM g", G+"ALTER TABLE g DROP COLUMN x", G+"INSERT INTO g VALUES (7, 'q') RETURNING *", G+"SELECT sum(y) FROM g WHERE z > 5",
"CREATE TABLE g(x INTEGER, y INTEGER AS (x + 1) STORED)", "CREATE TABLE g(x INTEGER, y INTEGER AS (z), z INTEGER AS (y))", "CREATE TABLE g(z INTEGER AS (y + 1), y INTEGER AS (x + 1), x INTEGER); INSERT INTO g VALUES (1); SELECT * FROM g", "CREATE TABLE g(x INTEGER, y INTEGER AS (nope + 1))",
"CREATE TABLE g(x INTEGER PRIMARY KEY, y INTEGER AS (x * 2), n INTEGER); INSERT INTO g VALUES (1, 1); INSERT INTO g VALUES (1, 9), (2, 2) ON CONFLICT DO UPDATE SET n = excluded.n; SELECT * FROM g ORDER BY ALL",
# indexes
"CREATE TABLE k(x INTEGER, y INTEGER); CREATE UNIQUE INDEX a ON k(x); INSERT INTO k VALUES (1,1); INSERT INTO k VALUES (1,2)", "CREATE TABLE k(x INTEGER, y INTEGER); CREATE UNIQUE INDEX a ON k(x, y); INSERT INTO k VALUES (1,1),(1,2),(NULL,1),(NULL,1); SELECT count(*) FROM k",
"CREATE TABLE k(x INTEGER); CREATE UNIQUE INDEX a ON k(x); DROP INDEX a; INSERT INTO k VALUES (1),(1); SELECT * FROM k", "CREATE TABLE k(x INTEGER); INSERT INTO k VALUES (1),(1); CREATE UNIQUE INDEX a ON k(x)", "CREATE TABLE k(x INTEGER); CREATE INDEX a ON k(x); CREATE INDEX a ON k(x)",
"CREATE TABLE k(x INTEGER); CREATE INDEX a ON k(x); CREATE INDEX IF NOT EXISTS a ON k(x); DROP INDEX a; DROP INDEX IF EXISTS a; SELECT 1", "DROP INDEX a", "CREATE TABLE k(x INTEGER); CREATE INDEX a ON k(y)", "CREATE TABLE k(x INTEGER); CREATE INDEX a ON k((x + 1), x DESC); INSERT INTO k VALUES (3); SELECT * FROM k",
"CREATE TABLE k(x INTEGER, y INTEGER); CREATE INDEX a ON k(x); ALTER TABLE k DROP COLUMN x", "CREATE TABLE k(x INTEGER, y INTEGER); CREATE UNIQUE INDEX a ON k(x); INSERT INTO k VALUES (1,1); INSERT INTO k VALUES (1,5) ON CONFLICT (x) DO UPDATE SET y = excluded.y; SELECT * FROM k",
# keys and CHECK in ALTER TABLE
"CREATE TABLE k(x INTEGER); INSERT INTO k VALUES (1),(1); ALTER TABLE k ADD PRIMARY KEY (x)", "CREATE TABLE k(x INTEGER); INSERT INTO k VALUES (NULL); ALTER TABLE k ADD PRIMARY KEY (x)", "CREATE TABLE k(x INTEGER PRIMARY KEY); ALTER TABLE k ADD PRIMARY KEY (x)", "CREATE TABLE k(x INTEGER); ALTER TABLE k ADD PRIMARY KEY (x); INSERT INTO k VALUES (1); INSERT INTO k VALUES (1)", "CREATE TABLE k(x INTEGER); ALTER TABLE k ADD PRIMARY KEY (x); INSERT INTO k VALUES (NULL)", "CREATE TABLE k(x INTEGER); ALTER TABLE k ADD PRIMARY KEY (y)",
"CREATE TABLE k(i INTEGER CHECK (i > 0 AND k.i < 9), j INTEGER); ALTER TABLE k RENAME COLUMN i TO z; INSERT INTO k VALUES (5, 5); SELECT * FROM k", "CREATE TABLE k(i INTEGER CHECK (i > 0), j INTEGER); ALTER TABLE k RENAME COLUMN i TO \"a b\"; INSERT INTO k VALUES (-1, 5)", "CREATE TABLE k(i INTEGER CHECK (i > 0), j INTEGER); ALTER TABLE k DROP COLUMN i; INSERT INTO k VALUES (-1); SELECT * FROM k", "CREATE TABLE k(i INTEGER CHECK (i > 0), j INTEGER); ALTER TABLE k DROP COLUMN j; INSERT INTO k VALUES (-1)", "CREATE TABLE k(i INTEGER, j INTEGER, CHECK (i > j)); ALTER TABLE k DROP COLUMN j", "CREATE TABLE k(i INTEGER CHECK (i > 0), j INTEGER); INSERT INTO k VALUES (1, 2); ALTER TABLE k ALTER j TYPE VARCHAR; SELECT i, j || 'x' FROM k", "CREATE TABLE k(i INTEGER CHECK (i > 0), j INTEGER); ALTER TABLE k ALTER i TYPE BIGINT",
# MERGE
M+"MERGE INTO m USING "+SRC+" USING (i) WHEN MATCHED THEN UPDATE WHEN NOT MATCHED THEN INSERT; SELECT * FROM m ORDER BY ALL", M+"MERGE INTO m USING "+SRC+" USING (i) WHEN MATCHED THEN UPDATE SET * WHEN NOT MATCHED THEN INSERT *; SELECT * FROM m ORDER BY ALL",
M+"MERGE INTO m USING (VALUES (10,1),(40,4)) s(j,i) USING (i) WHEN MATCHED THEN UPDATE BY NAME WHEN NOT MATCHED THEN INSERT BY NAME; SELECT * FROM m ORDER BY ALL", M+"MERGE INTO m USING "+SRC+" ON m.i = s.i WHEN MATCHED THEN UPDATE SET j = s.j WHEN NOT MATCHED BY SOURCE THEN DELETE WHEN NOT MATCHED THEN INSERT VALUES (s.i, s.j) RETURNING merge_action, *",
M+"MERGE INTO m USING "+SRC+" ON m.i = s.i WHEN NOT MATCHED BY SOURCE AND m.j > 2 THEN UPDATE SET j = 0 WHEN NOT MATCHED BY TARGET THEN INSERT VALUES (s.i, s.j); SELECT * FROM m ORDER BY ALL", M+"MERGE INTO m USING "+SRC+" ON m.i = s.i WHEN MATCHED THEN DELETE RETURNING *", M+"MERGE INTO m USING "+SRC+" ON m.i = s.i WHEN MATCHED THEN UPDATE SET i = 4 WHEN NOT MATCHED THEN INSERT VALUES (s.i, s.j)",
M+"MERGE INTO m USING "+SRC+" ON m.i = s.i WHEN MATCHED THEN UPDATE SET i = 9 WHEN NOT MATCHED THEN INSERT VALUES (s.i, s.j); SELECT * FROM m ORDER BY ALL", M+"MERGE INTO m USING (SELECT 1 AS i) s USING (i) WHEN NOT MATCHED THEN INSERT; SELECT * FROM m ORDER BY ALL", M+"WITH d AS (SELECT 2 AS i, 20 AS j) MERGE INTO m USING d ON m.i = d.i WHEN MATCHED THEN UPDATE SET j = d.j; SELECT * FROM m ORDER BY ALL",
# WITH, several columns, RETURNING
M+"WITH d AS (SELECT 7 AS x, 8 AS y), f AS (SELECT x + 1 AS x, y FROM d) INSERT INTO m SELECT * FROM f; SELECT * FROM m ORDER BY ALL", M+"WITH d AS (SELECT 2 AS y) UPDATE m SET j = (SELECT y * 50 FROM d) WHERE i IN (SELECT y FROM d); SELECT * FROM m ORDER BY ALL", M+"WITH d AS (SELECT 2 AS y) DELETE FROM m USING d WHERE m.i = d.y; SELECT * FROM m ORDER BY ALL", M+"WITH d AS (SELECT 2 AS y) SELECT * FROM m, d WHERE i = y",
"CREATE MACRO f(a) AS a + 1, (a, b) AS a + b; SELECT f(1), f(1, 2), f(f(2), f(3, 4))", "CREATE MACRO f(a) AS a, (a) AS a + 1", "CREATE MACRO f(a) AS a + 1, (a, b) AS a + b; SELECT f(1, 2, 3)", "CREATE MACRO f(a) AS TABLE (SELECT a AS x), (a, b) AS TABLE (SELECT a + b AS x); SELECT p.x, q.x FROM f(1) p, f(1, 2) q",
"CREATE SEQUENCE q MAXVALUE 2 CYCLE; SELECT nextval('q'), nextval('q'), nextval('q')", "CREATE SEQUENCE q INCREMENT -1 MINVALUE -2 MAXVALUE -1 CYCLE; SELECT nextval('q') FROM range(5)", "CREATE SEQUENCE q START 2 MAXVALUE 3 CYCLE; SELECT nextval('q'); SELECT nextval('q'); SELECT nextval('q')", "CREATE SEQUENCE q START 2 MAXVALUE 7; SELECT nextval('q'); SELECT min_value, max_value, increment_by, cycle, last_value, sql FROM duckdb_sequences()",
"CREATE TABLE k (x INTEGER); COMMENT ON TABLE k IS 'it''s'; COMMENT ON COLUMN k.x IS 'c'; SELECT t.comment, c.comment FROM duckdb_tables() t, duckdb_columns() c WHERE NOT c.internal", "CREATE VIEW k AS SELECT 1 AS x; COMMENT ON VIEW k IS 'hi'; SELECT comment FROM duckdb_views() WHERE view_name = 'k'",
"CREATE SCHEMA s1; CREATE TABLE k AS SELECT 0 AS x; USE s1; CREATE TABLE k AS SELECT 1 AS x; INSERT INTO k VALUES (5); UPDATE main.k SET x = 9; DELETE FROM k WHERE x = 1; SELECT * FROM k, main.k AS m", "CREATE SCHEMA s1; USE s1; CREATE TABLE p (i INTEGER PRIMARY KEY); CREATE TABLE c (i INTEGER REFERENCES p); INSERT INTO p VALUES (1); INSERT INTO c VALUES (2)", "CREATE SCHEMA s1; USE s1; CREATE TABLE k (i INTEGER); ALTER TABLE k RENAME TO j; SELECT * FROM s1.j",
"CREATE SCHEMA s1; CREATE TABLE k AS SELECT 1 AS x; USE s1; CREATE VIEW v AS FROM k; CREATE TABLE k AS SELECT 2 AS x; USE main; SELECT * FROM s1.v",
M+"UPDATE m SET (i, j) = (i + 10, i) WHERE i > 1; SELECT * FROM m ORDER BY ALL", M+"UPDATE m SET (i, j) = (1)", M+"UPDATE m SET (i, j) = (SELECT 3, 4)", M+"INSERT INTO m VALUES (3,30),(1,10),(9,90) ON CONFLICT DO UPDATE SET j = excluded.j RETURNING *", M+"INSERT INTO m VALUES (1,10),(9,90) ON CONFLICT DO UPDATE SET j = excluded.j WHERE m.j > 5 RETURNING *", M+"INSERT OR REPLACE INTO m VALUES (1,10) RETURNING j, i",
]
SESSION=re.compile(r"\b(USE|PREPARE|SET VARIABLE|TEMP|BEGIN|COMMIT|ROLLBACK|pragma_table_info|PRAGMA|information_schema)\b", re.I)
def middle(parts):
    """Where the database is closed: before the last statement, or before BEGIN."""
    for n, x in enumerate(parts):
        if x.strip().upper()=='BEGIN': return n
    return len(parts)-1
def in_file(q, folder, who, i):
    parts=split(q); at="ATTACH '%s/%s%d.db' AS d; USE d"%(folder, who, i)
    m=middle(parts)
    return [[at]+parts[:m]+["USE memory", "DETACH d"], [at]+parts[m:]]
def result(c, parts):
    r=[]
    for x in parts: r=c.execute(x).fetchall()
    return r
def show(r): return sorted(tuple('NULL' if v is None else ('true' if v is True else 'false' if v is False else str(v)) for v in x) for x in r)
def duck(runs):
    try:
        for parts in runs:
            c=duckdb.connect(); r=result(c, parts); c.close()
        return show(r)
    except Exception as e: return 'ERR '+str(e).split('\n')[0]
def ours(runs):
    for parts in runs:
        p=subprocess.run([B,'-c',"; ".join(parts[:-1]+["SELECT 'the last one' AS mark", parts[-1]])],capture_output=True,text=True,timeout=30)
        if p.returncode: return ('ERR ' if p.returncode==1 else 'CRASH ')+p.stderr.split('\n')[0]
    text=p.stdout.split("mark\nthe last one\n",1)[1]
    return sorted(map(tuple,list(csv.reader(io.StringIO(text)))[1:]))
with tempfile.TemporaryDirectory() as folder, cf.ThreadPoolExecutor(5) as ex:
    names=C+FILES
    alone=[(q, [split(q)], [split(q)]) for q in names]
    again=[(q+'   -- in a file', in_file(q, folder, 'ours', i), in_file(q, folder, 'duck', i)) for i, q in enumerate(names) if len(split(q))>1 and (not SESSION.search(q) or 'ROLLBACK' in q and split(q)[0].strip().upper()!='ROLLBACK' and not re.search('PRAGMA|TEMP', q))]
    jobs=alone+again
    mine=list(ex.map(lambda j: ours(j[1]), jobs))
    bad=0
    for (q, _, theirs), m in zip(jobs, mine):
        d=duck(theirs); ok=(isinstance(m,str) and isinstance(d,str) and not m.startswith('CRASH')) or m==d
        if isinstance(d,list) and isinstance(m,list) and not ok and len(m)==0 and all(len(x)==1 for x in d) and 'SELECT' not in q.split(';')[-1].upper() and 'RETURNING' not in q: ok=True
        if a.v and isinstance(m,str): print('  refused:',m[:120],'<=',q[-60:])
        if not ok: bad+=1; print('>',q.replace(K,'K '),'\n   ours',m,'\n   duck',d)
print(len(jobs)-bad,'of',len(jobs),'alike,',len(again),'of them in a database file that was closed and opened again')
sys.exit(bad > 0)
