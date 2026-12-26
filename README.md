<p align="center"><img src="docs/logo.svg" alt="" width="80" height="80" /></p>

<h1 align="center">Analytical SQL in pure Zig</h1>

An alternative to DuckDB that runs inside your program or from the command line, with no dependency but the Zig standard library.

<!-- metrics -->
<p align="center"><a href="#benchmark"><img src="docs/metrics.svg" alt="TPC-H against DuckDB 2.0.1, in memory, scale factor 1, 8 threads. Provisional: 2.3× faster on average, 22 of 22 queries faster, 2.6× faster CSV load, 26% less peak memory" width="760" /></a></p>
<!-- /metrics -->

It is young. It answers all 22 queries of TPC-H and all 99 of TPC-DS, over tables in memory or in a database file. The columns that a query reads have to fit in memory.

## Try it

You need [Zig 0.16.0](https://ziglang.org/download/).

```sh
printf 'city,sold,price\nBern,3,1.50\nBasel,1,2.25\nBern,2,0.80\n' > sales.csv
zig build run -Doptimize=ReleaseFast -- -c "
  SELECT city, count(*) AS n, sum(sold * price) AS revenue
  FROM 'sales.csv' GROUP BY city ORDER BY revenue DESC"
```

## What works

- Joins, subqueries, recursive `WITH`, `ROLLUP`, `CUBE`, set operations and window functions
- `CREATE TABLE`, `INSERT`, `UPDATE`, `DELETE`, and CSV in and out
- A database in one file: each statement is written completely or not at all, and checksums find damage

Not yet: transactions, Parquet, and compression of texts in the database file. What is not supported gives an error. [Limits](docs/reference/limits.mdx) has the full list.

## Use it from Zig

It is a module that you add to your build. [The guide](docs/zig.mdx) shows how, with a complete program.

## Benchmark

<a href="docs/project/benchmark.mdx"><img src="docs/benchmark.svg" alt="Bars with the time of each of the 22 TPC-H queries, next to that of DuckDB" width="760" /></a>

On TPC-H in memory (scale factor 1), each of the 22 queries takes 0.16 to 0.80 of the time of DuckDB 2.0.1, on 1 and on 8 threads. The average above is the geometric mean of the 22 ratios. These numbers are provisional, from a laptop in use. On TPC-DS, 3 of the 99 queries were slower than DuckDB and 12 were too close to call.

<details>
<summary>TPC-H in numbers</summary>

Milliseconds, and megabytes for peak memory. The DuckDB column after each thread count has its result on as many threads.

<!-- numbers -->
| Measured | 1 thread | DuckDB | 8 threads | DuckDB |
| --- | ---: | ---: | ---: | ---: |
| Q1 | 72.8 | 209.0 | 19.9 | 42.5 |
| Q2 | 6.9 | 12.5 | 5.4 | 11.9 |
| Q3 | 25.0 | 43.9 | 10.7 | 21.6 |
| Q4 | 16.7 | 40.6 | 9.3 | 15.3 |
| Q5 | 34.8 | 46.1 | 13.0 | 21.3 |
| Q6 | 5.1 | 22.3 | 1.6 | 6.8 |
| Q7 | 34.9 | 49.0 | 12.3 | 23.4 |
| Q8 | 22.3 | 40.4 | 9.1 | 20.0 |
| Q9 | 75.1 | 148.9 | 30.2 | 60.7 |
| Q10 | 34.2 | 120.2 | 13.8 | 51.0 |
| Q11 | 7.3 | 9.5 | 4.4 | 9.1 |
| Q12 | 27.1 | 52.0 | 8.8 | 19.1 |
| Q13 | 48.4 | 116.5 | 21.3 | 56.0 |
| Q14 | 8.5 | 27.8 | 5.7 | 18.2 |
| Q15 | 6.3 | 23.6 | 2.7 | 11.3 |
| Q16 | 18.4 | 41.4 | 14.2 | 38.0 |
| Q17 | 22.2 | 45.1 | 9.8 | 20.1 |
| Q18 | 90.7 | 172.8 | 39.4 | 48.9 |
| Q19 | 20.8 | 92.2 | 6.0 | 37.1 |
| Q20 | 18.1 | 44.5 | 8.5 | 20.9 |
| Q21 | 81.4 | 121.3 | 37.9 | 47.5 |
| Q22 | 12.0 | 26.7 | 15.0 | 31.2 |
| Load the CSV | 3883.3 | 5993.5 | 983.8 | 2575.6 |
| Peak memory, MB | 1206.3 | 1720.3 | 1343.9 | 1811.7 |
<!-- /numbers -->

</details>

[All results](docs/project/benchmark.mdx), and how to run them yourself.

## More

[Quickstart](docs/quickstart.mdx) · [`SELECT`](docs/reference/select.mdx) · [Data types](docs/reference/types.mdx) · [Command line](docs/reference/cli.mdx) · [How it works](docs/project/internals.mdx) · [Development](docs/project/development.mdx)
