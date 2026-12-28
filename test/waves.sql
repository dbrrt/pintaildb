-- The waves from 061 to 374. Each SQL wave has the statements that must give the same as in DuckDB.
-- test/waves.py runs them. A line is one test, and its last statement gives the result.
-- "=" before a line: the exact output of scaupdb is on the next line, because DuckDB has no such thing.
-- setup
CREATE TABLE e (id INTEGER, s VARCHAR, t VARCHAR, ts TIMESTAMP, n INTEGER, x DOUBLE, p DECIMAL(9,2));
INSERT INTO e VALUES (1, 'Hello World', 'l', TIMESTAMP '2024-02-29 13:45:30.123456', 5, 2.5, 1.25), (2, 'Zürich ÄÖ', 'ü', TIMESTAMP '1969-12-31 23:59:59', -3, -1.75, -2.50), (3, '', '', TIMESTAMP '2000-01-01', 0, 0, 0), (4, NULL, NULL, NULL, NULL, NULL, NULL), (5, '  a_b%c  ', '%', TIMESTAMP '2026-12-28 07:00:00', 12, 1e10, 99.99), (6, 'one,two,,three', ',', TIMESTAMP '1900-03-01 00:00:01', 255, 0.1, 3.33), (7, 'ΑΒΓ straße', 'ß', TIMESTAMP '2024-12-30 12:00:00', 1000000, -0.5, 10);
-- # Text
-- 061 LIKE with ESCAPE
SELECT id FROM e WHERE s LIKE '%$_b$%%' ESCAPE '$'
SELECT id FROM e WHERE s NOT LIKE '%!%%' ESCAPE '!'
-- 062 ILIKE, upper and lower for all letters
SELECT id, upper(s), lower(s) FROM e
SELECT id FROM e WHERE s ILIKE '%ä%' OR s ILIKE 'αβ%'
SELECT id FROM e WHERE s NOT ILIKE '%WORLD'
-- 063 lpad and rpad
SELECT id, lpad(s, 5, 'xy'), rpad(s, 12, '-') FROM e
-- 064 repeat
SELECT id, repeat(s, 3), repeat(s, 0) FROM e
-- 065 trim with characters
SELECT id, trim(s, ' a'), ltrim(s, 'Ho'), rtrim(s, 'dl c') FROM e
SELECT trim(BOTH 'x' FROM 'xxaxx'), trim(LEADING 'x' FROM 'xxaxx'), trim(TRAILING 'x' FROM 'xxaxx')
-- 066 Codes of characters
SELECT id, ascii(s), unicode(s), ord(s) FROM e
SELECT chr(65), chr(252), chr(8364)
-- 067 Sizes of strings
SELECT id, strlen(s), bit_length(s), length(s), char_length(s), character_length(s) FROM e
-- 068 split_part
SELECT id, split_part(s, ',', 1), split_part(s, ',', 4), split_part(s, ',', 9), split_part(s, ' ', -1) FROM e
-- 069 translate
SELECT id, translate(s, 'lüa', 'LU') FROM e
-- 070 md5, sha1 and sha256
SELECT id, md5(s), sha256(s) FROM e
SELECT sha1('abc')
-- 071 hex and binary text
SELECT id, hex(s), to_hex(s) FROM e
SELECT hex(255), bin(10), to_base(255, 16), to_base(5, 2)
-- 072 Distances between strings
SELECT id, levenshtein(s, 'Hello'), editdist3(s, 'one,two') FROM e
SELECT hamming('abcd', 'abxd'), mismatches('aa', 'ab'), damerau_levenshtein('abcd', 'abdc'), jaccard('duck', 'luck')
SELECT jaro_similarity('duck', 'duckdb'), jaro_winkler_similarity('duck', 'duckdb')
-- 073 concat_ws
SELECT id, concat_ws('-', s, t, id) FROM e
-- 074 position and more names for functions
SELECT id, position('o' IN s), instr(s, 'o'), strpos(s, 'ü') FROM e
SELECT id, lcase(s), ucase(s), substring_grapheme(t, 1, 1), length_grapheme(t) FROM e
-- 075 Operators for text
SELECT id FROM e WHERE s ^@ 'Hello' OR s ~~ '%two%'
SELECT id FROM e WHERE s !~~ '%o%'
SELECT id FROM e WHERE s ~~* '%WORLD'
-- 076 GLOB
SELECT id FROM e WHERE s GLOB '*o*' ORDER BY id
SELECT 'abc' GLOB 'a[b-d]?', 'abc' GLOB '[!a]*'
-- 077 regexp_matches
SELECT id, regexp_matches(s, 'o.*o'), regexp_matches(s, '^[A-Z][a-z]+\b'), regexp_matches(s, '(two|World)$') FROM e
SELECT id, regexp_matches(s, 'HELLO', 'i'), regexp_matches(s, '\d+'), regexp_matches(s, 'ü|ß') FROM e
SELECT regexp_matches('aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa', '(a*)*b')
-- 078 regexp_full_match, ~ and SIMILAR TO
SELECT id, regexp_full_match(s, '[a-z,]+'), s ~ '[a-z,]+', s SIMILAR TO '.*e.*', s NOT SIMILAR TO 'one.*' FROM e
SELECT id FROM e WHERE s !~ '.*o.*'
-- 079 regexp_replace
SELECT id, regexp_replace(s, 'o', '0'), regexp_replace(s, '[aeiou]', '<\0>', 'g'), regexp_replace(s, '(\w+) (\w+)', '\2 \1') FROM e
-- 080 regexp_extract
SELECT id, regexp_extract(s, '[a-z]+'), regexp_extract(s, '(\w+),(\w+)', 2), regexp_extract(s, 'nothing') FROM e
-- 081 url_encode and url_decode
SELECT id, url_encode(s), url_decode(url_encode(s)) FROM e
-- 082 Parts of paths
SELECT parse_filename('a/b/c.csv'), parse_filename('a/b/c.csv', true), parse_dirname('a/b/c.csv'), parse_dirpath('a/b/c.csv')
-- 083 Text to look for from a constant or a column
SELECT id, contains(s, t), starts_with(s, t), ends_with(s, t), strpos(s, t), replace(s, t, '*') FROM e
SELECT id, left(s, n), right(s, id), substring(s, id, 2), repeat(t, id) FROM e WHERE n < 100
-- 084 strip_accents
SELECT id, strip_accents(s) FROM e
-- # Numbers
-- 085 Inverse and hyperbolic functions
SELECT id, asin(x / 1e11), acos(x / 1e11), atan(x), atan2(x, n), sinh(p / 10), cosh(p / 10), tanh(x) FROM e
SELECT cot(0.5), asinh(2), acosh(2), atanh(0.5)
-- 086 gamma, factorial, gcd and lcm
SELECT gamma(5.5), lgamma(5.5), factorial(10), 5!, gcd(42, 57), lcm(4, 6), gcd(-4, 6)
SELECT id, gcd(n, 15), lcm(n, 4) FROM e
-- 087 even, isnan, isinf and isfinite
SELECT id, even(x), isnan(x), isinf(x), isfinite(x) FROM e
-- 088 Operators for bits
SELECT id, n & 6, n | 8, xor(n, 3), ~n, n >> 1 FROM e
SELECT 1 << 10, bit_count(255), @(-5)
-- 089 Division of decimals and doubles
SELECT id, p // 2, x % 2, fmod(x, 2), fdiv(x, 2), p % 1.1, divide(n, 2) FROM e
-- 090 BOOLEAN to numbers and back
SELECT id, CAST(id > 3 AS INTEGER), CAST(n AS BOOLEAN), (id = 1)::DOUBLE FROM e
SELECT sum(CAST(ok AS INTEGER)), sum((a > 2)::INT) FROM t
-- 091 Numbers written with _ and in hex
SELECT 1_000_000, 0xFF, 0b101, 1_0.5
-- 092 Names for arithmetic
SELECT add(1, 2), subtract(5, 3), multiply(2, 4), least(1, 2), log(2, 8)
-- 093 A string compared with a number
SELECT id FROM e WHERE n = '5' OR p > '9.5'
SELECT id FROM e WHERE x BETWEEN '0' AND '3'
-- 094 Rounding with digits in all functions
SELECT id, round(x, 1), trunc(p), ceil(p), floor(-p), round(p, 1), round_even(x, 0) FROM e
-- # Dates and times
-- 095 make_date and make_timestamp
SELECT make_date(2024, 2, 29), make_timestamp(2024, 2, 29, 1, 2, 3.5)
SELECT id, make_date(2000 + id, 1 + id, id) FROM e
-- 096 More parts of dates
SELECT id, isoyear(ts), yearweek(ts), century(ts), millennium(ts), era(ts), julian(ts::DATE) FROM e
-- 097 epoch in other units
SELECT id, epoch(ts), epoch_ms(ts), epoch_us(ts), epoch_ns(ts) FROM e
SELECT epoch_ms(1700000000123), make_timestamp(1700000000123456)
-- 098 strptime
SELECT strptime('29.02.2024 13:05', '%d.%m.%Y %H:%M'), strptime('Mar 5 2021', '%b %d %Y'), try_strptime('x', '%Y')
SELECT id, strptime('0' || id || '/2024', '%m/%Y') FROM e
-- 099 strftime with times
SELECT id, strftime(ts, '%Y-%m-%d %H:%M:%S.%f'), strftime(ts, '%A %-d %B %y, %I:%M %p, day %j') FROM e
-- 100 date_add and date_sub
SELECT id, date_sub('month', DATE '2020-01-31', ts::DATE), date_sub('day', DATE '2020-01-31', ts::DATE), date_diff('week', DATE '2020-01-31', ts::DATE) FROM e
SELECT date_add(DATE '2024-01-31', INTERVAL 1 MONTH)
-- 101 time_bucket
SELECT id, time_bucket(INTERVAL 15 MINUTE, ts), time_bucket(INTERVAL 7 DAY, ts), time_bucket(INTERVAL 3 MONTH, ts) FROM e
-- 102 Intervals from numbers
SELECT id, ts + INTERVAL (n) MINUTE, ts - to_hours(id), DATE '2024-01-31' + to_months(id), ts + to_days(id) FROM e WHERE n < 100
SELECT DATE '2024-01-31' + INTERVAL (1) MONTH, INTERVAL 1 DAY + DATE '2024-01-31'
-- 103 A number plus a date
SELECT id, 5 + d, d + a FROM u
-- 104 The current time
SELECT current_date = today(), now() IS NOT NULL, year(current_date) > 2025, get_current_timestamp() IS NOT NULL
-- 105 Series of dates
SELECT * FROM generate_series(DATE '2024-01-30', DATE '2024-02-02', INTERVAL 1 DAY)
SELECT count(*) FROM range(TIMESTAMP '2024-01-01', TIMESTAMP '2024-01-02', INTERVAL 1 HOUR)
-- 106 Dates and text that are written another way
SELECT '2024-1-5'::DATE, '2024/01/05'::DATE, 'epoch'::DATE
-- # Aggregates
-- 107 count_if and more names
SELECT a, count_if(b > 2), countif(ok), count(), sum_no_overflow(a) FROM t GROUP BY a
SELECT bool_and(id > 0), bool_or(id > 5) FROM e
-- 108 any_value
SELECT id, any_value(s), arbitrary(a), first(b) FROM t GROUP BY id
-- 109 arg_min and arg_max
SELECT a, arg_max(id, b * 1000 + id), arg_min(s, id), max_by(id, id), min_by(d, id) FROM t GROUP BY a
SELECT arg_max(s, id) FROM t
-- 110 product and geomean
SELECT a, product(b), geomean(b + 10) FROM t WHERE id < 30 GROUP BY a
-- 111 Aggregates of bits
SELECT a, bit_and(b), bit_or(b), bit_xor(b) FROM t GROUP BY a
-- 112 Covariance and correlation
SELECT a, covar_pop(b, id), covar_samp(b, id), corr(b, id) FROM t GROUP BY a
-- 113 Regression
SELECT regr_count(b, id), regr_avgx(b, id), regr_avgy(b, id), regr_sxx(b, id), regr_syy(b, id), regr_sxy(b, id), regr_slope(b, id), regr_intercept(b, id), regr_r2(b, id) FROM t
-- 114 skewness, kurtosis, sem
SELECT a, skewness(b), kurtosis(b), sem(b) FROM t GROUP BY a
-- 115 median and quantiles
SELECT a, median(b), median(p), median(x) FROM t GROUP BY a
SELECT quantile_cont(b, 0.25), quantile_disc(b, 0.75), quantile_disc(p, 0.1), median(d) FROM t
SELECT a, percentile_cont(0.3) WITHIN GROUP (ORDER BY b) FROM t GROUP BY a
-- 116 mode
SELECT mode(a) FROM t WHERE a < 2
SELECT id, mode(s) FROM t GROUP BY id
-- 117 string_agg
SELECT a, string_agg(id, ',' ORDER BY id), string_agg(s, '|' ORDER BY id DESC) FROM t GROUP BY a
SELECT string_agg(s, '' ORDER BY s), group_concat(id ORDER BY id) FROM v JOIN u USING (s)
SELECT listagg(DISTINCT a, '-' ORDER BY a) FROM t
-- 118 ORDER BY and FILTER in all aggregates
SELECT a, sum(b ORDER BY id), median(b) FILTER (WHERE id > 100), string_agg(s, ',' ORDER BY id) FILTER (WHERE b > 2) FROM t GROUP BY a
-- 119 mad and entropy
SELECT a, mad(b), entropy(b) FROM t GROUP BY a
-- 120 New aggregates as window functions
SELECT id, count_if(b > 2) OVER (PARTITION BY a), any_value(a) OVER (PARTITION BY a), stddev(b) OVER (PARTITION BY a), var_pop(b) OVER (PARTITION BY a) FROM t
-- # SELECT
-- 121 FROM first
FROM v
FROM v SELECT a WHERE n > 1
FROM t SELECT a, count(*) GROUP BY a
-- 122 EXCLUDE
SELECT * EXCLUDE (s) FROM v
SELECT * EXCLUDE s FROM v
SELECT t.* EXCLUDE (a, b), v.n FROM t JOIN v USING (a)
-- 123 REPLACE and RENAME
SELECT * REPLACE (a + 1 AS a) FROM v
SELECT * RENAME (a AS k) FROM v
-- 124 COLUMNS
SELECT COLUMNS('a|n') FROM v
SELECT min(COLUMNS(*)), max(COLUMNS('^i')) FROM u
SELECT COLUMNS(* EXCLUDE (s)) + 1 FROM v
SELECT COLUMNS(lambda c: c LIKE '%n%') FROM v
-- 125 Commas at the end, and names before values
SELECT a, n, FROM v
SELECT k: a, m: n + 1 FROM v
-- 126 ORDER BY ALL
SELECT a, s FROM v ORDER BY ALL
SELECT a, s FROM v ORDER BY ALL DESC
-- 127 LIMIT with expressions and percent, and FETCH
SELECT id FROM t ORDER BY id LIMIT 2 + 3 OFFSET 1 + 1
SELECT id FROM t ORDER BY id LIMIT 10%
SELECT id FROM t ORDER BY id OFFSET 2 ROWS FETCH FIRST 3 ROWS ONLY
-- 128 DISTINCT ON
SELECT DISTINCT ON (a) a, id FROM t ORDER BY a, id
SELECT DISTINCT ON (a, ok) a, ok, b FROM t ORDER BY a, ok, id DESC LIMIT 5
-- 129 UNION BY NAME
SELECT a, n FROM v UNION ALL BY NAME SELECT q, a FROM u
SELECT 1 AS x, 2 AS y UNION BY NAME SELECT 2 AS y, 1 AS x
-- 130 INTERSECT ALL and EXCEPT ALL
SELECT a FROM t INTERSECT ALL SELECT a FROM u
SELECT a, s FROM t EXCEPT ALL SELECT a, s FROM u
-- 131 SEMI and ANTI JOIN
SELECT id FROM t SEMI JOIN u USING (a)
SELECT t.id FROM t ANTI JOIN u ON t.a = u.a AND u.q > 1
-- 132 POSITIONAL JOIN
SELECT count(*), count(l.x), count(r.y), sum(l.x * r.y) FROM (SELECT * FROM range(5) z(x)) l POSITIONAL JOIN (SELECT * FROM range(3) z(y)) r
-- 133 ASOF JOIN
SELECT t.id, v.n FROM t ASOF JOIN (SELECT a, max(n) AS n FROM v GROUP BY a) v ON t.a >= v.a
SELECT t.id, r.id FROM t ASOF LEFT JOIN (SELECT id, a FROM u WHERE id % 7 = 0) r ON t.a = r.a AND t.id >= r.id
-- 134 LATERAL
SELECT v.a, z.m FROM v, LATERAL (SELECT v.a + 1 AS m) z
SELECT v.a, z.m FROM v, LATERAL (SELECT max(id) AS m FROM t WHERE t.a = v.a) z
-- 135 ANY and ALL
SELECT id FROM t WHERE a = ANY (SELECT a FROM v)
SELECT id FROM t WHERE a > ALL (SELECT a FROM v WHERE a IS NOT NULL AND a < 3)
SELECT id FROM t WHERE a < ANY (SELECT a FROM v)
-- 136 Rows as values
SELECT id FROM t WHERE (a, s) IN (SELECT a, s FROM u)
SELECT id FROM t WHERE (a, b) IN ((1, 2), (2, 3))
SELECT id FROM t WHERE (a, b) = (1, 2)
-- 137 SUMMARIZE
SELECT column_name, column_type, min, max, count FROM (SUMMARIZE v)
-- 138 DESCRIBE a query
DESCRIBE SELECT a, s, n AS z, a::VARCHAR AS t, count(*) OVER () AS c FROM v
-- 139 PIVOT
PIVOT (SELECT a, ok, b FROM t WHERE a < 3 AND ok IS NOT NULL) ON ok USING sum(b) GROUP BY a ORDER BY a
PIVOT u ON a IN (1, 2) USING count(*) GROUP BY s
SELECT * FROM (SELECT a, b, id FROM t) PIVOT (max(id) FOR b IN (1, 2, 3) GROUP BY a)
-- 140 UNPIVOT
UNPIVOT (SELECT id, a, b::INTEGER AS b FROM t) ON a, b INTO NAME k VALUE z
SELECT * FROM (SELECT id, a, b::INTEGER AS b FROM t) UNPIVOT (z FOR k IN (a, b))
-- 141 USING SAMPLE and TABLESAMPLE
SELECT count(*) FROM (SELECT * FROM t USING SAMPLE 10)
SELECT count(*) BETWEEN 1 AND 299 FROM t TABLESAMPLE bernoulli(50%)
-- 142 IS UNKNOWN, ISNULL and BETWEEN SYMMETRIC
SELECT id, ok IS UNKNOWN, ok IS NOT UNKNOWN, a ISNULL, a NOTNULL, a NOT NULL FROM t
-- 143 WITH MATERIALIZED and nested WITH
WITH g AS MATERIALIZED (SELECT a FROM t), h AS NOT MATERIALIZED (SELECT a FROM u) SELECT count(*) FROM g JOIN h USING (a)
WITH g AS (WITH h AS (SELECT a FROM v) SELECT * FROM h) SELECT * FROM g
-- 144 VALUES and TABLE as queries
TABLE v
SELECT * FROM (VALUES (1, 'a'), (2, 'b')) x(i, j)
-- 145 GROUPING SETS with more
SELECT a, ok, count(*), GROUPING_ID(a, ok) FROM t GROUP BY CUBE (a, ok)
-- 146 Correlated values without an aggregate
SELECT id, (SELECT n FROM v WHERE v.n = t.id) FROM t
SELECT id, (SELECT q FROM u WHERE u.id = t.id LIMIT 1) FROM t
-- 147 Window functions with EXCLUDE and DISTINCT
SELECT id, sum(b) OVER (ORDER BY id ROWS BETWEEN 2 PRECEDING AND 2 FOLLOWING EXCLUDE CURRENT ROW) FROM t
SELECT id, count(DISTINCT b) OVER (PARTITION BY a) FROM t
-- 148 IGNORE NULLS
SELECT id, last_value(b IGNORE NULLS) OVER (ORDER BY id), lag(b, 1 IGNORE NULLS) OVER (ORDER BY id), first_value(a IGNORE NULLS) OVER (PARTITION BY b ORDER BY id) FROM t
-- # Tables
-- 149 Views
CREATE VIEW big AS SELECT id, a FROM t WHERE a > 2; SELECT * FROM big WHERE id < 100
CREATE VIEW one(k) AS SELECT a FROM v; CREATE OR REPLACE VIEW one(k) AS SELECT n FROM v; SELECT count(k) FROM one
CREATE VIEW x1 AS SELECT 1; DROP VIEW x1; DROP VIEW IF EXISTS x1; SELECT 5
-- 150 Temporary tables
CREATE TEMP TABLE k AS SELECT a FROM v; SELECT * FROM k
CREATE TEMPORARY TABLE k (i INTEGER); INSERT INTO k VALUES (1); SELECT * FROM k
-- 151 Macros
CREATE MACRO plus(a, b) AS a + b; SELECT id, plus(id, 10) FROM e
CREATE FUNCTION twice(x) AS x * 2; SELECT twice(n + 1) FROM v
CREATE MACRO lim(m) AS TABLE SELECT id FROM t WHERE id < m; SELECT * FROM lim(5)
-- 152 ALTER TABLE for columns
ALTER TABLE v ADD COLUMN z INTEGER; SELECT * FROM v
ALTER TABLE v ADD COLUMN z INTEGER DEFAULT 7; SELECT * FROM v
ALTER TABLE v DROP COLUMN s; SELECT * FROM v
ALTER TABLE v RENAME COLUMN a TO k; SELECT k FROM v
ALTER TABLE v RENAME TO vv; SELECT * FROM vv
-- 153 ALTER COLUMN
ALTER TABLE v ALTER n TYPE VARCHAR; SELECT n || 'x' FROM v
ALTER TABLE v ALTER COLUMN n SET DATA TYPE DECIMAL(15,1); SELECT n FROM v
ALTER TABLE e ALTER COLUMN id SET NOT NULL; ALTER TABLE e ALTER COLUMN id DROP NOT NULL; INSERT INTO e (id) VALUES (NULL); SELECT count(*) FROM e
-- 154 DEFAULT
CREATE TABLE k (i INTEGER, j INTEGER DEFAULT 4, s VARCHAR DEFAULT 'x'); INSERT INTO k (i) VALUES (1), (2); INSERT INTO k DEFAULT VALUES; SELECT * FROM k
CREATE TABLE k (i INTEGER DEFAULT 1, j INTEGER); INSERT INTO k VALUES (DEFAULT, 5); SELECT * FROM k
-- 155 INSERT by name
INSERT INTO v BY NAME SELECT 5 AS n, 'q' AS s; SELECT * FROM v WHERE n = 5
-- 156 DELETE with USING
DELETE FROM t USING v WHERE t.a = v.a AND v.n > 2; SELECT id FROM t
-- 157 UPDATE with FROM
UPDATE u SET q = g.m FROM (SELECT a, max(n % 100) AS m FROM v GROUP BY a) g WHERE u.a = g.a; SELECT * FROM u
-- 158 RETURNING
INSERT INTO v VALUES (1, 'r', 2) RETURNING a, s || '!' AS z
DELETE FROM v WHERE a = 1 RETURNING *
UPDATE v SET n = n + 1 WHERE a = 1 RETURNING n
-- 159 Transactions
BEGIN; DELETE FROM v; ROLLBACK; SELECT * FROM v
BEGIN TRANSACTION; INSERT INTO v VALUES (9, 'z', 9); COMMIT; SELECT * FROM v
BEGIN; CREATE TABLE k (i INTEGER); ROLLBACK; CREATE TABLE k (j INTEGER); SELECT * FROM k
-- 160 CHECK
CREATE TABLE k (i INTEGER CHECK (i > 0), j INTEGER, CHECK (j > i)); INSERT INTO k VALUES (1, 2), (NULL, 3); SELECT * FROM k
-- 161 PRIMARY KEY and UNIQUE
CREATE TABLE k (i INTEGER PRIMARY KEY, j INTEGER UNIQUE); INSERT INTO k VALUES (1, 2), (2, NULL), (3, NULL); SELECT * FROM k
CREATE TABLE k (i INTEGER, j INTEGER, PRIMARY KEY (i, j)); INSERT INTO k VALUES (1, 2), (1, 3); SELECT * FROM k
-- 162 ON CONFLICT
CREATE TABLE k (i INTEGER PRIMARY KEY, j INTEGER); INSERT INTO k VALUES (1, 2); INSERT OR IGNORE INTO k VALUES (1, 5), (2, 6); SELECT * FROM k
CREATE TABLE k (i INTEGER PRIMARY KEY, j INTEGER); INSERT INTO k VALUES (1, 2); INSERT INTO k VALUES (1, 5), (3, 4) ON CONFLICT DO NOTHING; SELECT * FROM k
CREATE TABLE k (i INTEGER PRIMARY KEY, j INTEGER); INSERT INTO k VALUES (1, 2); INSERT INTO k VALUES (1, 5), (3, 4) ON CONFLICT (i) DO UPDATE SET j = excluded.j + 1; SELECT * FROM k
CREATE TABLE k (i INTEGER PRIMARY KEY, j INTEGER); INSERT INTO k VALUES (1, 2); INSERT OR REPLACE INTO k VALUES (1, 5), (3, 4); SELECT * FROM k
-- 163 MERGE
MERGE INTO v USING (SELECT 1 AS a, 100 AS n) z ON v.a = z.a WHEN MATCHED THEN UPDATE SET n = z.n WHEN NOT MATCHED THEN INSERT VALUES (z.a, 'new', z.n); SELECT * FROM v
MERGE INTO v USING (SELECT 77 AS a) z ON v.a = z.a WHEN MATCHED THEN DELETE WHEN NOT MATCHED THEN INSERT (a) VALUES (z.a); SELECT * FROM v
-- 164 Sequences
CREATE SEQUENCE q1; SELECT nextval('q1'); SELECT nextval('q1')
CREATE SEQUENCE q2 START 10 INCREMENT BY 5; SELECT nextval('q2') FROM range(3); SELECT currval('q2')
-- 165 Variables
SET VARIABLE lim = 3; SELECT id FROM e WHERE id < getvariable('lim')
-- 166 Prepared statements
PREPARE q AS SELECT id FROM t WHERE a = $1 AND b > $2; EXECUTE q(1, 2)
PREPARE q AS SELECT ? + ?; EXECUTE q(3, 4); DEALLOCATE q; SELECT 1
-- 167 information_schema
SELECT table_name, table_type FROM information_schema.tables ORDER BY table_name
SELECT table_name, column_name, ordinal_position, is_nullable, data_type FROM information_schema.columns WHERE table_name = 'v'
-- 168 duckdb_tables() and PRAGMA
SELECT table_name, estimated_size, column_count FROM duckdb_tables() ORDER BY 1
SELECT name, type FROM pragma_table_info('v')
-- 169 CREATE TABLE from another with a list
CREATE TABLE k(x1, x2) AS SELECT a, n FROM v; SELECT x1, x2 FROM k
CREATE TABLE k AS FROM v; SELECT * FROM k
CREATE TABLE k AS SELECT * FROM v WITH NO DATA; SELECT count(*) FROM k
-- 170 Schemas
CREATE SCHEMA sales; CREATE TABLE sales.k (i INTEGER); INSERT INTO sales.k VALUES (3); SELECT i FROM sales.k
-- # Files
-- 171 Several files at once
COPY v TO '{dir}/m1.csv'; COPY v TO '{dir}/m2.csv'; SELECT count(*), sum(n) FROM read_csv(['{dir}/m1.csv', '{dir}/m2.csv'])
-- 172 Globs
COPY v TO '{dir}/g1.csv'; COPY u TO '{dir}/h1.csv'; COPY v TO '{dir}/g2.csv'; SELECT count(*), sum(n) FROM '{dir}/g*.csv'
-- 173 union_by_name and filename
COPY (SELECT 1 AS a, 2 AS b) TO '{dir}/n1.csv'; COPY (SELECT 3 AS b, 4 AS c) TO '{dir}/n2.csv'; SELECT * FROM read_csv('{dir}/n*.csv', union_by_name = true)
COPY (SELECT 1 AS a) TO '{dir}/f1.csv'; SELECT a, parse_filename(filename) FROM read_csv('{dir}/f1.csv', filename = true)
-- 174 Hive partitions
COPY (SELECT a, n FROM v WHERE a IS NOT NULL) TO '{dir}/hive' (FORMAT csv, PARTITION_BY (a)); SELECT a, count(*), sum(n) FROM read_csv('{dir}/hive/*/*.csv', hive_partitioning = true) GROUP BY a
-- 175 More options for read_csv
COPY v TO '{dir}/o.csv' (NULL 'nil'); SELECT * FROM read_csv('{dir}/o.csv', nullstr = 'nil')
COPY u TO '{dir}/o2.csv'; SELECT * FROM read_csv('{dir}/o2.csv', skip = 1, header = false)
COPY v TO '{dir}/o3.csv'; SELECT * FROM read_csv('{dir}/o3.csv', columns = {'a': 'INTEGER', 's': 'VARCHAR', 'n': 'BIGINT'})
COPY v TO '{dir}/o4.csv'; SELECT * FROM read_csv('{dir}/o4.csv', names = ['x', 'y', 'z'], header = true)
-- 176 Compressed CSV
COPY v TO '{dir}/z.csv.gz'; SELECT * FROM '{dir}/z.csv.gz'
-- 177 Writing Parquet
COPY t TO '{dir}/t.parquet'; SELECT * FROM '{dir}/t.parquet'
COPY e TO '{dir}/w.parquet' (FORMAT parquet, COMPRESSION zstd); SELECT * FROM '{dir}/w.parquet'
COPY (SELECT * FROM t WHERE false) TO '{dir}/e.parquet'; SELECT count(*) FROM '{dir}/e.parquet'
-- 178 parquet_schema and parquet_metadata
COPY v TO '{dir}/s.parquet'; SELECT name, type FROM parquet_schema('{dir}/s.parquet') WHERE name <> 'duckdb_schema' AND name <> 'schema'
-- 179 Several Parquet files
COPY v TO '{dir}/p1.parquet'; COPY v TO '{dir}/p2.parquet'; SELECT count(*), sum(n) FROM '{dir}/p*.parquet'
-- 180 Reading JSON
COPY v TO '{dir}/v.json'; SELECT * FROM '{dir}/v.json'
COPY t TO '{dir}/t.ndjson' (FORMAT json); SELECT id, a, b, s, ok FROM read_json('{dir}/t.ndjson')
-- 181 Writing JSON
COPY u TO '{dir}/u.json' (ARRAY true); SELECT id, a, s FROM read_json('{dir}/u.json')
-- 182 Functions for JSON
SELECT json_extract_string('{"a": {"b": [1, "x"]}}', '$.a.b[1]'), '{"a": 1}' ->> 'a', '{"a": {"b": 2}}' -> '$.a.b', json_valid('[1,'), json_type('{"a": 1}'), json_array_length('[1, 2, 3]')
-- 183 Skipping row groups by their statistics
COPY (SELECT * FROM range(1000000) r(i)) TO '{dir}/r.parquet'; SELECT count(*), sum(i) FROM '{dir}/r.parquet' WHERE i BETWEEN 500000 AND 500010
-- 184 Arrow files
=COPY v TO '{dir}/v.arrow'; SELECT count(*) AS n, sum(n) AS s FROM '{dir}/v.arrow'
n,s|9,28000000000
-- 185 EXPORT and IMPORT DATABASE
EXPORT DATABASE '{dir}/all'; DROP TABLE v; DROP TABLE u; DROP TABLE t; DROP TABLE e; DROP TABLE IF EXISTS m; DROP TABLE IF EXISTS w; IMPORT DATABASE '{dir}/all'; SELECT count(*), sum(n) FROM v
-- # Types
-- 186 FLOAT
SELECT CAST(0.1 AS FLOAT), CAST(x AS REAL) FROM e WHERE id < 4
CREATE TABLE k (f FLOAT); INSERT INTO k VALUES (0.1), (1.5); SELECT f, f + 1 FROM k
-- 187 HUGEINT for sums
SELECT sum(9223372036854775807 - i) FROM range(5) r(i)
SELECT sum(i * 1000000000000000) FROM range(9000) r(i)
-- 188 HUGEINT and wide decimals as columns
CREATE TABLE k (h HUGEINT, d DECIMAL(38,2)); INSERT INTO k VALUES (170141183460469231731687303715884105727, 12345678901234567890.12); SELECT * FROM k
-- 189 TIME
SELECT TIME '12:30:15', ts::TIME FROM e
-- 190 INTERVAL as a value
SELECT ts - TIMESTAMP '2024-01-01' FROM e
SELECT INTERVAL 5 DAY, age(TIMESTAMP '2024-03-01', TIMESTAMP '2023-01-15')
-- 191 TIMESTAMPTZ
SET TimeZone = 'Europe/Zurich'; SELECT TIMESTAMPTZ '2024-07-01 12:00:00+00', TIMESTAMP '2024-07-01 12:00:00' AT TIME ZONE 'UTC'
-- 192 BLOB
SELECT encode('ü'), octet_length(encode('ü')), from_hex('4142')
-- 193 UUID
SELECT 'a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11'::UUID
-- 194 ENUM
CREATE TYPE mood AS ENUM ('sad', 'ok', 'happy'); CREATE TABLE k (m mood); INSERT INTO k VALUES ('happy'), ('sad'); SELECT m FROM k ORDER BY m
-- 195 UTINYINT, USMALLINT, UINTEGER and UBIGINT
CREATE TABLE k (a UTINYINT, b USMALLINT, c UINTEGER); INSERT INTO k VALUES (255, 65535, 4294967295); SELECT * FROM k
-- 196 LIST
SELECT [1, 2, 3], list(a) FROM v
SELECT unnest([1, 2, 3])
-- 197 STRUCT and MAP
SELECT {'a': 1, 'b': 'x'}, ({'a': 1}).a
-- 198 Lists in functions
SELECT list_sum([1, 2]), len([1, 2]), list_contains([1, 2], 2), [1, 2, 3][2], string_split('a,b', ',')
-- # The command line
-- 199 SQL from standard input
$ echo 'SELECT 42 AS a' | {bin} -csv
a|42
-- 200 Formats for results
$ {bin} --format json -c "SELECT 1 AS a, 'x' AS b, NULL AS c"
[{"a":1,"b":"x","c":null}]
$ {bin} --format markdown -c "SELECT 1 AS a, 'x' AS b"
| a | b ||---|---|| 1 | x |
-- 201 A shell
$ printf 'SELECT 1 AS a;\n.quit\nSELECT 2;\n' | {bin} --format csv --shell
a|1
-- 202 Dot commands
$ printf 'CREATE TABLE k (i INTEGER);\n.tables\n.schema\n' | {bin} --shell
k|CREATE TABLE k (i INTEGER);
-- 203 Version and help
$ {bin} --version | cut -d' ' -f1
scaupdb
-- 204 EXPLAIN without ANALYZE
$ {bin} -c "CREATE TABLE k (i INTEGER); EXPLAIN SELECT sum(i) FROM k WHERE i > 1" | grep -c .
4
-- # Speed
-- 205 Parquet: read only the rows that a filter leaves. Exit: Q6 on Parquet below DuckDB. 0.70 to 0.76, met
-- 206 Parquet: decode in vectors. Exit: Q1 on Parquet below DuckDB. 0.91 to 0.97, met
-- 207 Database file: compressed texts. Exit: the file of TPC-H is smaller than DuckDB's. 245 of 282 MB, met
-- 208 Database file: skip segments by their ranges. Exit: Q6 on sorted data below DuckDB. 0.84 to 0.89, met
-- 209 WITH RECURSIVE and FULL JOIN. Exit: TPC-DS Q95 and Q97 below DuckDB. 0.56 and 0.79, met
-- 210 A gate. Exit: all suites on a quiet machine, and the results in the README. Open: on 2026-12-27 the correctness suites passed, but this Mac was not quiet
-- # Queries
-- 211 COLUMNS outside the SELECT list. met
SELECT * FROM (SELECT 1 AS a, 2 AS b) WHERE COLUMNS(*) > 0
SELECT * FROM (SELECT 1 AS a, 2 AS b) ORDER BY COLUMNS(*)
-- 212 DISTINCT ON with QUALIFY. met
SELECT DISTINCT ON (a) a, row_number() OVER (ORDER BY b) AS n FROM (SELECT 1 AS a, 2 AS b UNION ALL SELECT 1, 3) t QUALIFY n = 1
-- 213 REPEATABLE samples. met
SELECT count(*) FROM (SELECT * FROM range(40) t(x) TABLESAMPLE bernoulli(50%) REPEATABLE (2) EXCEPT SELECT * FROM range(40) t(x) TABLESAMPLE bernoulli(50%) REPEATABLE (2))
-- 214 A join on the right of an outer join. met
SELECT * FROM range(2) a(x) LEFT JOIN (range(2) b(y) JOIN range(2) c(z) ON y = z) ON x = y ORDER BY ALL
-- 215 ASOF JOIN of several tables. met
SELECT * FROM (SELECT 1 AS a) t ASOF JOIN (SELECT 1 AS a) u ON t.a >= u.a ASOF JOIN (SELECT 1 AS a) v ON t.a >= v.a
-- 216 POSITIONAL JOIN of several tables. met
SELECT * FROM range(2) a(x) POSITIONAL JOIN range(2) b(y) POSITIONAL JOIN range(2) c(z)
-- 217 LATERAL that gives more than one row. met
SELECT * FROM range(2) a(x), LATERAL (SELECT x + a.x AS y FROM range(2) r(x)) z ORDER BY ALL
-- 218 PIVOT ON several columns. met
PIVOT (SELECT 1 AS a, 'x' AS b, 3 AS v UNION ALL SELECT 1, 'y', 4) ON a, b USING sum(v)
-- 219 UNPIVOT of expressions. met
SELECT * FROM (SELECT 1 AS id, 2 AS a) UNPIVOT (z FOR k IN (a + 1))
-- 220 RIGHT or FULL JOIN after SEMI or ANTI JOIN. met
SELECT * FROM (SELECT 1 AS a) t SEMI JOIN (SELECT 1 AS a) u ON t.a = u.a FULL JOIN (SELECT 2 AS a) v ON true
-- 221 substring with a negative length. met
SELECT substring('abcd', 1, -1), substring('abcd', 2, -2)
-- 222 USING after a FULL JOIN on the same column. met
SELECT * FROM range(2) a(x) FULL JOIN range(2) b(x) USING (x) JOIN range(2) c(x) USING (x) ORDER BY ALL
-- 223 ASOF JOIN with USING. met
SELECT * FROM (SELECT 1 AS a, DATE '2024-01-01' AS d) t ASOF JOIN (SELECT 1 AS a, DATE '2024-01-01' AS d) u USING (a)
-- 224 * in LATERAL. met
SELECT * FROM range(2) a(x), LATERAL (SELECT * FROM (SELECT a.x AS y) q) z ORDER BY ALL
-- # Subqueries and windows
-- 225 A correlated subquery with GROUP BY
SELECT x, (SELECT max(y) FROM range(6) r(y) WHERE r.y < t.x + 3 GROUP BY (y % 2) ORDER BY 1 LIMIT 1) FROM range(3) t(x) ORDER BY x
-- 226 A correlated subquery with LIMIT above 1
SELECT x FROM range(3) t(x) WHERE x IN (SELECT y FROM range(5) r(y) WHERE y >= t.x ORDER BY y LIMIT 2) ORDER BY x
-- 227 (a, b) IN (SELECT ...) with NOT
SELECT x FROM range(3) t(x) WHERE (x, x) NOT IN (SELECT 1, 1) ORDER BY x
-- 228 (a, b) IN (SELECT ...) outside of WHERE
SELECT (x, x) IN (SELECT 1, 1) FROM range(3) t(x) ORDER BY x
-- 229 = ALL and <> ANY
SELECT 3 = ALL (SELECT 3 UNION ALL SELECT 3), 3 <> ANY (SELECT 1)
-- 230 Correlated NOT IN that can meet NULL
SELECT x FROM range(3) t(x) WHERE x NOT IN (SELECT CASE WHEN t.x = 1 THEN NULL ELSE 9 END) ORDER BY x
-- 231 A correlated subquery in the SELECT list of a query with groups
SELECT x, count(*), (SELECT max(y) FROM range(3) r(y) WHERE r.y = x) FROM range(3) t(x) GROUP BY x ORDER BY x
-- 232 RANGE with a distance over DOUBLE
SELECT x, count(*) OVER (ORDER BY x RANGE BETWEEN 1.5 PRECEDING AND CURRENT ROW) FROM (SELECT 1.0::DOUBLE AS x UNION ALL SELECT 2.0 UNION ALL SELECT 3.0) t ORDER BY x
-- 233 ORDER BY in the arguments of a window function
SELECT first_value(x ORDER BY x DESC) OVER () FROM range(3) t(x)
-- 234 EXCLUDE on more window functions
SELECT nth_value(x, 2) OVER (ORDER BY x ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING EXCLUDE CURRENT ROW) FROM range(3) t(x)
-- # Changing data
-- 235 RETURNING with ON CONFLICT DO UPDATE
CREATE TABLE k (i INTEGER PRIMARY KEY, j INTEGER); INSERT INTO k VALUES (1, 2); INSERT INTO k VALUES (1, 5) ON CONFLICT DO UPDATE SET j = excluded.j RETURNING *
-- 236 RETURNING with MERGE
CREATE TABLE mm (i INTEGER); MERGE INTO mm USING (SELECT 1 AS i) s ON mm.i = s.i WHEN NOT MATCHED THEN INSERT VALUES (s.i) RETURNING *
-- 237 Foreign keys
CREATE TABLE p (i INTEGER PRIMARY KEY); CREATE TABLE c (i INTEGER REFERENCES p(i)); INSERT INTO p VALUES (1); INSERT INTO c VALUES (1); SELECT * FROM c
-- 238 MERGE with USING for the columns
CREATE TABLE k (i INTEGER, j INTEGER); MERGE INTO k USING (SELECT 1 AS i, 2 AS j) s USING (i) WHEN NOT MATCHED THEN INSERT; SELECT * FROM k
-- 239 WHEN NOT MATCHED BY SOURCE
CREATE TABLE k (i INTEGER, j INTEGER); INSERT INTO k VALUES (1, 1), (2, 2); MERGE INTO k USING (SELECT 1 AS i, 9 AS j) s ON k.i = s.i WHEN MATCHED THEN UPDATE SET j = s.j WHEN NOT MATCHED BY SOURCE THEN DELETE; SELECT * FROM k ORDER BY i
-- 240 ATTACH inside of a transaction
BEGIN; ATTACH '{dir}/z.db' AS z; ROLLBACK; SELECT 1
BEGIN; ATTACH '{dir}/y.db' AS y; CREATE TABLE y.k AS SELECT 1 AS i; COMMIT; SELECT * FROM y.k
$ {bin} -c "BEGIN; ATTACH '{dir}/r.db' AS r; CREATE TABLE r.k (i INTEGER); USE r; ROLLBACK; CREATE TABLE k AS SELECT 2 AS i; SELECT i FROM memory.k" && {bin} --database {dir}/r.db -c "SHOW TABLES"
i|2|name
-- 241 ALTER of a table with CHECK
CREATE TABLE k (i INTEGER CHECK (i > 0), j INTEGER); ALTER TABLE k RENAME COLUMN j TO z; SELECT * FROM k
-- 242 MERGE with several clauses, of which one changes a key
CREATE TABLE k (i INTEGER PRIMARY KEY, j INTEGER); INSERT INTO k VALUES (1, 1); MERGE INTO k USING (SELECT 1 AS i, 2 AS j UNION ALL SELECT 3, 3) s ON k.i = s.i WHEN MATCHED THEN UPDATE SET i = s.i + 10, j = s.j WHEN NOT MATCHED THEN INSERT VALUES (s.i, s.j); SELECT * FROM k ORDER BY i
-- # Database files
-- 243 DEFAULT, CHECK, UNIQUE and PRIMARY KEY in a database file
ATTACH '{dir}/s.db' AS s; USE s; CREATE TABLE k (i INTEGER PRIMARY KEY, j INTEGER DEFAULT 4 CHECK (j > 0)); INSERT INTO k (i) VALUES (1); SELECT * FROM k
$ {bin} --database {dir}/r.db -c "CREATE TABLE k (i INTEGER PRIMARY KEY, j INTEGER DEFAULT 4 CHECK (j > 0), n INTEGER NOT NULL DEFAULT 0, UNIQUE (j, n)); INSERT INTO k (i) VALUES (1)"; for q in "INSERT INTO k VALUES (1, 5, 5)" "INSERT INTO k VALUES (2, 0, 0)" "INSERT INTO k VALUES (3, 3, NULL)" "INSERT INTO k VALUES (4, 4, 0)" "INSERT INTO k (i, n) VALUES (5, 6)"; do {bin} --database {dir}/r.db -c "$q" 2> {dir}/e || echo refused; done; {bin} --database {dir}/r.db -c "SELECT * FROM k ORDER BY i"
refused|refused|refused|refused|i,j,n|1,4,0|5,4,6
-- 244 Views in a database file
ATTACH '{dir}/s.db' AS s; USE s; CREATE TABLE k AS SELECT 1 AS i; CREATE VIEW v AS SELECT i + 1 AS n FROM k; SELECT * FROM v
$ {bin} --database {dir}/r.db -c "CREATE TABLE k AS SELECT 1 AS i; CREATE VIEW v(n) AS SELECT i + 1 FROM k" && {bin} --database {dir}/r.db -c "INSERT INTO k VALUES (5)" && {bin} -c "CREATE TABLE k AS SELECT 100 AS i; ATTACH '{dir}/r.db' AS other; SELECT n FROM other.v ORDER BY n" && {bin} --database {dir}/r.db -c "DROP VIEW v" && {bin} --database {dir}/r.db -c "SHOW TABLES"
n|2|6|name|k
-- 245 Macros and sequences in a database file
ATTACH '{dir}/s.db' AS s; USE s; CREATE MACRO plus(a, b) AS a + b; CREATE SEQUENCE q; SELECT plus(1, 2), nextval('q')
$ {bin} --database {dir}/r.db -c "CREATE MACRO plus(a, b := 5) AS a + b; CREATE MACRO few(n) AS TABLE SELECT * FROM range(n) t(i)" && {bin} --database {dir}/r.db -c "SELECT plus(1) AS x, plus(1, 2) AS y; SELECT count(*) AS n FROM few(3)"
x,y|6,3|n|3
$ {bin} --database {dir}/r.db -c "CREATE SEQUENCE q START 5 INCREMENT 2; SELECT nextval('q') AS n" && {bin} --database {dir}/r.db -c "CREATE TABLE k (i INTEGER DEFAULT nextval('q'), j INTEGER); INSERT INTO k (j) VALUES (1), (2)" && {bin} --database {dir}/r.db -c "BEGIN; SELECT nextval('q') AS n; ROLLBACK" && {bin} --database {dir}/r.db -c "SELECT currval('q') AS c, nextval('q') AS n; SELECT i FROM k ORDER BY i"
n|5|n|11|c,n|11,13|i|7|9
-- 246 Named types and schemas in a database file
ATTACH '{dir}/s.db' AS s; USE s; CREATE SCHEMA shop; CREATE TYPE mood AS ENUM ('sad', 'ok'); CREATE TABLE shop.k (m mood); INSERT INTO shop.k VALUES ('ok'); SELECT m FROM shop.k
$ {bin} --database {dir}/r.db -c "CREATE SCHEMA shop; CREATE TYPE mood AS ENUM ('sad', 'ok'); CREATE TYPE money AS DECIMAL(9,2); CREATE TABLE shop.k (m mood, p money); INSERT INTO shop.k VALUES ('ok', 1.5)" && {bin} --database {dir}/r.db -c "INSERT INTO shop.k VALUES ('sad', 2); CREATE TABLE shop.z (m mood); SELECT * FROM shop.k ORDER BY m; SELECT 'ok'::mood > 'sad' AS x" && {bin} -c "ATTACH '{dir}/r.db' AS o; SELECT max(m) AS m, 'sad'::o.mood AS y FROM o.shop.k"
m,p|sad,2.00|ok,1.50|x|false|m,y|ok,sad
-- # Types
-- 247 UBIGINT of 64 bits
SELECT 18446744073709551615::UBIGINT
CREATE TABLE k (a UBIGINT); INSERT INTO k VALUES (18446744073709551615); SELECT * FROM k
-- 248 TIME WITH TIME ZONE
SELECT '12:00:00+01'::TIMETZ
-- 249 %z, %Z and a zone name in text
SELECT strftime(TIMESTAMPTZ '2024-01-01 00:00:00+00', '%z')
SELECT TRY_CAST('2026-01-31 12:00:00 Asia/Tokyo' AS TIMESTAMPTZ) IS NOT NULL
-- 250 generate_series and time_bucket of times with a zone
SELECT generate_series(TIMESTAMPTZ '2024-01-01 00:00:00+00', TIMESTAMPTZ '2024-01-01 02:00:00+00', INTERVAL 1 HOUR)
SELECT time_bucket(INTERVAL 1 MONTH, TIMESTAMPTZ '2024-01-15 00:00:00+00')
SELECT count(*), min(x) = TIMESTAMPTZ '2024-03-30 23:00:00+00', max(x) = TIMESTAMPTZ '2024-04-01 22:00:00+00' FROM generate_series(TIMESTAMPTZ '2024-03-30 23:00:00+00', TIMESTAMPTZ '2024-04-01 22:00:00+00', INTERVAL 1 HOUR) t(x)
SELECT count(*) FROM range(TIMESTAMPTZ '2024-03-30 23:00:00+00', TIMESTAMPTZ '2024-03-31 23:00:00+00', INTERVAL 1 HOUR)
-- 251 Arrays of a fixed length
SELECT [1, 2, 3]::INTEGER[3]
-- # Lists
-- 252 Lambdas on lists
SELECT list_transform([1, 2, 3], lambda x: x + 1), list_filter([1, 2, 3], lambda x: x > 1)
-- 253 List comprehensions
SELECT [x + 1 FOR x IN [1, 2, 3]]
-- 254 unnest of structs, and unnest inside of unnest
SELECT unnest({'a': 1, 'b': 2})
SELECT unnest([[1, 2], [3]], recursive := true)
-- 255 unnest next to QUALIFY, WITH ORDINALITY, and a list from several tables
SELECT unnest([1, 2]) AS x, row_number() OVER () AS n QUALIFY n = 1
SELECT * FROM unnest([1, 2]) WITH ORDINALITY
-- 256 list_zip and a range of dates as a list
SELECT list_zip([1, 2], [3, 4])
SELECT [d FOR d IN generate_series(DATE '2024-01-01', DATE '2024-01-03', INTERVAL 1 DAY)]
-- # Files
-- 257 JSON objects and lists as STRUCT and LIST
COPY (SELECT 1 AS id, {'b': 2} AS obj, [1, 2] AS xs) TO '{dir}/n.json'; SELECT obj.b, xs[1] FROM read_json('{dir}/n.json')
-- 258 JSON types for times, UUID and wide integers
COPY (SELECT TIME '12:30:15' AS tm, 'a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11'::UUID AS u) TO '{dir}/n.json'; SELECT tm + INTERVAL 1 HOUR, u FROM read_json('{dir}/n.json')
-- 259 Nested columns of Parquet files
COPY (SELECT 1 AS id, [1, 2] AS xs, {'b': 2} AS obj) TO '{dir}/n.parquet'; SELECT xs, obj.b FROM '{dir}/n.parquet'
-- 260 Parquet UUID, DECIMAL above 18 digits, and integers above 63 bits
COPY (SELECT 'a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11'::UUID AS u, 12345678901234567890.12::DECIMAL(38,2) AS d, 18446744073709551615::UBIGINT AS n) TO '{dir}/n.parquet'; SELECT * FROM '{dir}/n.parquet'
-- 261 Parquet with Brotli
COPY (SELECT 1 AS a, 2 AS b) TO '{dir}/b.parquet' (FORMAT parquet, COMPRESSION brotli); SELECT * FROM '{dir}/b.parquet'
-- 262 Write INTERVAL, wide DECIMAL and HUGEINT to Parquet as themselves
COPY (SELECT INTERVAL 1 DAY AS i, 12345678901234567890.12::DECIMAL(38,2) AS d, 170141183460469231731687303715884105727::HUGEINT AS h) TO '{dir}/n.parquet'; SELECT * FROM '{dir}/n.parquet'
-- 263 Nested columns of Arrow files
=COPY (SELECT 1 AS id, [1, 2] AS xs) TO '{dir}/n.arrow'; SELECT xs FROM '{dir}/n.arrow'
xs|"[1, 2]"
-- 264 CSV quotes other than ", spaces around numbers, and 1e3 for integers
$ printf "a,s\n1,'x'\n" > {dir}/q.csv; {bin} -c "SELECT * FROM read_csv('{dir}/q.csv', quote = '''')"
a,s|1,x
-- 265 More options of read_json, and OVERWRITE for folders
COPY (SELECT 1 AS a, 2 AS n) TO '{dir}/p' (FORMAT csv, PARTITION_BY (a)); COPY (SELECT 1 AS a, 3 AS n) TO '{dir}/p' (FORMAT csv, PARTITION_BY (a), OVERWRITE true); SELECT n FROM '{dir}/p/*/*.csv'
-- # Speed and size
-- 266 TPC-DS Q37. Exit: Q37 below DuckDB
-- 267 TPC-DS Q4 and Q21. Exit: both clearly won
-- 268 Database file: one of 50 small commits. Exit: below DuckDB
-- 269 Queries whose columns do not fit in memory. Exit: a scan and a group of such a table finish, with the same result as when they fit
$ {bin} -c "ATTACH '{dir}/big.db' AS d; USE d; CREATE TABLE t AS SELECT range % 5 AS k, range AS n, 'x' || range AS x FROM range(400000)" && {bin} --database {dir}/big.db -c "SET memory_limit = '100KB'; SELECT count(*) AS c, sum(n) AS s FROM t WHERE x LIKE '%7'; SELECT k, count(*) AS c, avg(n) AS a FROM t GROUP BY k ORDER BY k LIMIT 2"
c,s|40000,8000080000|k,c,a|0,80000,199997.5|1,80000,199998.5
-- 270 A gate. Exit: all suites on a quiet machine, and the results in the README
-- # Correlated subqueries
-- 271 A correlated value with another comparison than =
SELECT x, (SELECT sum(y) FROM range(5) r(y) WHERE y > t.x) FROM range(3) t(x) ORDER BY x
SELECT id FROM e WHERE n > (SELECT avg(n) FROM e e2 WHERE e2.id <> e.id) ORDER BY id
SELECT (SELECT count(*) FROM e e2 WHERE e2.id < e.id AND e2.n > e.n) FROM e ORDER BY id
-- 272 A correlated value with ORDER BY, LIMIT and OFFSET
SELECT x, (SELECT y FROM range(5) r(y) WHERE y > t.x ORDER BY y DESC LIMIT 1 OFFSET 1) FROM range(3) t(x) ORDER BY x
-- 273 A correlated EXISTS with HAVING
SELECT x FROM range(5) t(x) WHERE EXISTS (SELECT count(*) FROM range(3) r(y) WHERE y = t.x HAVING count(*) > 0) ORDER BY x
-- 274 A name from outside, two queries deep
SELECT x, (SELECT count(*) FROM (SELECT y FROM range(5) r(y) WHERE y > t.x) q) FROM range(3) t(x) ORDER BY x
-- 275 ARRAY(SELECT ...)
SELECT ARRAY(SELECT y FROM range(3) r(y) ORDER BY y DESC)
SELECT x, ARRAY(SELECT y FROM range(3) r(y) WHERE y >= t.x ORDER BY y) FROM range(3) t(x) ORDER BY x
-- 276 A correlated subquery inside of an aggregate
SELECT sum((SELECT max(y) FROM range(3) r(y) WHERE y <= t.x)) FROM range(5) t(x)
-- 277 A correlated subquery in ORDER BY
SELECT x FROM range(5) t(x) ORDER BY (SELECT -t.x)
-- 278 A subquery that gives a list, a struct or a map
SELECT (SELECT {'a': x} FROM range(1) t(x))
SELECT (SELECT [x, 2] FROM range(1) t(x)), (SELECT MAP {x: 'b'} FROM range(1) t(x))
-- 279 LEFT JOIN LATERAL
SELECT * FROM range(3) t(x) LEFT JOIN LATERAL (SELECT t.x + 1 AS b WHERE t.x > 1) u ON true ORDER BY x
-- 280 LATERAL with an aggregate
SELECT * FROM range(3) t(x), LATERAL (SELECT max(y) AS m FROM range(5) r(y) WHERE y < t.x) u ORDER BY x
-- 281 range and unnest that read the table before them
SELECT * FROM range(4) t(x), range(t.x) r(y) ORDER BY ALL
SELECT * FROM (VALUES (1, [1, 2]), (2, [3])) t(x, l), unnest(t.l) u(y) ORDER BY ALL
-- # SELECT
-- 282 LIMIT and OFFSET that are computed
SELECT * FROM range(5) t(x) ORDER BY x LIMIT (SELECT 2) OFFSET 1 + 1
-- 283 A sample of a number of rows
SELECT count(*) FROM range(100) USING SAMPLE reservoir(10 ROWS)
SELECT count(*) FROM (SELECT * FROM range(5) USING SAMPLE 10 ROWS)
-- 284 repeat and glob in FROM
SELECT * FROM repeat(1, 3)
SELECT * FROM glob('/nonexistent/*')
-- 285 WITH ORDINALITY of generate_series
SELECT * FROM generate_series(5, 7) WITH ORDINALITY
-- 286 The fields of a struct with .*
SELECT s.* FROM (SELECT {'a': 1, 'b': 2} AS s)
-- 287 Functions behind a point
SELECT 'a'.upper(), [3, 1].list_sort(), 'abc'.substring(1, 2).upper()
-- 288 IS UNKNOWN, and IS TRUE of a comparison
SELECT NULL IS NOT UNKNOWN, NULL IS UNKNOWN, 1 = 1 IS TRUE, NULL IS NOT TRUE, NULL IS FALSE
-- 289 Rows in the order of their values
SELECT (1, 2) < (1, 3), (1, 2) >= (1, 3), (2, 1) > (1, 5)
-- 290 COLLATE NOCASE
SELECT 'a' COLLATE NOCASE = 'A'
SELECT x FROM (VALUES ('b'), ('A'), ('a')) t(x) ORDER BY x COLLATE NOCASE, x
-- 291 TRY
SELECT TRY(CAST('a' AS INTEGER)), TRY(CAST('5' AS INTEGER))
-- 292 query and query_table
SELECT * FROM query('SELECT 1 AS a')
CREATE TABLE k AS SELECT 5 AS i; SELECT * FROM query_table('k')
-- 293 USING KEY of a recursive query
WITH RECURSIVE t(n) USING KEY (n) AS (SELECT 1 UNION SELECT n + 1 FROM t WHERE n < 3) SELECT * FROM t ORDER BY n
-- # Window functions
-- 294 A window that builds on a named one
SELECT x, sum(x) OVER w, avg(x) OVER (w ROWS 1 PRECEDING) FROM range(4) t(x) WINDOW w AS (ORDER BY x) ORDER BY x
-- 295 lag and lead by a distance of each row
SELECT x, lag(x, (x % 3)::INTEGER) OVER (ORDER BY x) FROM range(6) t(x) ORDER BY x
-- 296 Frames whose size is another one for each row
SELECT x, sum(x) OVER (ORDER BY x ROWS BETWEEN x PRECEDING AND CURRENT ROW) FROM range(4) t(x) ORDER BY x
-- 297 RANGE by months
SELECT d, count(*) OVER (ORDER BY d RANGE BETWEEN INTERVAL 1 MONTH PRECEDING AND CURRENT ROW) FROM (VALUES (DATE '2024-01-31'), (DATE '2024-02-29'), (DATE '2024-03-30')) t(d) ORDER BY d
-- 298 ORDER BY in the arguments of row_number, rank and lag
SELECT x, row_number(ORDER BY x DESC) OVER (), rank(ORDER BY x DESC) OVER (), lag(x ORDER BY x DESC) OVER () FROM range(3) t(x) ORDER BY x
-- # Lists and maps
-- 299 list_reduce
SELECT list_reduce([1, 2, 3], lambda a, b: a + b), list_reduce([1, 2, 3], lambda a, b: a * b, 10)
-- 300 Lambdas with the position of the element
SELECT list_transform([1, 2, 3], lambda x, i: x * i), list_filter([5, 6, 7], lambda x, i: i > 1)
-- 301 Lambdas inside of lambdas, and columns in them
SELECT list_transform([[1, 2], [3]], lambda l: list_transform(l, lambda x: x + y)) FROM (SELECT 10 AS y)
SELECT x, list_filter([1, 2, 3], lambda e: e > x) FROM range(3) t(x) ORDER BY x
-- 302 List comprehensions with IF
SELECT [x * 2 FOR x IN [1, 2, 3, 4] IF x % 2 = 0]
-- 303 Distances between lists
SELECT list_distance([1.0, 2.0], [2.0, 4.0]), list_inner_product([1.0, 2.0], [2.0, 3.0]), list_cosine_similarity([1.0, 0.0], [1.0, 0.0]), list_cosine_distance([1.0, 0.0], [0.0, 1.0]), list_negative_inner_product([1.0], [2.0])
-- 304 list_resize
SELECT list_resize([1, 2, 3], 5, 0), list_resize([1, 2, 3], 2), list_resize([1], 3)
-- 305 list_where and list_select
SELECT list_where([1, 2, 3], [true, false, true]), list_select([10, 20, 30], [3, 1])
-- 306 list_grade_up
SELECT list_grade_up([30, 10, 20]), list_grade_up([30, 10, 20], 'DESC')
-- 307 && , @> and <@
SELECT [1, 2] && [2, 3], [1, 2, 3] @> [2], [2] <@ [1, 2]
-- 308 list_intersect
SELECT list_sort(list_intersect([1, 2, 3], [2, 3, 4]))
-- 309 More aggregates of a list
SELECT list_any_value([NULL, 2]), list_median([1, 2, 3]), list_mode([1, 1, 2]), list_stddev_samp([1, 2, 3]), list_var_pop([1, 2, 3]), list_bool_and([true, false]), list_bool_or([true, false]), list_bit_or([1, 2])
-- 310 array_push_front, array_pop_back and array_pop_front
SELECT array_push_front([1, 2], 0), array_push_back([1, 2], 3), array_pop_back([1, 2]), array_pop_front([1, 2])
-- 311 repeat of a list
SELECT repeat([1, 2], 2)
-- 312 generate_subscripts
SELECT generate_subscripts([4, 5, 6], 1)
-- 313 map_from_entries and map_concat
SELECT map_from_entries([{'k': 1, 'v': 'a'}]), map_concat(MAP {1: 'a'}, MAP {2: 'b', 1: 'c'})
-- 314 element_at and map_extract give a list
SELECT element_at(MAP {1: 'a'}, 1), map_extract(MAP {1: 'a'}, 2), (MAP {1: 'a'})[1]
-- 315 struct_insert, struct_update, and names for arguments
SELECT struct_insert({'a': 1}, b := 2), struct_pack(a := 1, b := 2), struct_update({'a': 1}, a := 5)
-- 316 struct_concat and struct_keys
SELECT struct_concat({'a': 1}, {'b': 2}), struct_keys({'a': 1, 'b': 2})
-- 317 len of a text beside a list
SELECT len([1, 2]), len('abc'), list_value(1, 2)
-- # Functions of text
-- 318 format
SELECT format('{} {}', 1, 'a'), format('{:.2f}', 1.234::DOUBLE), format('{:05d}', 42), format('{1} {0}', 'a', 'b'), format('{:>5}|{:<5}|{:^5}', 'a', 'b', 'c')
-- 319 printf
SELECT printf('%d %s %.2f', 1, 'a', 1.5::DOUBLE), printf('%05d', 3), printf('%x %5s|%-5s|%%', 255, 'a', 'b')
-- 320 bar
SELECT bar(5, 0, 10, 10), bar(3, 0, 10), bar(20, 0, 10, 4)
-- 321 from_binary, and unbin
SELECT from_binary('0101'), unbin('0110')
-- 322 format_bytes
SELECT format_bytes(1024), format_bytes(16384), formatReadableSize(1000), formatReadableDecimalSize(1000000), format_bytes(5)
-- 323 nfc_normalize and the like
SELECT nfc_normalize('abc'), left_grapheme('abc', 2), right_grapheme('abc', 2), length_grapheme('abc')
-- 324 parse_path
SELECT parse_path('/a/b.txt'), parse_path('a/b/c')
-- 325 regexp_extract with names
SELECT regexp_extract('abc123', '([a-z]+)([0-9]+)', ['x', 'y'])
-- 326 overlay
SELECT overlay('abcdef' PLACING 'XX' FROM 2 FOR 3), overlay('abcdef' PLACING 'XX' FROM 2)
-- # Functions of numbers, and facts
-- 327 trunc to some digits
SELECT trunc(1.987, 2), trunc(-1.9), trunc(2.567::DOUBLE, 1), trunc(1234, -2)
-- 328 typeof
SELECT typeof(1), typeof('a'), typeof([1]), typeof({'a': 1}), typeof(1.5), typeof(x), typeof(DATE '2024-01-01') FROM (SELECT 1::TINYINT AS x)
-- 329 alias, constant_or_null and error
SELECT constant_or_null(1, NULL), constant_or_null(1, 2), constant_or_null('a', 1, NULL)
-- 330 current_schema and current_database
SELECT current_schema(), current_database(), version() IS NOT NULL
-- 331 Versions of UUID
SELECT uuidv4() IS NOT NULL, uuidv7() IS NOT NULL, uuid_extract_version(uuidv7()), uuid_extract_version(uuidv4())
-- 332 hash
SELECT hash(1) = hash(1), hash('a') = hash('b'), hash(1, 2) = hash(1, 2), hash(NULL) IS NOT NULL
-- 333 Functions of ENUM
CREATE TYPE mo AS ENUM ('a', 'b', 'c'); SELECT enum_range(NULL::mo), enum_first(NULL::mo), enum_last(NULL::mo), enum_code('b'::mo), enum_range_boundary('b'::mo, NULL)
-- # Functions of time
-- 334 Several parts of a date at once
SELECT date_part(['year', 'month'], DATE '2024-02-03')
-- 335 date_trunc to ISO years
SELECT date_trunc('isoyear', DATE '2024-05-06'), date_trunc('century', DATE '2024-05-06'), date_trunc('millennium', DATE '2024-05-06')
-- 336 to_timestamp
SELECT to_timestamp(0), to_timestamp(1.5)
-- 337 All letters of strftime
SELECT strftime(TIMESTAMP '2024-05-06 13:04:05.123456', '%a %A %b %B %d %-d %j %-j %U %W %y %-y %Y %m %-m %u %w %x %c %X %H %-H %I %-I %p %M %-M %S %-S %f %g %n %G %V')
-- 338 strptime with several formats
SELECT strptime('06/05/2024 13:01', ['%Y-%m-%d', '%d/%m/%Y %H:%M']), try_strptime('x', ['%Y', '%m'])
-- 339 Parts of a second in to_seconds
SELECT to_seconds(1.5), to_milliseconds(1), to_quarters(1), to_decades(1), to_centuries(1), to_millennia(1)
-- 340 INTERVAL with a fraction
SELECT INTERVAL 1.5 HOURS, INTERVAL '1.5' DAYS
-- 341 time_bucket with an offset or an origin
SELECT time_bucket(INTERVAL 5 DAY, DATE '2024-05-06', INTERVAL 1 DAY), time_bucket(INTERVAL 1 HOUR, TIMESTAMP '2024-05-06 10:30:00', TIMESTAMP '2024-01-01 00:15:00')
-- 342 infinity
SELECT 'infinity'::DATE, '-infinity'::TIMESTAMP, isfinite(DATE '2024-01-01'), isfinite('infinity'::DATE), isinf('-infinity'::DATE)
-- 343 TIMESTAMP_S, TIMESTAMP_MS and TIMESTAMP_NS
SELECT TIMESTAMP_S '2024-01-01 00:00:01', TIMESTAMP_MS '2024-01-01 00:00:01.123', TIMESTAMP_NS '2024-01-01 00:00:01.123456789'
-- # Types
-- 344 UHUGEINT
SELECT 340282366920938463463374607431768211455::UHUGEINT
-- 345 BIGNUM
SELECT 123456789012345678901234567890::BIGNUM
-- 346 BIT
SELECT '101'::BIT, bit_count('101'::BIT), '101'::BIT & '110'::BIT, bitstring('101', 5), get_bit('101'::BIT, 0), set_bit('101'::BIT, 1, 1)
-- 347 UNION
SELECT union_value(k := 1), union_tag(union_value(k := 1)), union_extract(union_value(k := 1), 'k')
SELECT 1::UNION(num INTEGER, str VARCHAR), 'a'::UNION(num INTEGER, str VARCHAR)
-- 348 JSON as a type, with -> and ->>
SELECT '{"a":1}'::JSON, json_extract('{"a":{"b":2}}', '$.a.b'), '{"a":1}'::JSON->'a', '{"a":"x"}'::JSON->>'a'
-- 349 Functions of arrays
SELECT array_value(1, 2, 3), array_distance([1.0, 2.0]::FLOAT[2], [1.0, 3.0]::FLOAT[2]), array_inner_product([1.0, 2.0]::FLOAT[2], [1.0, 3.0]::FLOAT[2]), array_cross_product([1.0, 0, 0]::FLOAT[3], [0.0, 1, 0]::FLOAT[3])
-- # JSON
-- 350 to_json
SELECT to_json({'a': 1, 'b': [1, 2]}), to_json('x'), row_to_json({'a': 1}), array_to_json([1, 2])
-- 351 json_object and json_array
SELECT json_object('a', 1, 'b', 'x'), json_array(1, 'a', NULL), json_quote('a')
-- 352 json_keys, json_structure and json_exists
SELECT json_keys('{"a":1,"b":2}'), json_structure('{"a":1,"b":[1]}'), json_exists('{"a":1}', '$.a'), json_exists('{"a":1}', '$.b')
-- 353 json_contains and json_merge_patch
SELECT json_contains('[1,2]', '1'), json_contains('{"a":{"b":1}}', '{"b":1}'), json_merge_patch('{"a":1}', '{"b":2}')
-- 354 json_group_array and json_group_object
SELECT json_group_array(x), json_group_object(x::VARCHAR, x) FROM range(3) t(x)
-- 355 Several paths at once
SELECT json_extract('{"a":[1,2]}', ['$.a[0]', '$.a[1]']), json_extract_string('{"a":["x"]}', ['$.a[0]'])
-- 356 from_json
SELECT from_json('{"a":1,"b":["x"]}', '{"a":"INTEGER","b":["VARCHAR"]}'), json_transform('{"a":1}', '{"a":"INTEGER"}')
-- 357 json_each
SELECT key, value FROM json_each('{"a":1,"b":2}')
-- 358 json_tree
SELECT key, fullkey, type FROM json_tree('{"a":[1,2]}')
-- # Aggregates
-- 359 The n best values
SELECT max(x, 2), min(x, 2), arg_max(x, -x, 2), arg_min(x, -x, 2) FROM range(5) t(x)
-- 360 Approximate aggregates
SELECT approx_count_distinct(x) > 0, approx_quantile(x, 0.5) BETWEEN 1 AND 3 FROM range(5) t(x)
-- 361 Several quantiles, and WITHIN GROUP
SELECT median(h), quantile_cont(h, 0.33), typeof(median(h)), median(d), quantile_cont(d, 0.33), quantile_cont(-d, [0.33, 0.5]) FROM (VALUES (1::HUGEINT, 1.11::DECIMAL(20,2)), (2, 2.22), (4, 3.33)) t(h, d)
SELECT median(i), median(n)::VARCHAR FROM (VALUES (INTERVAL 1 DAY, TIMESTAMP_NS '2024-01-01 00:00:00.1'), (INTERVAL 2 DAY, TIMESTAMP_NS '2024-01-01 00:00:00.2')) t(i, n)
SELECT quantile_cont(x, [0.25, 0.5]), quantile_disc(x, [0.25, 0.5]), percentile_cont(0.5) WITHIN GROUP (ORDER BY x) FROM range(5) t(x)
-- 362 histogram
SELECT histogram(x % 2) FROM range(5) t(x)
-- 363 weighted_avg
SELECT weighted_avg(x, x), wavg(x, 1) FROM range(3) t(x)
-- # Changing data
-- 364 WITH before INSERT, UPDATE and DELETE
CREATE TABLE k (x INTEGER); WITH d AS (SELECT 5 AS x) INSERT INTO k SELECT * FROM d; SELECT * FROM k
CREATE TABLE k AS SELECT 1 AS x UNION ALL SELECT 2; WITH d AS (SELECT 2 AS y) DELETE FROM k WHERE x IN (SELECT y FROM d); SELECT * FROM k
-- 365 Generated columns
CREATE TABLE k (x INTEGER, y INTEGER GENERATED ALWAYS AS (x + 1)); INSERT INTO k (x) VALUES (1); INSERT INTO k VALUES (5); UPDATE k SET x = 7 WHERE x = 5; SELECT * FROM k ORDER BY x
-- 366 CREATE INDEX
CREATE TABLE k (x INTEGER); CREATE INDEX i ON k (x); INSERT INTO k VALUES (1); DROP INDEX i; SELECT * FROM k
CREATE TABLE k (x INTEGER); CREATE UNIQUE INDEX i ON k (x); INSERT INTO k VALUES (1); INSERT OR IGNORE INTO k VALUES (1); SELECT * FROM k
-- 367 UPDATE SET of several columns at once
CREATE TABLE k (x INTEGER, y INTEGER); INSERT INTO k VALUES (1, 2); UPDATE k SET (x, y) = (3, 4); SELECT * FROM k
-- 368 ALTER TABLE ADD PRIMARY KEY
CREATE TABLE k (i INTEGER); ALTER TABLE k ADD PRIMARY KEY (i); INSERT INTO k VALUES (1); INSERT OR REPLACE INTO k VALUES (1); SELECT * FROM k
-- # Definitions
-- 369 Macros with several numbers of arguments
CREATE MACRO f(a) AS a + 1, (a, b) AS a + b; SELECT f(1), f(1, 2)
-- 370 MINVALUE, MAXVALUE and CYCLE of a sequence
CREATE SEQUENCE q MINVALUE 1 MAXVALUE 2 CYCLE; SELECT nextval('q'); SELECT nextval('q'); SELECT nextval('q')
-- 371 USE of a schema, and temp
CREATE SCHEMA s1; USE s1; CREATE TABLE k AS SELECT 1 AS x; SELECT * FROM s1.k
CREATE TEMP TABLE k (x INTEGER); INSERT INTO k VALUES (1); SELECT * FROM temp.k
-- 372 COMMENT ON, CHECKPOINT, VACUUM, ANALYZE and CALL
CREATE TABLE k (x INTEGER); COMMENT ON TABLE k IS 'hi'; CHECKPOINT; VACUUM; ANALYZE; SELECT comment FROM duckdb_tables() WHERE table_name = 'k'
CALL range(3)
-- 373 duckdb_columns, duckdb_types, duckdb_functions and duckdb_settings
CREATE TABLE k (x INTEGER, y VARCHAR); SELECT column_name, data_type, is_nullable FROM duckdb_columns() WHERE table_name = 'k' ORDER BY column_index
SELECT count(*) > 10 FROM duckdb_functions()
-- # Files
-- 374 Facts about files: read_blob, sniff_csv, file_row_number and KV_METADATA
SELECT size, content FROM read_blob('{dir}/*.none')
COPY (SELECT x FROM range(5) t(x)) TO '{dir}/a.parquet'; SELECT x, file_row_number FROM read_parquet('{dir}/a.parquet', file_row_number = true) ORDER BY x
COPY (SELECT 'a,b' AS a, NULL AS b) TO '{dir}/a.csv' (FORCE_QUOTE (a), NULLSTR 'nil'); SELECT content FROM read_text('{dir}/a.csv')
