# /// script
# requires-python = ">=3.10"
# dependencies = ["duckdb==2.0.1"]
# ///
"""Runs small queries on tables full of NULL in pintaildb and in DuckDB, and compares the results.

    uv run test/compare.py [--random 400] [--seed 1] [--binary zig-out/bin/pintaildb]

A query that pintaildb refuses is counted, but is not an error. A crash or another result is.
"""
import argparse, collections, concurrent.futures, csv, datetime, io, math, pathlib, random, subprocess, sys, tempfile, threading
import duckdb

ROOT = pathlib.Path(__file__).resolve().parent.parent
SCHEMA = {
    "t": [("id", "BIGINT"), ("a", "INTEGER"), ("b", "BIGINT"), ("p", "DECIMAL(9,2)"), ("d", "DATE"), ("s", "VARCHAR"), ("x", "DOUBLE"), ("ok", "BOOLEAN")],
    "u": [("id", "BIGINT"), ("a", "INTEGER"), ("q", "DECIMAL(9,3)"), ("d", "DATE"), ("s", "VARCHAR")],
    "v": [("a", "INTEGER"), ("s", "VARCHAR"), ("n", "BIGINT")],
}
MOST_ROWS = 50_000
ROWS = {"t": 300, "u": 60, "v": 9}
WORDS = ["", "a", "ab", "abc", "b", "ba", "Zürich", "é", "a,b", 'say "hi"', "x\ny", "%", "a_c"]
FIXED = """
SELECT * FROM v
SELECT count(*), count(a), count(DISTINCT a), sum(a), avg(a), min(a), max(a) FROM t
SELECT a, count(*) FROM t GROUP BY a
SELECT a, s, count(*), sum(p), min(s), max(d) FROM t GROUP BY a, s
SELECT s, count(DISTINCT a), sum(DISTINCT a) FROM t GROUP BY s
SELECT DISTINCT a FROM t
SELECT DISTINCT a, s FROM t ORDER BY a DESC, s NULLS FIRST
SELECT id, a FROM t ORDER BY a, id LIMIT 7 OFFSET 5
SELECT id, x FROM t ORDER BY x DESC NULLS LAST, id
SELECT a FROM t WHERE a = NULL
SELECT id FROM t WHERE NOT (a > 2 AND b < 3)
SELECT id FROM t WHERE (a > 2) IS NULL
SELECT id FROM t WHERE a IN (1, 2, NULL)
SELECT id FROM t WHERE a NOT IN (1, 2, NULL)
SELECT id FROM t WHERE a NOT IN (1, 2)
SELECT id FROM t WHERE s LIKE 'a%'
SELECT id FROM t WHERE s NOT LIKE '%b%'
SELECT id FROM t WHERE s LIKE '_'
SELECT id FROM t WHERE s LIKE '%_c'
SELECT id FROM t WHERE s < 'ab'
SELECT id FROM t WHERE 'ab' >= s
SELECT id, coalesce(a, b, 0) FROM t
SELECT id, coalesce(s, 'none') FROM t
SELECT id, CASE WHEN a > 2 THEN 'big' WHEN a IS NULL THEN 'unknown' END FROM t
SELECT id, CASE a WHEN 1 THEN p WHEN 2 THEN 0 ELSE NULL END FROM t
SELECT id, a + b, a - p, p * p, a / b, -a, x * a FROM t
SELECT id, year(d), month(d), extract(day FROM d) FROM t
SELECT id, substring(s, 1, 1), substring(s FROM 2 FOR 2) FROM t
SELECT t.id, u.id FROM t JOIN u ON t.a = u.a
SELECT t.id, u.id FROM t JOIN u ON t.a = u.a AND t.s = u.s
SELECT t.id, u.id FROM t LEFT JOIN u ON t.a = u.a AND u.q > 2
SELECT t.id, u.id FROM t LEFT JOIN u ON t.a = u.a AND t.b > 2
SELECT t.id, u.id FROM t LEFT JOIN u ON t.s = u.s WHERE u.id IS NULL
SELECT t.id, u.id, v.n FROM t LEFT JOIN u ON t.a = u.a LEFT JOIN v ON u.s = v.s
SELECT t.a, count(u.id) FROM t LEFT JOIN u ON t.id = u.id GROUP BY t.a
SELECT v.a, v.n, count(t.id), count(*), sum(t.b), min(t.d), max(t.p), count(t.b) FROM v LEFT JOIN t ON v.a = t.a GROUP BY v.a, v.n
SELECT v.n, count(t.id), count(*), sum(t.b + 1) FROM v LEFT JOIN t ON v.a = t.a AND t.b > 3 AND t.s LIKE 'a%' GROUP BY v.n ORDER BY 2 DESC, 1 LIMIT 3
SELECT v.a, count(t.id) FROM v LEFT JOIN t ON v.a = t.a WHERE t.b IS NULL GROUP BY v.a
SELECT v.a, u.q, count(t.id) FROM v JOIN u ON v.a = u.a LEFT JOIN t ON v.a = t.a GROUP BY v.a, u.q HAVING count(t.id) > 40
SELECT t.id, u.id FROM t RIGHT JOIN u ON t.a = u.a AND t.b > 2
SELECT t.id, u.id, u.s FROM t FULL JOIN u ON t.a = u.a AND t.s = u.s
SELECT t.id, u.id FROM t FULL JOIN u ON t.id = u.id AND u.q > 2 WHERE t.a > 2 OR u.a > 2
SELECT count(*), count(t.id), sum(u.q) FROM t FULL JOIN u ON t.id = u.id + 290
SELECT a, count(*), sum(t.p) FROM t FULL JOIN u USING (a) GROUP BY a
SELECT * FROM u JOIN v USING (a)
SELECT * FROM u LEFT JOIN v USING (a, s)
SELECT * FROM u RIGHT JOIN v USING (s)
SELECT * FROM u FULL JOIN v USING (s, a)
SELECT * FROM u NATURAL JOIN v
SELECT a, u.a, v.a FROM u RIGHT JOIN v USING (a)
SELECT x.id, y.id, z.n FROM u x FULL JOIN u y ON x.id = y.a JOIN v z ON z.a = y.a AND z.a = x.id
SELECT x.id, y.id, z.n FROM u x RIGHT JOIN u y ON x.id = y.a LEFT JOIN v z ON z.a = x.a
SELECT x.id, y.id, z.n FROM u x FULL JOIN u y ON x.id = y.a FULL JOIN v z ON z.a = x.a
SELECT x.id, y.id FROM u x FULL JOIN u y ON x.id = y.a WHERE EXISTS (SELECT 1 FROM v WHERE v.a = y.a)
SELECT id, n FROM t JOIN u USING (id) JOIN v ON u.a = v.a
SELECT id, x.a, y.a, z.a FROM t x JOIN u y USING (id) LEFT JOIN u z USING (id)
SELECT t.id FROM t FULL JOIN (SELECT * FROM u WHERE id > 1000) w ON t.id = w.id
SELECT u.id, v.n FROM u, v
SELECT u.id, v.n FROM u, v WHERE u.a < v.a
SELECT x.id, y.id FROM u x JOIN u y ON x.a = y.a WHERE x.id < y.id
SELECT count(*) FROM t, u, v WHERE t.a = u.a AND u.a = v.a AND t.s = v.s
SELECT id FROM t WHERE EXISTS (SELECT * FROM u WHERE u.a = t.a)
SELECT id FROM t WHERE NOT EXISTS (SELECT * FROM u WHERE u.a = t.a AND u.id <> t.id)
SELECT id FROM t WHERE NOT EXISTS (SELECT 1 FROM u WHERE u.a = t.a AND u.q > t.p)
SELECT id FROM t WHERE a IN (SELECT a FROM u)
SELECT id FROM t WHERE a NOT IN (SELECT a FROM u)
SELECT id FROM t WHERE a NOT IN (SELECT a FROM u WHERE a IS NOT NULL)
SELECT id FROM t WHERE a NOT IN (SELECT a FROM u WHERE a > 100)
SELECT id FROM t WHERE s IN (SELECT s FROM v GROUP BY s HAVING count(*) > 1)
SELECT id FROM t WHERE p > (SELECT avg(q) FROM u)
SELECT id FROM t WHERE p > (SELECT avg(q) FROM u WHERE u.a = t.a)
SELECT id FROM t WHERE p > (SELECT max(q) FROM u WHERE u.a > 100)
SELECT id, (SELECT max(q) FROM u WHERE u.a = t.a) FROM t
SELECT (SELECT count(*) FROM u), (SELECT max(a) FROM v)
SELECT a, sum(p) AS total FROM t GROUP BY a HAVING sum(p) > 10 ORDER BY total DESC
SELECT sum(p) FROM t HAVING count(*) > 1000
SELECT b, a FROM t GROUP BY b, a HAVING sum(p) >= 1.505 AND max(b) <> 3 AND count(*) < 9
SELECT b, min(p) FROM t GROUP BY b HAVING min(p) <= -1
SELECT count(*) FROM t, u, v WHERE t.id = u.id AND u.a = v.a AND EXISTS (SELECT 1 FROM t w WHERE w.a = t.a AND w.id <> t.id)
SELECT sum(t.p) FROM t, u WHERE t.id = u.id AND NOT EXISTS (SELECT 1 FROM v WHERE v.a = u.a AND v.n > t.b)
SELECT s, id FROM t ORDER BY s NULLS FIRST, x DESC, d, id
SELECT x, s, d, id FROM t ORDER BY 1, 2 DESC, 3 DESC NULLS FIRST, 4
SELECT a + 1 AS k, count(*) FROM t GROUP BY k ORDER BY k
SELECT a, count(*) FROM t GROUP BY 1 ORDER BY 2 DESC, 1 LIMIT 3
WITH g AS (SELECT a, sum(b) AS n FROM t GROUP BY a) SELECT g.a, n, u.id FROM g JOIN u ON g.a = u.a
WITH g(k) AS (SELECT a FROM t), h AS (SELECT k FROM g WHERE k > 1) SELECT count(*), sum(k) FROM h
SELECT k, count(*) FROM (SELECT a AS k, b FROM t WHERE b > 0) AS z GROUP BY k
SELECT count(*), sum(p), min(d), max(s) FROM t WHERE a > 1000
SELECT a, sum(p) FROM t WHERE a > 1000 GROUP BY a
SELECT id FROM t WHERE ok
SELECT id FROM t WHERE NOT ok OR ok IS NULL
SELECT ok, count(*) FROM t GROUP BY ok
SELECT id, a > 2, ok AND a > 2 FROM t
SELECT x, count(*) FROM t GROUP BY x
SELECT id FROM t WHERE x > a
SELECT id FROM t WHERE d BETWEEN DATE '2024-02-01' AND DATE '2024-03-01'
SELECT id FROM t WHERE d < DATE '2024-03-31' - INTERVAL 1 MONTH
SELECT 1 + 2, 'x', NULL, 1.50, true
SELECT cast(a AS DOUBLE), cast(p AS DECIMAL(18,4)), cast(a AS BIGINT) FROM t
SELECT cast(p AS DECIMAL(12,1)) FROM t
SELECT t.id, u.q FROM t JOIN u ON t.p = u.q
SELECT min(x), max(x), sum(x), avg(x) FROM t
SELECT sum(CASE WHEN a > 2 THEN 1 ELSE 0 END), sum(CASE WHEN a > 2 THEN p END) FROM t
SELECT s, sum(p) FROM t GROUP BY s ORDER BY s DESC LIMIT 4
SELECT s, a, id FROM t ORDER BY s, a DESC, id LIMIT 20
SELECT a, s FROM t UNION SELECT a, s FROM u
SELECT a, s FROM t UNION ALL SELECT a, s FROM u
SELECT p, 'x' FROM t UNION ALL SELECT a, NULL FROM u UNION ALL SELECT q, s FROM u
SELECT a, s FROM t INTERSECT SELECT a, s FROM u
SELECT a, s FROM t EXCEPT SELECT a, s FROM u
SELECT a FROM t EXCEPT SELECT a FROM u UNION SELECT 77
SELECT a FROM v UNION SELECT a FROM t INTERSECT SELECT a FROM u WHERE a > 3
SELECT a AS k, id FROM t UNION ALL SELECT a, id FROM u ORDER BY k DESC, id LIMIT 9 OFFSET 2
SELECT k, count(*) FROM (SELECT s AS k FROM t UNION ALL SELECT s FROM u) AS z GROUP BY k
SELECT z.k, v.n FROM (SELECT s AS k FROM t UNION ALL SELECT s FROM u) AS z JOIN v ON z.k = v.s
(SELECT a FROM t ORDER BY a LIMIT 3) UNION ALL (SELECT a FROM u ORDER BY a DESC NULLS LAST LIMIT 2)
SELECT id FROM t WHERE a IN (SELECT a FROM u UNION SELECT 5)
VALUES (1, 'a', 2.50), (2, NULL, 3), (NULL, 'b', NULL)
SELECT x + 1, y FROM (VALUES (1, DATE '2024-01-01'), (2, NULL)) AS z(x, y)
SELECT count(DISTINCT a), count(DISTINCT s), count(*), sum(p), avg(DISTINCT b) FROM t
SELECT s, count(DISTINCT a), sum(b), sum(DISTINCT b), min(p) FROM t GROUP BY s
SELECT t.a, count(DISTINCT u.id), count(*), max(t.p) FROM t LEFT JOIN u ON t.a = u.a WHERE t.b > 0 GROUP BY t.a ORDER BY 2 DESC, 1
SELECT count(DISTINCT a), count(*) FROM t WHERE a > 100
SELECT id, upper('x' || s), lower(s), length(s), trim(s || ' ') FROM t WHERE s < 'c'
SELECT id, abs(p), abs(b), round(p), round(p, 1), nullif(a, 3), abs(x) FROM t
SELECT id, b % 4, p % 1.5, b // 3, a // b, id % a, -b % 3 FROM t
SELECT id FROM t WHERE a IS DISTINCT FROM b
SELECT t.id, u.id FROM t JOIN u ON t.a IS NOT DISTINCT FROM u.a AND t.id < 20
SELECT id, ok IS TRUE, ok IS NOT FALSE FROM t
SELECT a, s, count(*) FROM t GROUP BY ALL
SELECT a + 1, sum(b) + max(a) FROM t GROUP BY ALL ORDER BY 1 DESC, 2 LIMIT 3
SELECT t.id, u.id FROM t JOIN u ON t.s < u.s WHERE t.id < 40
SELECT count(*) FROM t JOIN u ON t.s >= u.s AND t.a = u.a
SELECT id FROM t WHERE s ILIKE 'A%' AND s < 'b'
SELECT id::BIGINT + 1, '2024-02-03'::DATE /* a comment */ FROM t WHERE id == 3
SELECT * FROM range(5) UNION ALL SELECT * FROM range(3, -4, -2) UNION ALL SELECT * FROM generate_series(2, 8, 3)
SELECT r.i, count(t.id) FROM range(0, 8) r(i) LEFT JOIN t ON t.a = r.i GROUP BY r.i
UPDATE t SET a = b, p = p + 1, s = 'q' WHERE b > 0; SELECT a, b, s, p, id FROM t
UPDATE t SET p = (SELECT max(q) FROM u WHERE u.a = t.a) WHERE EXISTS (SELECT 1 FROM v WHERE v.a = t.a); SELECT id, p FROM t
DELETE FROM t WHERE a IN (SELECT a FROM v) AND s IS NOT NULL; SELECT count(*), min(id), max(id), max(p) FROM t
DELETE FROM t WHERE a > 2; INSERT INTO t (id, a, s) SELECT id + 1000, a, s FROM u; SELECT id, a, s, d FROM t
DELETE FROM u; INSERT INTO u (id) VALUES (3); SELECT * FROM u
SELECT id, row_number() OVER (ORDER BY b, id), rank() OVER (PARTITION BY a ORDER BY b), dense_rank() OVER (PARTITION BY s ORDER BY b DESC NULLS FIRST) FROM t
SELECT id, percent_rank() OVER (PARTITION BY a ORDER BY b), cume_dist() OVER (ORDER BY p), ntile(7) OVER (PARTITION BY ok ORDER BY id) FROM t
SELECT id, lag(b) OVER (ORDER BY id), lead(s, 2) OVER (PARTITION BY a ORDER BY id), lag(s, 3, 'none') OVER (ORDER BY id), lead(p, 1, 0) OVER (ORDER BY id DESC) FROM t
SELECT id, sum(b) OVER (PARTITION BY a), avg(p) OVER (ORDER BY b), count(*) OVER (), count(b) OVER (PARTITION BY s ORDER BY id) FROM t
SELECT id, min(b) OVER (ORDER BY id ROWS BETWEEN 3 PRECEDING AND 2 FOLLOWING), max(s) OVER (PARTITION BY a ORDER BY id ROWS 4 PRECEDING), max(x) OVER (ORDER BY id ROWS BETWEEN 5 FOLLOWING AND 9 FOLLOWING) FROM t
SELECT id, sum(x) OVER (ORDER BY id ROWS BETWEEN 3 PRECEDING AND CURRENT ROW), avg(x) OVER (PARTITION BY a ORDER BY id ROWS BETWEEN 1 FOLLOWING AND UNBOUNDED FOLLOWING), sum(x) OVER (ORDER BY id) FROM t
SELECT id, sum(p) OVER (ORDER BY b RANGE BETWEEN 2 PRECEDING AND 1 FOLLOWING), count(*) OVER (PARTITION BY a ORDER BY p DESC RANGE BETWEEN 1.5 PRECEDING AND CURRENT ROW), count(b) OVER (ORDER BY d RANGE BETWEEN INTERVAL 3 DAYS PRECEDING AND INTERVAL 1 DAY FOLLOWING) FROM t
SELECT id, sum(b) OVER (ORDER BY a GROUPS BETWEEN 1 PRECEDING AND 1 FOLLOWING), count(*) OVER (ORDER BY a NULLS FIRST GROUPS 2 PRECEDING) FROM t
SELECT id, first_value(s) OVER w, last_value(s) OVER w, nth_value(b, 3) OVER w FROM t WINDOW w AS (PARTITION BY a ORDER BY id ROWS BETWEEN 2 PRECEDING AND 2 FOLLOWING)
SELECT id, a FROM t QUALIFY row_number() OVER (PARTITION BY a ORDER BY id) <= 2
SELECT id, a, rank() OVER (PARTITION BY a ORDER BY p DESC) AS r FROM t WHERE b > 0 QUALIFY r = 1 ORDER BY id
SELECT a, sum(p) AS total, rank() OVER (ORDER BY sum(p) DESC), sum(sum(p)) OVER () FROM t GROUP BY a ORDER BY 3 LIMIT 4
SELECT a, count(*) FROM t GROUP BY a QUALIFY sum(count(*)) OVER (ORDER BY a) < 200
SELECT t.id, u.id, row_number() OVER (PARTITION BY u.id ORDER BY t.id) + 1 FROM t LEFT JOIN u ON t.a = u.a WHERE t.id < 50
SELECT id FROM t WHERE a IN (SELECT rank() OVER (ORDER BY n) FROM v)
SELECT id, sum(a) FILTER (WHERE b > 0) OVER (PARTITION BY s ORDER BY id) FROM t
SELECT a, count(*) FILTER (WHERE b > 0), sum(p) FILTER (b < 0), count(DISTINCT s) FILTER (WHERE ok) FROM t GROUP BY a
SELECT count(*), max(n) FROM (SELECT row_number() OVER (ORDER BY id) AS n FROM t WHERE a > 100) z
SELECT id, b + 1 AS c FROM t WHERE c > 3
SELECT id || s, s || '-' || a || '/' || p, concat(s, a, d), id::VARCHAR, x::VARCHAR, d::VARCHAR, ok::VARCHAR, p::VARCHAR || '!' FROM t
SELECT id FROM t WHERE s || a = 'a1' OR a || s LIKE '2%'
SELECT s || a, count(*), max(id || s) FROM t GROUP BY s || a
SELECT t.id, u.s || t.s AS k FROM t JOIN u ON t.a = u.a WHERE u.s || t.s > 'b' AND t.id < 60
SELECT count(*) FROM t JOIN u ON t.s || t.a = u.s || u.a
SELECT id, TRY_CAST(s AS INTEGER), TRY_CAST(s AS DOUBLE), TRY_CAST(s AS DATE), TRY_CAST(p AS TINYINT), TRY_CAST(x AS SMALLINT), TRY_CAST(p * 100 AS DECIMAL(4,1)) FROM t
SELECT id::VARCHAR::INTEGER + 1, p::VARCHAR::DECIMAL(10,1), p::VARCHAR::DOUBLE, d::VARCHAR::DATE FROM t
SELECT CAST(x AS INTEGER), CAST(x AS DECIMAL(12,1)) FROM t WHERE abs(id) < 100
SELECT id, substring(s, -2), substring(s, 0, 2), substring(s, -3, 2), left(s, 1), right(s, 1), left(s, -1), right(s, -1), replace(s, 'a', 'xy'), strpos(s, 'b') FROM t
SELECT id FROM t WHERE contains(s, 'a') AND NOT starts_with(s, 'a') OR ends_with(s, 'b')
SELECT id, row_number() OVER (ORDER BY id) || s, s || s FROM t WHERE a || '' <> '1'
SELECT id FROM t WHERE a || s IN (SELECT a || s FROM u)
SELECT id FROM t WHERE EXISTS (SELECT 1 FROM u WHERE u.a || u.s = t.a || t.s) AND NOT EXISTS (SELECT 1 FROM v WHERE v.s || v.a = t.s || t.a)
SELECT id, (SELECT max(u.q) FROM u WHERE u.a || u.s = t.a || t.s) FROM t
SELECT id FROM t WHERE a || s NOT IN (SELECT a || s FROM u WHERE a IS NOT NULL AND s IS NOT NULL) AND b > 0
SELECT id FROM t WHERE id < 9 AND EXISTS (SELECT 1 FROM w WHERE 'k' || w.id || w.id = 'k' || t.id || t.id)
SELECT id, k FROM w x WHERE id < 9 AND id <= (SELECT max(y.id) FROM w y WHERE y.k || y.id = x.k || x.id)
WITH RECURSIVE t AS (SELECT 1 AS n UNION ALL SELECT n + 1 FROM t WHERE n < 300) SELECT * FROM t
WITH RECURSIVE t AS (SELECT 1 AS n UNION ALL SELECT n + 1 FROM t) SELECT n * 2 FROM t LIMIT 5
WITH RECURSIVE t(n) AS (SELECT 1.0 UNION ALL SELECT n * 1.55 FROM t WHERE n < 9) SELECT * FROM t
WITH RECURSIVE t(a, b) AS (SELECT 1, 'x' UNION ALL SELECT a + 1, b || 'y' FROM t WHERE a < 9) SELECT * FROM t
WITH RECURSIVE t AS (SELECT 1 AS n UNION SELECT (n * 2) % 7 FROM t) SELECT * FROM t
WITH RECURSIVE t(k, w) AS (SELECT 1, CAST(NULL AS INTEGER) UNION SELECT (k * 3 + x.id) % 97, nullif(k % 5, 0) FROM t, m x WHERE x.id < 7) SELECT * FROM t
WITH RECURSIVE t(s, n) AS (SELECT DISTINCT left(k, 1), 0 FROM w WHERE k IS NOT NULL UNION SELECT DISTINCT t.s || right(w.k, 1), n + 1 FROM t JOIN w ON left(w.k, 1) = left(t.s, 1) WHERE n < 2 AND w.id < 500) SELECT * FROM t
WITH RECURSIVE t AS (SELECT DATE '2024-01-30' AS d UNION ALL SELECT d + INTERVAL 1 DAY FROM t WHERE d < DATE '2024-03-02') SELECT d, dayname(d) FROM t
WITH RECURSIVE a AS (SELECT 5 AS n), t AS (SELECT n FROM a UNION ALL SELECT n - 1 FROM t WHERE n > 0), u AS (SELECT n FROM t UNION SELECT n + 2 FROM u WHERE n < 20) SELECT count(*), sum(n) FROM u
WITH RECURSIVE t AS (SELECT 1 AS n UNION ALL SELECT max(n) + 1 FROM t HAVING max(n) < 4) SELECT * FROM t
WITH RECURSIVE t AS (SELECT 1 AS n UNION ALL SELECT 5) SELECT * FROM t
SELECT * FROM m
SELECT id, year(ts), month(ts), day(ts), hour(ts), minute(ts), extract(second FROM ts), extract(milliseconds FROM ts), extract(microseconds FROM ts), quarter(ts), week(ts), dow(ts), isodow(ts), doy(ts), extract(decade FROM ts) FROM m
SELECT id, year(d), hour(d), quarter(d), week(d), dow(d), doy(d), last_day(d), dayname(d), monthname(ts), epoch(ts), epoch(d), date_part('week', d) FROM m
SELECT id, date_trunc('year', ts), date_trunc('quarter', ts), date_trunc('month', d), date_trunc('week', ts), date_trunc('day', ts), date_trunc('hour', ts), date_trunc('minute', ts), date_trunc('second', ts), date_trunc('decade', d) FROM m
SELECT id, ts + INTERVAL 1 DAY, ts - INTERVAL 90 MINUTE, d + INTERVAL 1 MONTH, d - INTERVAL '1 year 2 days', ts + INTERVAL 13 MONTH, d + 3 FROM m
SELECT id, date_diff('day', d, ts), date_diff('month', d, DATE '2024-02-29'), date_diff('year', ts, TIMESTAMP '2020-01-01 00:00:00'), date_diff('hour', d, ts), date_diff('second', ts, TIMESTAMP '1970-01-01 00:00:01') FROM m
SELECT count(*) FROM m WHERE ts = d
SELECT id FROM m WHERE d < TIMESTAMP '2000-05-05 12:00:00' AND ts >= DATE '1970-01-01'
SELECT id FROM m WHERE ts BETWEEN '2023-01-01' AND '2024-06-01 10:00' OR d = DATE '2024-01-01' + INTERVAL 5 DAY
SELECT date_trunc('month', ts) AS k, count(*), min(ts), max(ts), count(DISTINCT ts) FROM m GROUP BY k
SELECT x.id, y.id FROM m x JOIN m y ON x.ts = y.d
SELECT id, ts::DATE, d::TIMESTAMP, ts::VARCHAR, ts::VARCHAR::TIMESTAMP, TRY_CAST(d::VARCHAR AS TIMESTAMP), coalesce(ts, d) FROM m
SELECT ts FROM m UNION SELECT d FROM m
SELECT id, CASE WHEN id % 2 = 0 THEN '2024-01-01' ELSE ts END, CASE WHEN id % 2 = 0 THEN '2024-01-01' ELSE d END FROM m
SELECT id, strftime(d, '%d.%m.%Y %a %j'), strftime(ts, '%B %y %b %A %%'), strftime(d, '%H:%M') FROM m
SELECT id, count(*) OVER (ORDER BY ts RANGE BETWEEN INTERVAL 10 DAYS PRECEDING AND INTERVAL 5 HOURS FOLLOWING) FROM m
SELECT id, ts FROM m ORDER BY ts DESC NULLS LAST, id LIMIT 20
SELECT count(*), sum(x.id) FROM w x JOIN w y ON x.k = y.k
SELECT count(*), sum(w.id) FROM w JOIN (SELECT DISTINCT k FROM w WHERE k LIKE '%7') x ON x.k = w.k
SELECT count(*) FROM w WHERE replace(k, 'k1', 'k') IN (SELECT k FROM w WHERE id < 9000)
SELECT left(k, 3), count(*), count(DISTINCT k), max(upper(k)), min(k || '!') FROM w GROUP BY left(k, 3)
SELECT count(*), max(k || id), min(id || k), sum(right(k, 2)::INTEGER) FROM w WHERE length(k) = 5
SELECT (SELECT max(u.a || u.s) FROM u WHERE u.a = t.a), id || '' FROM t
SELECT id, CASE WHEN a > 1 THEN s || id ELSE id::VARCHAR END FROM t ORDER BY id || 'x' LIMIT 9
UPDATE t SET s = s || id WHERE a = 1; SELECT id, s FROM t
SELECT a, s, count(*), count(b), sum(p), avg(p), min(s), max(d), min(x) FROM t GROUP BY ROLLUP (a, s)
SELECT a, ok, s, count(*), sum(b), grouping(a, s), grouping(ok) FROM t GROUP BY CUBE (a, ok, s)
SELECT a, s, d, count(*), avg(x) FROM t GROUP BY GROUPING SETS ((a, s), (d), (), a)
SELECT a, s, count(DISTINCT b), sum(DISTINCT p), count(*) FROM t GROUP BY ROLLUP (a, s)
SELECT a, s, stddev(b), var_pop(p) FROM t GROUP BY CUBE (a, s)
SELECT a, s, ok, count(*) FROM t GROUP BY a, ROLLUP ((s, ok), d)
SELECT a, s, count(*) FROM t GROUP BY ROLLUP (a), CUBE (s)
SELECT a, count(*), sum(b) FROM t WHERE a > 100 GROUP BY ROLLUP (a)
SELECT count(*), sum(b) FROM t GROUP BY GROUPING SETS ((), ())
SELECT coalesce(s, 'all'), a + 1, count(*) FROM t GROUP BY ROLLUP (s, a + 1) HAVING count(*) > 5 ORDER BY 3 DESC, 1, 2 LIMIT 9
SELECT a, s, sum(b), rank() OVER (PARTITION BY grouping(a) + grouping(s) ORDER BY count(*) DESC, a, s) FROM t GROUP BY ROLLUP (a, s)
SELECT u.s, t.a, sum(t.p), count(u.q), max(u.s) FROM t LEFT JOIN u ON t.a = u.a GROUP BY ROLLUP (1, 2)
SELECT k, a, count(*) FROM t, w WHERE t.id = w.id GROUP BY CUBE (k, a)
SELECT stddev(b), stddev_samp(p), stddev_pop(x), variance(a), var_samp(b), var_pop(p) FROM t
SELECT a, stddev(p), var_pop(b), stddev_pop(id), variance(b) FROM t GROUP BY a
SELECT id, stddev(b), var_pop(b) FROM t GROUP BY id
SELECT id % 9999, stddev(id), var_pop(id) FROM w GROUP BY id % 9999
SELECT t.id, w.id, w.k FROM t LEFT JOIN w ON w.id = t.id * 211 AND w.id < 50000
SELECT t.id, t.a, w.k FROM t LEFT JOIN w ON w.id % 7 = t.a AND w.id / 7 = t.id
SELECT t.id, count(w.id), max(w.k) FROM t JOIN w ON w.id % 1000 = t.id AND length(w.k) = t.a GROUP BY t.id
SELECT t.id FROM t WHERE t.a NOT IN (SELECT CASE WHEN id > 5 THEN id END FROM w)
SELECT t.id FROM t WHERE t.a NOT IN (SELECT id FROM w WHERE id > 3)
SELECT t.id FROM t WHERE NOT EXISTS (SELECT 1 FROM w WHERE w.id = t.a AND w.id % 5 = t.b)
SELECT t.id, w.id FROM t FULL JOIN w ON w.id = t.a AND w.id = t.b WHERE w.id IS NULL OR w.id < 20
SELECT w.id, t.id FROM w RIGHT JOIN t ON w.id = t.b
SELECT id % 30000, id % 3, count(*), avg(id), min(k), sum(CASE WHEN id % 5 = 0 THEN id END), avg(CASE WHEN id % 4 = 0 THEN id / 2.0 END) FROM w GROUP BY 1, 2
SELECT k, CASE WHEN id % 3 > 0 THEN id % 2 END, max(CASE WHEN id % 3 = 0 THEN id END), sum(id * 1000000000000), max(id / 4.0) FROM w GROUP BY 1, 2
SELECT stddev(b), var_pop(b) FROM t WHERE a > 100
SELECT bool_and(ok), bool_or(ok) FROM t
SELECT id FROM t WHERE EXISTS (SELECT 1 FROM u WHERE u.a = t.a AND u.q > 2) OR s = 'a'
SELECT id, EXISTS (SELECT 1 FROM v WHERE v.a = t.a), NOT EXISTS (SELECT 1 FROM v WHERE v.a = t.a AND v.s = t.s) FROM t
SELECT id, EXISTS (SELECT 1 FROM v WHERE a > 100), EXISTS (SELECT * FROM v) FROM t
SELECT id, a IN (SELECT a FROM u), a NOT IN (SELECT a FROM u WHERE a IS NOT NULL), a IN (SELECT a FROM u WHERE a > 100) FROM t
SELECT id, x IN (SELECT a FROM u), s IN (SELECT s FROM v GROUP BY s), p IN (SELECT q FROM u) FROM t
SELECT id FROM t WHERE a IN (SELECT a FROM v) OR b IN (SELECT a FROM u WHERE q > 0) OR NOT (s IN (SELECT s FROM v WHERE s IS NOT NULL))
SELECT CASE WHEN id IN (SELECT id FROM u WHERE id > 3) THEN 'x' ELSE s END, count(*) FROM t GROUP BY 1
SELECT id FROM t WHERE id IN (SELECT id FROM u WHERE u.a = t.a) OR id > 290
SELECT a, count(*), a IN (SELECT a FROM v) FROM t GROUP BY a HAVING a IN (SELECT a FROM v) OR count(*) > 40
SELECT id, (SELECT count(*) FROM u WHERE u.a = t.a), (SELECT count(q) + 5 FROM u WHERE u.a = t.a AND u.id > 30) FROM t
SELECT id FROM t WHERE (SELECT count(*) FROM u WHERE (u.a = t.a AND u.q > 2) OR (u.a = t.a AND u.s = 'a')) = 0
SELECT id FROM t WHERE EXISTS (SELECT 1 FROM u WHERE (u.a = t.a AND u.q > t.p) OR (u.a = t.a AND u.s = t.s))
SELECT id, a > 2 OR EXISTS (SELECT 1 FROM u WHERE u.a = t.a AND u.q > t.p), EXISTS (SELECT 1 FROM u WHERE u.id > t.id) FROM t
SELECT id FROM t WHERE (NOT EXISTS (SELECT 1 FROM u WHERE u.a = t.a AND u.q > t.p) OR b > 7) AND EXISTS (SELECT 1 FROM v WHERE v.a = t.a)
SELECT t.id, u.id FROM t JOIN u ON t.a = u.a WHERE t.b > 5 AND (u.q > 3 OR EXISTS (SELECT 1 FROM v WHERE v.a = u.a AND v.n > t.b AND v.s <> u.s))
SELECT id, (SELECT max(q) FROM u WHERE u.a = t.a), (SELECT min(id) FROM u WHERE u.a = t.a) FROM t WHERE a > 1
SELECT count(*) FROM ((SELECT a FROM t) EXCEPT (SELECT a FROM v)) z
SELECT count(*) FROM ((SELECT a FROM t) z JOIN v ON z.a = v.a)
SELECT id, round(x), round(x, 1), round(p, -1), round(b * 7, -1), floor(p), ceil(p), trunc(p), floor(x), ceil(x), trunc(x), floor(-p), ceil(a) FROM t
SELECT id, sqrt(abs(x)), cbrt(p), exp(a), ln(abs(b) + 1), log10(abs(p) + 1), log2(a + 1), sin(b), cos(b), tan(a), power(a, 2), a ^ b, 2 ** p FROM t
SELECT id, sign(p), sign(x), mod(b, 4), ifnull(a, -1), radians(b), degrees(p), pi() FROM t
SELECT id, greatest(a, b), least(a, b, 2), greatest(p, 1.5, x), least(s, 'ab'), greatest(d, DATE '2024-02-01') FROM t
SELECT id, CASE WHEN s < 'a' THEN 0 WHEN s IS NULL THEN 1 ELSE length(s) END, CASE WHEN id < 5 THEN id::VARCHAR::INTEGER END FROM t
SELECT id FROM t WHERE id < 100 AND (id * 90000000000000000) > 5
SELECT CASE WHEN id > 3 THEN 7 ELSE CAST(id * 100 AS TINYINT) END FROM t WHERE id <> 2 AND id <> 3
CREATE TABLE n AS SELECT a, s, p * 2 AS p FROM t WHERE b > 0; SELECT * FROM n
CREATE TABLE n (a INTEGER, s VARCHAR, p DECIMAL(9,2)); INSERT INTO n SELECT a, s, p FROM t; INSERT INTO n (s) VALUES ('new'), (NULL); INSERT INTO n VALUES (7, 'ab', 1.5); SELECT s, count(*), sum(a), sum(p) FROM n GROUP BY s
INSERT INTO v SELECT a, s, id FROM u; INSERT INTO v SELECT * FROM v; SELECT s, a, count(*), max(n) FROM v GROUP BY s, a
""".strip().split("\n")


class Maker:
    """Makes random queries that DuckDB accepts, for the most part."""
    COLUMNS = {
        "number": {"t": ["id", "a", "b", "p"], "u": ["id", "a", "q"], "v": ["a", "n"]},
        "date": {"t": ["d"], "u": ["d"], "v": []},
        "text": {"t": ["s"], "u": ["s"], "v": ["s"]},
    }

    def __init__(self, seed):
        self.r = random.Random(seed)

    def column(self, kind, tables):
        options = [f"{alias}.{c}" for alias, t in tables for c in self.COLUMNS[kind][t]]
        return self.r.choice(options) if options else "NULL"

    def number(self, tables, depth=2):
        r = self.r
        k = r.random()
        if depth == 0 or k < 0.5:
            return self.column("number", tables)
        if k < 0.65:
            return r.choice(["0", "1", "2", "-3", "2.5", "10", "NULL"])
        if k < 0.85:
            return f"({self.number(tables, depth - 1)} {r.choice('+-*')} {self.number(tables, depth - 1)})"
        if k < 0.93:
            return f"CASE WHEN {self.condition(tables, depth - 1)} THEN {self.number(tables, depth - 1)} ELSE {self.number(tables, depth - 1)} END"
        return f"coalesce({self.number(tables, depth - 1)}, {self.number(tables, depth - 1)})"

    def condition(self, tables, depth=2, queries=False):
        r = self.r
        k = r.random()
        if depth > 0 and k < 0.4:
            a, b = self.condition(tables, depth - 1), self.condition(tables, depth - 1)
            return r.choice([f"({a} AND {b})", f"({a} OR {b})", f"NOT ({a})", f"({a} OR {b})"])
        op = r.choice(["=", "<>", "<", "<=", ">", ">="])
        if k < 0.65:
            return f"{self.number(tables, 1)} {op} {self.number(tables, 1)}"
        if k < 0.72:
            return f"{self.number(tables, 1)} IS {r.choice(['', 'NOT '])}NULL"
        if k < 0.79:
            return f"{self.column('text', tables)} {op} '{r.choice(['a', 'ab', 'b', ''])}'"
        if k < 0.85:
            return f"{self.column('text', tables)} {r.choice(['', 'NOT '])}LIKE '{r.choice(['a%', '%b', '%b%', '_', 'a_%', '%'])}'"
        if k < 0.92:
            return f"{self.column('number', tables)} {r.choice(['', 'NOT '])}IN ({', '.join(r.choice(['1', '2', '3', '4', 'NULL']) for _ in range(3))})"
        if k < 0.96 and tables[0][1] != "v":
            return f"{self.column('date', tables)} {op} DATE '2024-02-{r.randint(1, 28):02}'"
        return f"{self.number(tables, 1)} BETWEEN {r.randint(-3, 2)} AND {r.randint(2, 9)}"

    def subquery(self, tables):
        r = self.r
        outer = self.column("number", tables)
        inner = [("w", r.choice(["u", "v"]))]
        own = self.column("number", inner)
        name = inner[0][1] + " w"
        where = self.condition(inner, 1)
        k = r.random()
        if k < 0.35:
            extra = f" AND {self.column('number', inner)} <> {self.column('number', tables)}" if r.random() < 0.4 else ""
            return f"{r.choice(['', 'NOT '])}EXISTS (SELECT 1 FROM {name} WHERE {own} = {outer}{extra} AND {where})"
        if k < 0.7:
            return f"{outer} {r.choice(['', 'NOT '])}IN (SELECT {own} FROM {name} WHERE {where})"
        link = f" WHERE {self.column('number', inner)} = {self.column('number', tables)}" if r.random() < 0.6 else f" WHERE {where}"
        return f"{outer} {r.choice(['<', '>', '='])} (SELECT {r.choice(['min', 'max', 'sum', 'avg'])}({own}) FROM {name}{link})"

    def select(self):
        r = self.r
        tables = [("t0", r.choice("tttuv"))]
        source = f"{tables[0][1]} t0"
        for i in range(r.choice([0, 0, 1, 1, 2])):
            new = (f"t{i + 1}", r.choice("uuv"))
            text = r.random() < 0.2
            kind = "text" if text else "number"
            on = f"{self.column(kind, tables)} = {self.column(kind, [new])}"
            if r.random() < 0.3:
                on += f" AND {self.condition(tables + [new], 1)}"
            source += f" {r.choice(['JOIN', 'JOIN', 'LEFT JOIN', 'LEFT JOIN', 'RIGHT JOIN', 'FULL JOIN'])} {new[1]} {new[0]} ON {on}"
            tables.append(new)
        where = []
        if r.random() < 0.6:
            where.append(self.condition(tables))
        if r.random() < 0.3:
            where.append(self.subquery(tables))
            if r.random() < 0.3:
                where[-1] = f"({where[-1]} OR {self.condition(tables, 1)})"
        tail = f" WHERE {' AND '.join(where)}" if where else ""
        if r.random() < 0.12 and not tail:
            other = r.choice("tuv")
            kinds = [r.choice(["number", "text"]) for _ in range(r.choice([1, 2]))]
            side = lambda some: ", ".join(self.column(k, some) for k in kinds)
            return (f"SELECT {side(tables)} FROM {source} {r.choice(['UNION', 'UNION ALL', 'EXCEPT', 'INTERSECT'])} "
                    f"SELECT {side([('w', other)])} FROM {other} w WHERE {self.condition([('w', other)], 1)}")
        if r.random() < 0.5:
            keys = [self.column(r.choice(["number", "text"]), tables) for _ in range(r.choice([0, 1, 1, 2]))]
            aggregates = [r.choice(["count(*)", f"count({self.number(tables, 1)})", f"sum({self.number(tables, 1)})", f"min({self.number(tables, 1)})",
                                    f"max({self.number(tables, 1)})", f"count(DISTINCT {self.column('number', tables)})", f"sum(DISTINCT {self.number(tables, 1)})", f"avg({self.column('number', tables)})", f"max({self.column('text', tables)})"]) for _ in range(r.choice([1, 2, 3]))]
            query = f"SELECT {', '.join(keys + aggregates)} FROM {source}{tail}"
            if keys:
                query += f" GROUP BY {', '.join(keys)}" if r.random() < 0.75 else f" GROUP BY {r.choice(['ROLLUP', 'CUBE'])} ({', '.join(keys)})"
            if r.random() < 0.3:
                query += f" HAVING count(*) {r.choice(['>', '<'])} 3"
            return query
        columns = [self.number(tables) for _ in range(2)] + [self.column("text", tables) if r.random() < 0.7 else f"{self.column('text', tables)} || {self.number(tables, 1)} || {self.column('text', tables)}"]
        if r.random() < 0.25:
            # Without a unique order, only some functions have one answer.
            unique = ", ".join(f"{alias}.{c}" for alias, t in tables for c, _ in SCHEMA[t])
            part = f"PARTITION BY {self.column(r.choice(['number', 'text']), tables)} " if r.random() < 0.6 else ""
            bound = lambda: r.choice(["UNBOUNDED PRECEDING", "2 PRECEDING", "1 PRECEDING", "CURRENT ROW", "1 FOLLOWING", "3 FOLLOWING", "UNBOUNDED FOLLOWING"])
            frame = r.choice(["", "", f"ROWS BETWEEN {bound()} AND {bound()}", f"GROUPS BETWEEN {bound()} AND {bound()}"])
            f = r.choice([f"sum({self.number(tables, 1)})", f"count({self.number(tables, 1)})", f"min({self.number(tables, 1)})", f"max({self.column('text', tables)})", f"avg({self.column('number', tables)})", "row_number()", "count(*)"])
            columns.append(f"{f} OVER ({part}ORDER BY {self.number(tables, 1)}, {unique} {frame if '(' in f and f != 'row_number()' else ''})")
        if r.random() < 0.2:
            return f"SELECT DISTINCT {', '.join(columns)} FROM {source}{tail}"
        if r.random() < 0.3:
            order = ", ".join(f"{i} {r.choice(['', 'DESC', 'NULLS FIRST'])}" for i in range(1, len(columns) + 1))
            return f"SELECT {', '.join(columns)} FROM {source}{tail} ORDER BY {order} LIMIT {r.randint(0, 30)}"
        return f"SELECT {', '.join(columns)} FROM {source}{tail}"

    def filter(self, alias, depth=1):
        """A condition on the columns n0, n1 and s0 of a subquery."""
        r = self.r
        if depth and r.random() < 0.3:
            return f"({self.filter(alias, 0)} {r.choice(['AND', 'OR'])} {self.filter(alias, 0)})"
        n, op = f"{alias}.{r.choice(['n0', 'n0', 'n1'])}", r.choice(["=", "<>", "<", "<=", ">", ">="])
        return r.choice([
            f"{n} {op} {r.randint(-3, 7)}", f"{n} {op} {r.randint(-3, 7)}", f"{n} BETWEEN {r.randint(-3, 2)} AND 1 + {r.randint(2, 9)}",
            f"{n} IN (1, 2, {r.choice(['3', 'NULL'])})", f"{alias}.s0 {op} '{r.choice(['a', 'ab', 'b', ''])}'", f"{alias}.s0 LIKE '{r.choice(['a%', '%b%'])}'",
            f"{n} IS {r.choice(['', 'NOT '])}NULL", f"coalesce({n}, 1) {op} 2", f"{alias}.n0 {op} {alias}.n1"])

    def part(self, depth=1):
        """A subquery with the columns n0, n1 and s0."""
        r = self.r
        k = r.random()
        if depth and k < 0.25:
            return f"{self.part(0)} {r.choice(['UNION ALL', 'UNION ALL', 'UNION', 'EXCEPT', 'INTERSECT'])} {self.part(0)}"
        if depth and k < 0.35:
            return f"SELECT n0, n1, s0 FROM ({self.part(0)}) i WHERE {self.filter('i')}"
        tables = [("t0", r.choice("tuv"))]
        source = f"{tables[0][1]} t0"
        if r.random() < 0.5:
            tables.append(("t1", r.choice("uv")))
            source += f"{r.choice([' JOIN', ' LEFT JOIN', ' FULL JOIN'])} {tables[1][1]} t1 ON {self.column('number', tables[:1])} = {self.column('number', tables[1:])}"
        where = f" WHERE {self.condition(tables, 1)}" if r.random() < 0.5 else ""
        n0 = self.column("number", tables) if r.random() < 0.85 else r.choice(["1", "2"])
        n1, s0 = self.number(tables, 1), self.column("text", tables) if r.random() < 0.8 else r.choice(["'a'", "'b'"])
        if k < 0.6:
            f = r.choice([f"count({n1})", f"sum({n1})", f"max({n1})", "count(*)"])
            by = r.choice([f"{n0}, {s0}", "1, 3", "ALL", "n0, s0"]) if n0 not in "12" and s0[0] != "'" else "1, 3"
            return f"SELECT {n0} AS n0, {f} AS n1, {s0} AS s0 FROM {source}{where} GROUP BY {by}"
        if k < 0.65:
            return f"SELECT max({n0}) AS n0, count(*) AS n1, min({s0}) AS s0 FROM {source}{where}"
        if k < 0.7:
            return f"SELECT DISTINCT {n0} AS n0, {n1} AS n1, {s0} AS s0 FROM {source}{where}"
        if depth and k < 0.75:
            return f"SELECT * FROM (SELECT {n0} AS n0, {n1} AS n1, {s0} AS s0 FROM {source}{where}) l ORDER BY n0, n1, s0 LIMIT {r.randint(0, 40)}"
        if k < 0.8:
            return f"SELECT {n0} AS n0, count(*) OVER (PARTITION BY {n0}) AS n1, {s0} AS s0 FROM {source}{where}"
        return f"SELECT {n0} AS n0, {n1} AS n1, {s0} AS s0 FROM {source}{where}"

    def nested(self):
        """Conditions on subqueries and WITH, which can move into them."""
        r = self.r
        parts = [self.part() for _ in range(r.choice([1, 1, 2]))]
        named = r.random() < 0.6
        names = [f"c{i}" for i in range(len(parts))]
        renamed = r.random() < 0.2
        def use(alias):
            i = r.randrange(len(parts))
            if named:
                return f"{names[i]} {alias}" + ("(n1, n0, s0)" if r.random() < 0.1 else "")
            return f"({parts[i]}) {alias}"
        aliases, source = ["x"], use("x")
        for alias in ["y", "z"][:r.choice([0, 1, 1, 2])]:
            join = r.choice(["JOIN", "JOIN", "LEFT JOIN", "LEFT JOIN", "RIGHT JOIN", "FULL JOIN", ","])
            if len(aliases) > 1 and join == ",":
                join = "JOIN"
            column = r.choice(["n0", "n0", "n0", "s0"])
            on = f"{r.choice(aliases)}.{column} = {alias}.{column}"
            if join != "," and r.random() < 0.3:
                on += f" AND {self.filter(alias)}"
            source += f"{join if join == ',' else ' ' + join} {use(alias)}"
            comma = on if join == "," else None
            if not comma:
                source += f" ON {on}"
            aliases.append(alias)
        where = [self.filter(r.choice(aliases)) for _ in range(r.choice([0, 1, 1, 2, 3]))]
        if len(aliases) > 1 and "," in source and " ON " not in source.split(aliases[1])[-1]:
            where.append(f"{aliases[0]}.n0 = {aliases[1]}.n0")
        if r.random() < 0.25:
            inner = r.choice(["w.n0", "DISTINCT w.n0"])
            where.append(f"x.n0 {r.choice(['', 'NOT '])}IN (SELECT {inner} FROM {use('w')}, {r.choice('uv')} w2 WHERE w.n0 = w2.a AND {self.filter('w')})")
        if r.random() < 0.2:
            where.append(f"{r.choice(['', 'NOT '])}EXISTS (SELECT * FROM {use('e')} WHERE e.n0 = x.n0 AND {self.filter('e')})")
        tail = f" WHERE {' AND '.join(where)}" if where else ""
        columns = [f"{r.choice(aliases)}.{c}" for c in r.sample(["n0", "n1", "s0"], r.choice([1, 2, 3]))]
        k = r.random()
        if k < 0.2:
            query = f"SELECT count(*) FROM {source}{tail}"
        elif k < 0.4:
            query = f"SELECT DISTINCT {', '.join(columns)} FROM {source}{tail}"
        elif k < 0.5:
            query = f"SELECT * FROM {source}{tail}"
        elif k < 0.7:
            query = f"SELECT {columns[0]}, count(*), max({columns[-1]}) FROM {source}{tail} GROUP BY {columns[0]}"
        else:
            query = f"SELECT {', '.join(columns)} FROM {source}{tail}"
        if not named:
            return query
        return "WITH " + ", ".join(f"{n}{'(n0, n1, s0)' if renamed else ''} AS ({p})" for n, p in zip(names, parts)) + " " + query


def make_data(folder, seed):
    r = random.Random(seed)
    maybe = lambda v, p=0.15: None if r.random() < p else v
    kinds = {
        "id": lambda i: i, "a": lambda i: maybe(r.randint(0, 6)), "b": lambda i: maybe(r.randint(-9, 9)), "n": lambda i: r.randint(1, 5) * 10**9,
        "p": lambda i: maybe(f"{r.randint(-500, 900) / 100:.2f}"), "q": lambda i: maybe(f"{r.randint(-50, 90) / 10:.3f}"),
        "d": lambda i: maybe(f"2024-{r.randint(1, 4):02}-{r.randint(1, 28):02}"), "s": lambda i: maybe(r.choice(WORDS)),
        "x": lambda i: maybe(r.choice([0.5, -1.25, 3.0, 1e10, 2.0])), "ok": lambda i: maybe(r.choice(["true", "false"])),
    }
    script = ""
    for t, columns in SCHEMA.items():
        with open(folder / f"{t}.csv", "w") as f:
            f.write(",".join(c for c, _ in columns) + "\n")
            for i in range(ROWS[t]):
                values = [kinds[c](i) for c, _ in columns]
                f.write(",".join("" if v is None else '"' + v.replace('"', '""') + '"' if c[0] == "s" else str(v) for v, c in zip(values, columns)) + "\n")
        script += f"CREATE TABLE {t} ({', '.join(' '.join(c) for c in columns)});\nCOPY {t} FROM '{folder}/{t}.csv' (HEADER);\n"
    # So many different strings that a column keeps them by row, some of them more than once.
    with open(f"{folder}/w.csv", "w") as f:
        f.writelines(f"{i},k{r.randrange(40_000)}\n" for i in range(60_000))
    script += f"CREATE TABLE w (id INTEGER, k VARCHAR);\nCOPY w FROM '{folder}/w.csv' (HEADER false);\n"
    with open(f"{folder}/m.csv", "w") as f:
        for i in range(2_000):
            day = f"{r.choice([1899, 1969, 1970, 2000, 2023, 2024, 2025])}-{r.randint(1, 12):02}-{r.randint(1, 28):02}"
            time = r.choice(["", " 00:00:00", f" {r.randint(0, 23):02}:{r.randint(0, 59):02}:{r.randint(0, 59):02}{r.choice(['', '.5', '.123456', '.000001'])}"])
            f.write(f"{i},{maybe(day + time) or ''},{maybe(day) or ''}\n")
    script += f"CREATE TABLE m (id INTEGER, ts TIMESTAMP, d DATE);\nCOPY m FROM '{folder}/m.csv' (HEADER false);\n"
    return script


def cell(v):
    if v is None:
        return "NULL"
    if isinstance(v, bool):
        return "true" if v else "false"
    if isinstance(v, (int, float)) or type(v).__name__ == "Decimal":
        return number(float(v))
    if isinstance(v, datetime.datetime) and v.microsecond:
        return str(v).rstrip("0")  # Python writes all 6 digits, both databases only those needed
    return str(v)


def number(f):
    return "0" if f == 0 else f"{f:.9g}"


def ours(v, like):
    if v != "NULL" and (isinstance(like, (int, float)) or type(like).__name__ == "Decimal") and not isinstance(like, bool):
        return number(float(v))
    return v


def alike(mine, theirs):
    """The same rows in any order, where the last digit of a number can be rounded either way."""
    if sorted(mine) == sorted(theirs):
        return True

    def short(v):
        try:
            return f"{float(v):.6g}"
        except ValueError:
            return v

    def close(x, y):
        try:
            return x == y or math.isclose(float(x), float(y), rel_tol=1e-8)
        except ValueError:
            return False

    key = lambda row: [short(v) for v in row]
    return len(mine) == len(theirs) and all(all(map(close, a, b)) for a, b in zip(sorted(mine, key=key), sorted(theirs, key=key)))


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--random", type=int, default=400)
    p.add_argument("--seed", type=int, default=1)
    p.add_argument("--binary", default=str(ROOT / "zig-out/bin/pintaildb"))
    p.add_argument("--jobs", type=int, default=4)
    p.add_argument("--refused", action="store_true", help="show what is refused")
    p.add_argument("--stored", action="store_true", help="read the tables from a database file")
    a = p.parse_args()
    with tempfile.TemporaryDirectory() as folder:
        load = make_data(pathlib.Path(folder), a.seed)
        con = duckdb.connect()
        con.execute(load)
        maker = Maker(a.seed)
        if a.stored:
            stored = f"{folder}/stored.db"
            subprocess.run([a.binary, "--database", stored, "-c", load], check=True)
            load = f"ATTACH '{stored}' AS stored (READ_ONLY); USE stored; "
        jobs, too_large = [], 0
        for query in FIXED + [maker.select() for _ in range(a.random)] + [maker.nested() for _ in range(a.random)]:
            # Random joins can multiply rows without end.
            timer = threading.Timer(3, con.interrupt)
            try:
                con.execute("BEGIN")
                timer.start()
                rows = con.execute(query).fetchmany(MOST_ROWS + 1)
            except duckdb.InterruptException:
                too_large += 1
                continue
            except duckdb.Error:
                continue
            finally:
                timer.cancel()
                con.execute("ROLLBACK")
            if len(rows) > MOST_ROWS:
                too_large += 1
                continue
            jobs.append((query, rows))

        def check(job):
            query, rows = job
            out = subprocess.run([a.binary, "--threads", "2", "-c", load + query], capture_output=True, text=True, timeout=60)
            if out.returncode:
                crashed = out.returncode != 1 or "panic" in out.stderr
                return ("crashed" if crashed else "refused"), query, " | ".join(l.strip()[:150] for l in out.stderr.splitlines() if "panic" in l or "src/" in l)[:900] if crashed else out.stderr.strip()[:200]
            mine = list(csv.reader(io.StringIO(out.stdout)))[1:]
            sample = [next((r[i] for r in rows if r[i] is not None), None) for i in range(len(rows[0]))] if rows else []
            try:
                mine = [[ours(v, like) for v, like in zip(row, sample, strict=True)] for row in mine]
            except ValueError as e:
                return "wrong", query, str(e)
            theirs = [[cell(v) for v in row] for row in rows]
            ordered = " ORDER BY " in query.split(")")[-1]
            if ordered and mine == theirs:
                return "equal", query, ""
            if ordered or not alike(mine, theirs):
                less = collections.Counter(map(tuple, theirs)) - collections.Counter(map(tuple, mine))
                more = collections.Counter(map(tuple, mine)) - collections.Counter(map(tuple, theirs))
                return "wrong", query, f"{len(mine)} rows for {len(theirs)}; missing {list(less.items())[:3]}; extra {list(more.items())[:3]}"
            return "equal", query, ""

        counts, reasons, examples, shown = collections.Counter(), collections.Counter(), {}, 0
        with concurrent.futures.ThreadPoolExecutor(a.jobs) as pool:
            for verdict, query, detail in pool.map(check, jobs):
                counts[verdict] += 1
                if verdict == "refused":
                    reasons[detail] += 1
                    examples.setdefault(detail, query)
                if verdict in ("wrong", "crashed") and shown < 8:
                    shown += 1
                    print(f"{verdict.upper()}: {query}\n    {detail}")
        print(dict(counts), f"{too_large} skipped, because their results are too large" if too_large else "")
        if a.refused:
            for reason, n in reasons.most_common(15):
                print(f"  {n} x {reason}: {examples[reason]}")
        sys.exit(counts["wrong"] + counts["crashed"] > 0)


if __name__ == "__main__":
    main()
