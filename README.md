# pintaildb

An analytical SQL database in pure Zig, meant as an alternative to DuckDB. It has no dependency but the Zig standard library.

It is at the very start: it answers aggregate queries over one table in memory, and nothing else yet.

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

- `CREATE TABLE` with `BIGINT`, `DECIMAL` up to 18 digits, `DATE` and `VARCHAR`
- `COPY ... FROM` a CSV file, with `HEADER` and `DELIMITER`
- `SELECT` of `count`, `sum`, `avg`, `min` and `max` from one table, with `WHERE`, `GROUP BY`, `ORDER BY` and `LIMIT`, on all threads

Not yet: `NULL` in tables, `SELECT` without aggregates, joins, subqueries, quoted CSV fields, and storage on disk. What is not supported gives an error, and so does arithmetic that overflows.

## Benchmark

pintaildb against DuckDB 2.0.1, on 6 million rows of TPC-H `lineitem` (scale factor 1) in memory. Times are the median of 10 runs, with the fastest and slowest in brackets. For the last column, above 1x means pintaildb is faster.

| Query | Threads | pintaildb, ms | DuckDB, ms | Speed against DuckDB |
| --- | ---: | ---: | ---: | ---: |
| TPC-H Q1: 8 aggregates, 4 groups | 1 | 468.3 (339.1 to 614.4) | 346.3 (243.9 to 684.9) | 0.74x |
| TPC-H Q1: 8 aggregates, 4 groups | 8 | 94.9 (83.4 to 297.5) | 166.6 (143.3 to 235.3) | 1.75x |
| TPC-H Q6: selective filter, 1 sum | 1 | 74.4 (44.0 to 106.8) | 58.3 (34.5 to 85.7) | 0.78x |
| TPC-H Q6: selective filter, 1 sum | 8 | 17.3 (10.1 to 31.4) | 15.2 (11.4 to 39.6) | 0.88x |
| Full scan: count, sum, min, max | 1 | 23.8 (20.4 to 29.7) | 24.2 (12.1 to 31.7) | 1.02x |
| Full scan: count, sum, min, max | 8 | 7.5 (5.3 to 9.6) | 8.0 (5.6 to 16.3) | 1.07x |
| Group by l_partkey | 1 | 1179.2 (704.0 to 1690.2) | 351.9 (239.1 to 601.8) | 0.30x |
| Group by l_partkey | 8 | 916.1 (697.4 to 1234.0) | 308.4 (226.6 to 400.9) | 0.34x |
| Group by l_orderkey | 1 | 3101.9 (1966.7 to 4370.7) | 292.8 (248.8 to 613.4) | 0.09x |
| Group by l_orderkey | 8 | 2978.6 (2336.3 to 3308.5) | 99.1 (82.9 to 161.3) | 0.03x |
| Load the CSV | 1 | 3863.3 (3858.7 to 3867.9) | 8182.4 (7230.9 to 9134.0) | 2.12x |
| Load the CSV | 8 | 4359.8 (3928.7 to 4790.8) | 1728.0 (1620.2 to 1835.9) | 0.40x |

pintaildb is ahead on Q1 with 8 threads, and far behind when a query makes many groups. Building the groups is slow, and with `ORDER BY ... LIMIT 10` it sorts all of them on one thread to return ten. It also reads CSV on one thread only.

How to read these numbers:

- They were measured on 2026-12-26 on a laptop (Intel Core Ultra 7 165H, Linux) that was busy with other programs. The spread is wide, so treat anything between about 0.7x and 1.4x as a tie.
- DuckDB does more work: it handles `NULL`, for example, which pintaildb does not support yet. Some of the lead may go when pintaildb catches up.
- Both programs load the same CSV file and run the same SQL, and the script stops if any result differs. The CSV holds 9 of the 16 `lineitem` columns, and loading it was timed twice only.

To run it yourself, with [uv](https://docs.astral.sh/uv/) installed:

```sh
uv run bench/run.py
```

## Development

```sh
zig build test
```

The principles of the project are in its [constitution](.specify/memory/constitution.md). Features are built with [Spec Kit](https://github.com/github/spec-kit); the files in `specs/` stay local.
