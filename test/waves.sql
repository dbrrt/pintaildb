-- The waves from 061 to 270. Each SQL wave has the statements that must give the same as in DuckDB.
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
-- 241 ALTER of a table with CHECK
CREATE TABLE k (i INTEGER CHECK (i > 0), j INTEGER); ALTER TABLE k RENAME COLUMN j TO z; SELECT * FROM k
-- 242 MERGE with several clauses, of which one changes a key
CREATE TABLE k (i INTEGER PRIMARY KEY, j INTEGER); INSERT INTO k VALUES (1, 1); MERGE INTO k USING (SELECT 1 AS i, 2 AS j UNION ALL SELECT 3, 3) s ON k.i = s.i WHEN MATCHED THEN UPDATE SET i = s.i + 10, j = s.j WHEN NOT MATCHED THEN INSERT VALUES (s.i, s.j); SELECT * FROM k ORDER BY i
-- # Database files
-- 243 DEFAULT, CHECK, UNIQUE and PRIMARY KEY in a database file
ATTACH '{dir}/s.db' AS s; USE s; CREATE TABLE k (i INTEGER PRIMARY KEY, j INTEGER DEFAULT 4 CHECK (j > 0)); INSERT INTO k (i) VALUES (1); SELECT * FROM k
-- 244 Views in a database file
ATTACH '{dir}/s.db' AS s; USE s; CREATE TABLE k AS SELECT 1 AS i; CREATE VIEW v AS SELECT i + 1 AS n FROM k; SELECT * FROM v
-- 245 Macros and sequences in a database file
ATTACH '{dir}/s.db' AS s; USE s; CREATE MACRO plus(a, b) AS a + b; CREATE SEQUENCE q; SELECT plus(1, 2), nextval('q')
-- 246 Named types and schemas in a database file
ATTACH '{dir}/s.db' AS s; USE s; CREATE SCHEMA shop; CREATE TYPE mood AS ENUM ('sad', 'ok'); CREATE TABLE shop.k (m mood); INSERT INTO shop.k VALUES ('ok'); SELECT m FROM shop.k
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
xs|[1, 2]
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
-- 270 A gate. Exit: all suites on a quiet machine, and the results in the README
