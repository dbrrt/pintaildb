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

It is young: it answers analytical queries over tables in memory, among them all 22 queries of TPC-H, and does not store anything on disk yet.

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

- `CREATE TABLE` with integer types, `DECIMAL` up to 18 digits, `DOUBLE`, `BOOLEAN`, `DATE` and `VARCHAR`, with `NULL` and `NOT NULL`
- `COPY ... FROM` a CSV file, with `HEADER` and `DELIMITER`, and quoted fields
- `SELECT` with inner and left joins, subqueries (`IN`, `EXISTS`, scalar and correlated ones), `WITH`, `GROUP BY`, `HAVING`, `DISTINCT`, `ORDER BY`, `LIMIT`, `UNION`, `INTERSECT` and `EXCEPT`
- `INSERT`, `CREATE TABLE AS`, `VALUES`, and `SET threads`
- `CASE`, `LIKE`, `IN`, `BETWEEN`, `CAST`, `||`, `coalesce`, `nullif`, `if`, `substring`, `upper`, `lower`, `trim`, `length`, `abs`, `round`, `extract`, and the aggregates `count`, `sum`, `avg`, `min` and `max`

Not yet: right and full joins, window functions, `UPDATE` and `DELETE`, timestamps, Parquet, and storage on disk. What is not supported gives an error, and so does arithmetic that overflows. [Limits](docs/reference/limits.mdx) has the full list, with the differences from DuckDB.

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

pintaildb a7c7a29 against DuckDB 2.0.1, on TPC-H data (scale factor 1) in memory. Lower is better. "Won" means that the whole 95% confidence interval is below 1, "open" that it is above, and "tie" that the measurement cannot tell.

All 22 TPC-H queries, unchanged, on all 8 tables:

| Measured | Threads | pintaildb | DuckDB | pintaildb / DuckDB (95% interval) | |
| --- | ---: | ---: | ---: | ---: | --- |
| TPC-H Q1 | 1 | 132.7 | 580.4 | 0.23 (0.18 to 0.32) | won |
| TPC-H Q1 | 8 | 49.6 | 134.0 | 0.37 (0.30 to 0.50) | won |
| TPC-H Q2 | 1 | 9.2 | 37.2 | 0.25 (0.18 to 0.33) | won |
| TPC-H Q2 | 8 | 28.2 | 40.9 | 0.69 (0.50 to 0.87) | won |
| TPC-H Q3 | 1 | 47.1 | 144.0 | 0.33 (0.24 to 0.72) | won |
| TPC-H Q3 | 8 | 27.6 | 69.2 | 0.40 (0.27 to 0.57) | won |
| TPC-H Q4 | 1 | 43.5 | 126.8 | 0.34 (0.17 to 0.56) | won |
| TPC-H Q4 | 8 | 20.1 | 65.0 | 0.31 (0.21 to 0.38) | won |
| TPC-H Q5 | 1 | 94.4 | 157.3 | 0.60 (0.27 to 1.12) | tie |
| TPC-H Q5 | 8 | 31.5 | 64.5 | 0.49 (0.21 to 0.59) | won |
| TPC-H Q6 | 1 | 12.3 | 63.9 | 0.19 (0.09 to 0.44) | won |
| TPC-H Q6 | 8 | 4.6 | 19.8 | 0.23 (0.16 to 0.35) | won |
| TPC-H Q7 | 1 | 97.0 | 148.5 | 0.65 (0.26 to 1.55) | tie |
| TPC-H Q7 | 8 | 38.6 | 75.9 | 0.51 (0.28 to 0.69) | won |
| TPC-H Q8 | 1 | 62.6 | 116.0 | 0.54 (0.19 to 1.44) | tie |
| TPC-H Q8 | 8 | 28.9 | 71.5 | 0.40 (0.23 to 0.64) | won |
| TPC-H Q9 | 1 | 209.7 | 409.8 | 0.51 (0.20 to 1.05) | tie |
| TPC-H Q9 | 8 | 101.9 | 141.5 | 0.72 (0.41 to 1.25) | tie |
| TPC-H Q10 | 1 | 109.1 | 298.1 | 0.37 (0.15 to 0.57) | won |
| TPC-H Q10 | 8 | 74.0 | 121.9 | 0.61 (0.22 to 0.79) | won |
| TPC-H Q11 | 1 | 20.7 | 25.3 | 0.82 (0.40 to 1.22) | tie |
| TPC-H Q11 | 8 | 34.2 | 29.5 | 1.16 (0.61 to 2.46) | tie |
| TPC-H Q12 | 1 | 77.0 | 128.8 | 0.60 (0.27 to 1.04) | tie |
| TPC-H Q12 | 8 | 31.2 | 52.3 | 0.60 (0.33 to 1.02) | tie |
| TPC-H Q13 | 1 | 378.5 | 243.4 | 1.56 (0.56 to 2.42) | tie |
| TPC-H Q13 | 8 | 181.7 | 142.3 | 1.28 (0.86 to 2.05) | tie |
| TPC-H Q14 | 1 | 23.3 | 50.9 | 0.46 (0.15 to 0.82) | won |
| TPC-H Q14 | 8 | 17.6 | 58.2 | 0.30 (0.21 to 0.64) | won |
| TPC-H Q15 | 1 | 15.9 | 41.6 | 0.38 (0.16 to 0.66) | won |
| TPC-H Q15 | 8 | 9.9 | 33.6 | 0.29 (0.17 to 0.48) | won |
| TPC-H Q16 | 1 | 73.2 | 75.1 | 0.98 (0.29 to 2.02) | tie |
| TPC-H Q16 | 8 | 104.5 | 103.5 | 1.01 (0.59 to 1.50) | tie |
| TPC-H Q17 | 1 | 59.9 | 71.5 | 0.84 (0.36 to 1.53) | tie |
| TPC-H Q17 | 8 | 35.3 | 57.0 | 0.62 (0.29 to 1.14) | tie |
| TPC-H Q18 | 1 | 301.5 | 372.3 | 0.81 (0.46 to 1.37) | tie |
| TPC-H Q18 | 8 | 161.6 | 130.6 | 1.24 (0.55 to 2.03) | tie |
| TPC-H Q19 | 1 | 60.6 | 258.2 | 0.23 (0.06 to 0.59) | won |
| TPC-H Q19 | 8 | 21.4 | 92.1 | 0.23 (0.10 to 0.56) | won |
| TPC-H Q20 | 1 | 53.5 | 145.1 | 0.37 (0.12 to 1.17) | tie |
| TPC-H Q20 | 8 | 30.5 | 49.2 | 0.62 (0.26 to 1.03) | tie |
| TPC-H Q21 | 1 | 246.5 | 305.0 | 0.81 (0.29 to 1.72) | tie |
| TPC-H Q21 | 8 | 145.0 | 106.3 | 1.36 (0.63 to 2.47) | tie |
| TPC-H Q22 | 1 | 33.5 | 75.6 | 0.44 (0.17 to 1.03) | tie |
| TPC-H Q22 | 8 | 41.4 | 62.4 | 0.66 (0.41 to 0.94) | won |
| Load the CSV | 1 | 7102.5 | 14133.0 | 0.50 (0.38 to 0.74) | too few runs |
| Load the CSV | 8 | 3449.5 | 7883.2 | 0.44 (0.28 to 0.62) | too few runs |
| Peak memory, MB | 1 | 1250.7 | 1836.0 | 0.68 (0.68 to 0.68) | too few runs |
| Peak memory, MB | 8 | 1380.6 | 2019.1 | 0.68 (0.67 to 0.70) | too few runs |

Six smaller queries on `lineitem` alone:

| Measured | Threads | pintaildb | DuckDB | pintaildb / DuckDB (95% interval) | |
| --- | ---: | ---: | ---: | ---: | --- |
| TPC-H Q1: 8 aggregates, 4 groups | 1 | 83.4 | 313.6 | 0.27 (0.25 to 0.90) | won |
| TPC-H Q1: 8 aggregates, 4 groups | 8 | 26.7 | 84.2 | 0.32 (0.30 to 0.36) | won |
| TPC-H Q6: selective filter, 1 sum | 1 | 5.8 | 32.5 | 0.18 (0.10 to 0.54) | won |
| TPC-H Q6: selective filter, 1 sum | 8 | 2.4 | 11.0 | 0.22 (0.20 to 0.24) | won |
| Full scan: count, sum, min, max | 1 | 1.3 | 11.6 | 0.11 (0.05 to 0.45) | won |
| Full scan: count, sum, min, max | 8 | 0.9 | 4.9 | 0.19 (0.16 to 0.20) | won |
| Group by l_partkey | 1 | 40.9 | 213.0 | 0.19 (0.16 to 0.76) | won |
| Group by l_partkey | 8 | 28.8 | 136.4 | 0.21 (0.18 to 0.23) | won |
| Group by l_orderkey | 1 | 92.1 | 201.7 | 0.46 (0.36 to 1.43) | tie |
| Group by l_orderkey | 8 | 40.2 | 65.5 | 0.61 (0.55 to 0.77) | won |
| Group by l_partkey, l_shipdate | 1 | 425.7 | 702.2 | 0.61 (0.47 to 2.11) | tie |
| Group by l_partkey, l_shipdate | 8 | 180.7 | 231.6 | 0.78 (0.70 to 0.81) | won |
| Load the CSV | 1 | 1866.1 | 4295.8 | 0.43 (0.22 to 1.34) | tie |
| Load the CSV | 8 | 498.9 | 1009.7 | 0.49 (0.45 to 0.67) | won |
| Peak memory, MB | 1 | 509.2 | 1272.8 | 0.40 (0.40 to 0.41) | won |
| Peak memory, MB | 8 | 532.5 | 1024.0 | 0.52 (0.51 to 0.56) | won |

How to read these numbers:

- They are provisional. They were measured on 2026-12-26 on a laptop (Intel Core Ultra 7 165H, Linux) that was busy with other programs.
- The machine was so busy that half of the TPC-H cells cannot be decided. In some of them, such as Q13, Q18 and Q21 on 8 threads, DuckDB had the better median.
- TPC-H is one benchmark, with short strings and evenly spread data. Nothing here measures storage on disk, or data that does not fit in memory.
- Both programs load the same CSV files (for the smaller queries only 9 of the 16 `lineitem` columns) and run the same SQL. The script stops if any result differs. Memory is the peak of the whole script.

To run it yourself, with [uv](https://docs.astral.sh/uv/) installed:

```sh
uv run bench/run.py                              # against DuckDB
uv run bench/run.py --suite tpch                 # all 22 TPC-H queries
uv run bench/run.py --against path/to/pintaildb  # against another build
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
uv run test/compare.py           # so do those of random queries over tables full of NULL
```

The principles of the project are in its [constitution](.specify/memory/constitution.md). Features are built with [Spec Kit](https://github.com/github/spec-kit); the files in `specs/` stay local.
