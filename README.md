<p align="center"><img src="docs/logo.svg" alt="" width="80" height="80" /></p>

<h1 align="center">pintaildb</h1>

<p align="center">
<b>An analytical SQL database in pure Zig, meant as an alternative to DuckDB.</b>
</p>

<p align="center">
  <a href="#try-it">Try it</a> ·
  <a href="#what-works">What works</a> ·
  <a href="#use-it-from-zig">Use it from Zig</a> ·
  <a href="#benchmark">Benchmark</a> ·
  <a href="#documentation">Documentation</a> ·
  <a href="#development">Development</a>
</p>

pintaildb runs inside your program or from the command line. It has no dependency but the Zig standard library.

It is young: it answers analytical queries, among them all 22 queries of TPC-H and all 99 of TPC-DS, over tables in memory or in a database file. The columns that a query reads have to fit in memory.

## Try it

You need [Zig 0.16.0](https://ziglang.org/download/).

```sh
zig build -Doptimize=ReleaseFast
printf 'city,sold,price\nBern,3,1.50\nBasel,1,2.25\nBern,2,0.80\n' > sales.csv
./zig-out/bin/pintaildb -c "
  CREATE TABLE sales (city VARCHAR, sold BIGINT, price DECIMAL(10,2));
  COPY sales FROM 'sales.csv' (HEADER);
  SELECT city, count(*) AS n, sum(sold * price) AS revenue FROM sales GROUP BY city ORDER BY revenue DESC"
```

```text
city,n,revenue
Bern,2,6.10
Basel,1,2.25
```

## What works

- `CREATE TABLE` with integer types, `DECIMAL` up to 18 digits, `DOUBLE`, `BOOLEAN`, `DATE`, `TIMESTAMP` and `VARCHAR`, with `NULL` and `NOT NULL`
- `COPY ... FROM` a CSV file, with `HEADER` and `DELIMITER`, and quoted fields
- `SELECT ... FROM 'file.csv'` and `read_csv`, which find out the format and the types
- `SELECT` with inner, left, right and full joins, subqueries (`IN`, `EXISTS`, scalar and correlated ones), `WITH`, `WITH RECURSIVE`, `GROUP BY`, `ROLLUP`, `CUBE`, `GROUPING SETS`, `HAVING`, `DISTINCT`, `ORDER BY`, `LIMIT`, `UNION`, `INTERSECT` and `EXCEPT`
- Window functions with frames, named windows, and `QUALIFY`
- `INSERT`, `UPDATE`, `DELETE`, `CREATE TABLE AS`, `DROP TABLE`, `VALUES`, and `SET threads`
- `COPY ... TO` a CSV file, on all threads
- A database in one file, with `ATTACH` or `--database`. Each statement is written completely or not at all, and checksums find damage
- `EXPLAIN ANALYZE`, `SHOW TABLES` and `DESCRIBE`
- `CASE`, `LIKE`, `IN`, `BETWEEN`, `CAST`, `TRY_CAST`, `||`, `replace`, `coalesce`, `nullif`, `if`, `substring`, `upper`, `lower`, `trim`, `length`, `abs`, `round`, `floor`, `sqrt`, `power`, `ln`, `greatest`, `least`, `extract`, and the aggregates `count`, `sum`, `avg`, `min`, `max`, `stddev` and `variance`

Not yet: transactions, Parquet, and compression of texts in the database file. What is not supported gives an error, and so does arithmetic that overflows. [Limits](docs/reference/limits.mdx) has the full list, with the differences from DuckDB.

## Use it from Zig

```sh
zig fetch --save git+https://github.com/dbrrt/pintaildb
```

Import the module `pintaildb` in your `build.zig`, then run statements one by one:

```zig
var db: pintaildb.Database = .{ .gpa = gpa, .io = io, .threads = 4 };
defer db.deinit();

var parser = try db.parser(arena, "CREATE TABLE ...; COPY ...; SELECT ...");
while (try parser.next()) |statement| {
    const result = try db.execute(arena, statement) orelse continue;
    try result.writeCsv(writer);
}
```

After `error.Sql`, `db.diag.message` says what went wrong. [The guide](docs/zig.mdx) has a complete program.

## Benchmark

pintaildb 1ec4a38 against DuckDB 2.0.1, on TPC-H data (scale factor 1) in memory. Times are in milliseconds, and lower is better. "Won" means that the whole 95% confidence interval is below 1.

All 22 TPC-H queries, unchanged, on all 8 tables:

| Measured | Threads | pintaildb | DuckDB | pintaildb / DuckDB (95% interval) | |
| --- | ---: | ---: | ---: | ---: | --- |
| TPC-H Q1 | 1 | 72.8 | 209.0 | 0.35 (0.32 to 0.43) | won |
| TPC-H Q1 | 8 | 19.9 | 42.5 | 0.47 (0.44 to 0.48) | won |
| TPC-H Q2 | 1 | 6.9 | 12.5 | 0.55 (0.46 to 0.61) | won |
| TPC-H Q2 | 8 | 5.4 | 11.9 | 0.45 (0.40 to 0.50) | won |
| TPC-H Q3 | 1 | 25.0 | 43.9 | 0.57 (0.53 to 0.69) | won |
| TPC-H Q3 | 8 | 10.7 | 21.6 | 0.49 (0.43 to 0.54) | won |
| TPC-H Q4 | 1 | 16.7 | 40.6 | 0.41 (0.39 to 0.49) | won |
| TPC-H Q4 | 8 | 9.3 | 15.3 | 0.61 (0.54 to 0.63) | won |
| TPC-H Q5 | 1 | 34.8 | 46.1 | 0.75 (0.67 to 0.86) | won |
| TPC-H Q5 | 8 | 13.0 | 21.3 | 0.61 (0.58 to 0.66) | won |
| TPC-H Q6 | 1 | 5.1 | 22.3 | 0.23 (0.22 to 0.25) | won |
| TPC-H Q6 | 8 | 1.6 | 6.8 | 0.23 (0.21 to 0.24) | won |
| TPC-H Q7 | 1 | 34.9 | 49.0 | 0.71 (0.68 to 0.80) | won |
| TPC-H Q7 | 8 | 12.3 | 23.4 | 0.52 (0.49 to 0.55) | won |
| TPC-H Q8 | 1 | 22.3 | 40.4 | 0.55 (0.54 to 0.64) | won |
| TPC-H Q8 | 8 | 9.1 | 20.0 | 0.46 (0.42 to 0.48) | won |
| TPC-H Q9 | 1 | 75.1 | 148.9 | 0.50 (0.48 to 0.55) | won |
| TPC-H Q9 | 8 | 30.2 | 60.7 | 0.50 (0.47 to 0.53) | won |
| TPC-H Q10 | 1 | 34.2 | 120.2 | 0.28 (0.27 to 0.35) | won |
| TPC-H Q10 | 8 | 13.8 | 51.0 | 0.27 (0.25 to 0.37) | won |
| TPC-H Q11 | 1 | 7.3 | 9.5 | 0.76 (0.70 to 0.81) | won |
| TPC-H Q11 | 8 | 4.4 | 9.1 | 0.48 (0.45 to 0.54) | won |
| TPC-H Q12 | 1 | 27.1 | 52.0 | 0.52 (0.51 to 0.56) | won |
| TPC-H Q12 | 8 | 8.8 | 19.1 | 0.46 (0.43 to 0.50) | won |
| TPC-H Q13 | 1 | 48.4 | 116.5 | 0.42 (0.40 to 0.43) | won |
| TPC-H Q13 | 8 | 21.3 | 56.0 | 0.38 (0.35 to 0.39) | won |
| TPC-H Q14 | 1 | 8.5 | 27.8 | 0.30 (0.30 to 0.31) | won |
| TPC-H Q14 | 8 | 5.7 | 18.2 | 0.31 (0.28 to 0.34) | won |
| TPC-H Q15 | 1 | 6.3 | 23.6 | 0.27 (0.26 to 0.27) | won |
| TPC-H Q15 | 8 | 2.7 | 11.3 | 0.24 (0.22 to 0.25) | won |
| TPC-H Q16 | 1 | 18.4 | 41.4 | 0.44 (0.41 to 0.47) | won |
| TPC-H Q16 | 8 | 14.2 | 38.0 | 0.38 (0.35 to 0.40) | won |
| TPC-H Q17 | 1 | 22.2 | 45.1 | 0.49 (0.45 to 0.53) | won |
| TPC-H Q17 | 8 | 9.8 | 20.1 | 0.49 (0.45 to 0.53) | won |
| TPC-H Q18 | 1 | 90.7 | 172.8 | 0.52 (0.50 to 0.57) | won |
| TPC-H Q18 | 8 | 39.4 | 48.9 | 0.80 (0.73 to 0.89) | won |
| TPC-H Q19 | 1 | 20.8 | 92.2 | 0.23 (0.21 to 0.25) | won |
| TPC-H Q19 | 8 | 6.0 | 37.1 | 0.16 (0.15 to 0.17) | won |
| TPC-H Q20 | 1 | 18.1 | 44.5 | 0.41 (0.39 to 0.45) | won |
| TPC-H Q20 | 8 | 8.5 | 20.9 | 0.41 (0.38 to 0.43) | won |
| TPC-H Q21 | 1 | 81.4 | 121.3 | 0.67 (0.66 to 0.72) | won |
| TPC-H Q21 | 8 | 37.9 | 47.5 | 0.80 (0.76 to 0.85) | won |
| TPC-H Q22 | 1 | 12.0 | 26.7 | 0.45 (0.44 to 0.48) | won |
| TPC-H Q22 | 8 | 15.0 | 31.2 | 0.48 (0.44 to 0.56) | won |
| Load the CSV | 1 | 3883.3 | 5993.5 | 0.65 (0.60 to 0.74) | won |
| Load the CSV | 8 | 983.8 | 2575.6 | 0.38 (0.29 to 0.51) | won |
| Peak memory, MB | 1 | 1206.3 | 1720.3 | 0.70 (0.69 to 0.79) | won |
| Peak memory, MB | 8 | 1343.9 | 1811.7 | 0.74 (0.73 to 0.78) | won |

Six smaller queries on `lineitem` alone:

| Measured | Threads | pintaildb | DuckDB | pintaildb / DuckDB (95% interval) | |
| --- | ---: | ---: | ---: | ---: | --- |
| TPC-H Q1: 8 aggregates, 4 groups | 1 | 68.3 | 185.9 | 0.37 (0.36 to 0.39) | won |
| TPC-H Q1: 8 aggregates, 4 groups | 8 | 16.4 | 48.8 | 0.34 (0.30 to 0.45) | won |
| TPC-H Q6: selective filter, 1 sum | 1 | 4.9 | 21.4 | 0.23 (0.22 to 0.23) | won |
| TPC-H Q6: selective filter, 1 sum | 8 | 1.6 | 7.4 | 0.21 (0.18 to 0.25) | won |
| Full scan: count, sum, min, max | 1 | 1.0 | 7.8 | 0.14 (0.13 to 0.15) | won |
| Full scan: count, sum, min, max | 8 | 0.5 | 3.2 | 0.15 (0.13 to 0.18) | won |
| Group by l_partkey | 1 | 39.9 | 126.8 | 0.32 (0.29 to 0.33) | won |
| Group by l_partkey | 8 | 16.9 | 84.1 | 0.20 (0.17 to 0.23) | won |
| Group by l_orderkey | 1 | 72.7 | 145.1 | 0.50 (0.49 to 0.56) | won |
| Group by l_orderkey | 8 | 28.3 | 40.2 | 0.70 (0.64 to 0.76) | won |
| Group by l_partkey, l_shipdate | 1 | 278.1 | 562.7 | 0.49 (0.48 to 0.52) | won |
| Group by l_partkey, l_shipdate | 8 | 100.5 | 143.2 | 0.70 (0.65 to 0.73) | won |
| Load the CSV | 1 | 1208.7 | 2099.6 | 0.58 (0.56 to 0.59) | won |
| Load the CSV | 8 | 299.1 | 606.3 | 0.49 (0.39 to 0.78) | won |
| Peak memory, MB | 1 | 405.7 | 1097.8 | 0.37 (0.30 to 0.38) | won |
| Peak memory, MB | 8 | 434.8 | 1129.3 | 0.39 (0.32 to 0.43) | won |

How to read these numbers:

- They are provisional. They were measured on 2026-12-26 on a laptop (Intel Core Ultra 7 165H, Linux) on which other programs used up to 10% of the processor.
- TPC-H is one benchmark, with short strings and evenly spread data. Nothing here measures data that does not fit in memory. `bench/store.py` measures database files.
- Both programs load the same CSV files (for the smaller queries only 9 of the 16 `lineitem` columns) and run the same SQL. The script stops if any result differs. Memory is the peak of the whole script.

To run it yourself, with [uv](https://docs.astral.sh/uv/) installed:

```sh
uv run bench/run.py                              # against DuckDB
uv run bench/run.py --suite tpch                 # all 22 TPC-H queries
uv run bench/run.py --suite tpcds                # all 99 TPC-DS queries
uv run bench/run.py --against path/to/pintaildb  # against another build
uv run bench/store.py                            # database files: write, open, change, size
```

## Documentation

The documentation is in [`docs/`](docs), as a site built with [OpenMint](https://github.com/dbrrt/openmint):

- [Quickstart](docs/quickstart.mdx)
- Reference: [tables and CSV](docs/reference/tables.mdx), [`SELECT`](docs/reference/select.mdx), [expressions and functions](docs/reference/expressions.mdx), [data types](docs/reference/types.mdx), [command line](docs/reference/cli.mdx)
- [How it works](docs/project/internals.mdx)

To read it as a site on <http://localhost:3000>, install `omint` and run:

```sh
omint dev docs
```

The home page is in [`site/`](site), plain HTML and CSS. A push to `main` publishes both to GitHub Pages.

## Development

```sh
zig build test
uv run bench/tpch.py --sf 0.01   # the results of all TPC-H queries equal those of DuckDB
uv run bench/tpch.py --suite tpcds --sf 0.01   # and of all TPC-DS queries
uv run test/compare.py           # so do those of random queries over tables full of NULL
```

The principles of the project are in its [constitution](.specify/memory/constitution.md). Features are built with [Spec Kit](https://github.com/github/spec-kit); the files in `specs/` stay local.
