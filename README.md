# pintaildb

An analytical SQL database in pure Zig, meant as an alternative to DuckDB. It has no dependency but the Zig standard library.

It is young: it answers analytical queries over tables in memory, among them all 22 queries of TPC-H, and does not store anything on disk yet.

## Try it

You need Zig 0.16.0.

```sh
zig build -Doptimize=ReleaseFast
printf 'city,sold,price\nBern,3,1.50\nBasel,1,2.25\nBern,2,0.80\n' > sales.csv
./zig-out/bin/pintaildb -c "
  CREATE TABLE sales (city VARCHAR, sold BIGINT, price DECIMAL(10,2));
  COPY sales FROM 'sales.csv' (HEADER);
  SELECT city, count(*) AS n, sum(sold * price) AS revenue FROM sales GROUP BY city ORDER BY revenue DESC"
```

```
city,n,revenue
Bern,2,6.10
Basel,1,2.25
```

## What works

- `CREATE TABLE` with integer types, `DECIMAL` up to 18 digits, `DOUBLE`, `BOOLEAN`, `DATE` and `VARCHAR`, with `NULL` and `NOT NULL`
- `COPY ... FROM` a CSV file, with `HEADER` and `DELIMITER`, and quoted fields
- `SELECT` with inner and left joins, subqueries (`IN`, `EXISTS`, scalar and correlated ones), `WITH`, `GROUP BY`, `HAVING`, `DISTINCT`, `ORDER BY` and `LIMIT`
- `CASE`, `LIKE`, `IN`, `BETWEEN`, `CAST`, `coalesce`, `substring`, `extract`, and the aggregates `count`, `sum`, `avg`, `min` and `max`

Not yet: right and full joins, window functions, `UNION`, `INSERT`, Parquet, and storage on disk. What is not supported gives an error, and so does arithmetic that overflows.

## Benchmark

pintaildb 0d6f393 against DuckDB 2.0.1, on 6 million rows of TPC-H `lineitem` (scale factor 1) in memory. Lower is better. "Won" means that the whole 95% confidence interval is below 1, "open" that it is above.

| Measured | Threads | pintaildb, ms | DuckDB, ms | pintaildb / DuckDB (95% interval) | Result |
| --- | ---: | ---: | ---: | ---: | --- |
| TPC-H Q1: 8 aggregates, 4 groups | 1 | 77.0 | 231.9 | 0.33 (0.25 to 0.35) | won |
| TPC-H Q1: 8 aggregates, 4 groups | 8 | 32.4 | 96.9 | 0.33 (0.31 to 0.38) | won |
| TPC-H Q6: selective filter, 1 sum | 1 | 4.6 | 24.4 | 0.19 (0.16 to 0.20) | won |
| TPC-H Q6: selective filter, 1 sum | 8 | 4.6 | 13.3 | 0.35 (0.34 to 0.36) | won |
| Full scan: count, sum, min, max | 1 | 1.1 | 10.0 | 0.11 (0.09 to 0.13) | won |
| Full scan: count, sum, min, max | 8 | 3.7 | 6.3 | 0.59 (0.51 to 0.63) | won |
| Group by l_partkey | 1 | 39.3 | 171.5 | 0.23 (0.22 to 0.28) | won |
| Group by l_partkey | 8 | 44.2 | 179.9 | 0.25 (0.23 to 0.28) | won |
| Group by l_orderkey | 1 | 126.2 | 200.2 | 0.63 (0.56 to 0.70) | won |
| Group by l_orderkey | 8 | 76.6 | 78.0 | 0.98 (0.88 to 1.17) | tie |
| Group by l_partkey, l_shipdate | 1 | 367.0 | 771.1 | 0.48 (0.38 to 0.56) | won |
| Group by l_partkey, l_shipdate | 8 | 228.4 | 286.7 | 0.80 (0.75 to 0.85) | won |
| Load the CSV | 1 | 1003.9 | 2916.2 | 0.34 (0.28 to 0.37) | won |
| Load the CSV | 8 | 463.6 | 1256.9 | 0.37 (0.34 to 0.43) | won |
| Peak memory, MB | 1 | 373.5 | 1183.5 | 0.32 (0.27 to 0.33) | won |
| Peak memory, MB | 8 | 399.2 | 983.5 | 0.41 (0.32 to 0.41) | won |

How to read these numbers:

- They are provisional. They were measured on 2026-12-26 on a laptop (Intel Core Ultra 7 165H, Linux) that was busy with other programs.
- These are six queries on one table, which suit pintaildb well. **On all 22 TPC-H queries, DuckDB is still faster more often than not**: of 44 cells (1 and 8 threads), pintaildb won 12, 5 were too close to call, and DuckDB won 27. Joins and loading long strings are where most of the work is left.
- Both programs load the same CSV file, with 9 of the 16 `lineitem` columns, and run the same SQL. The script stops if any result differs. Memory is the peak of the whole script.

To run it yourself, with [uv](https://docs.astral.sh/uv/) installed:

```sh
uv run bench/run.py                              # against DuckDB
uv run bench/run.py --suite tpch                 # all 22 TPC-H queries
uv run bench/run.py --against path/to/pintaildb  # against another build
```

## Development

```sh
zig build test
uv run bench/tpch.py --sf 0.01   # the results of all TPC-H queries equal those of DuckDB
uv run test/compare.py           # so do those of random queries over tables full of NULL
```

The principles of the project are in its [constitution](.specify/memory/constitution.md). Features are built with [Spec Kit](https://github.com/github/spec-kit); the files in `specs/` stay local.
