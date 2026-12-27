<p align="center"><img src="docs/logo.svg" alt="" width="112" height="112" /></p>

<h1 align="center">scaupdb</h1>

<p align="center"><b>Analytical SQL in pure Zig. Faster than DuckDB on every TPC-H query.</b></p>

<p align="center">
  <a href="#-try-it-in-a-minute"><b>🚀 Try it</b></a> ·
  <a href="https://dbrrt.github.io/scaupdb/play/"><b>▶ Playground</b></a> ·
  <a href="https://dbrrt.github.io/scaupdb/#benchmark"><b>🏁 Watch the race</b></a> ·
  <a href="https://dbrrt.github.io/scaupdb/docs/"><b>📖 Docs</b></a> ·
  <a href="https://github.com/dbrrt/scaupdb/issues"><b>💬 Feedback</b></a>
</p>

<!-- metrics -->
<p align="center"><a href="#-benchmark"><img src="docs/metrics.svg" alt="TPC-H against DuckDB 2.0.1, in memory, scale factor 1, 8 threads. Provisional: 2.3× faster on average, 22 of 22 queries faster, 2.6× faster CSV load, 26% less peak memory" width="760" /></a></p>
<!-- /metrics -->

## 👋 Meet scaupdb

Point it at a CSV file, ask a question in SQL, and get the answer in milliseconds. scaupdb is an alternative to DuckDB that runs inside your program or from the command line. There is no server to start, no C library to link, and no dependency but the Zig standard library.

## ✨ Why you'll like it

- ⚡ **Fast.** Ahead of DuckDB on all 22 TPC-H queries, on 1 and on 8 threads.
- 🦎 **Zig all the way down.** One `zig build` makes the program and the library.
- 📄 **Files are tables.** Write `FROM 'sales.csv'` or `FROM 'sales.parquet'`, with nothing to import first.
- 🧠 **Real SQL.** Joins, subqueries, recursive `WITH`, `ROLLUP`, `CUBE`, set operations, window functions, `PIVOT`, `ASOF JOIN` and regular expressions. It answers all 22 queries of TPC-H and all 99 of TPC-DS.
- 💾 **One file, safe writes.** Each statement is written completely or not at all, and checksums find damage.
- 🎯 **No guesses.** What is not supported gives an error instead of a wrong answer.

## 🚀 Try it in a minute

You need [Zig 0.16.0](https://ziglang.org/download/). In a clone of this repository:

```sh
printf 'city,sold,price\nBern,3,1.50\nBasel,1,2.25\nBern,2,0.80\n' > sales.csv
zig build run -Doptimize=ReleaseFast -- -c "
  SELECT city, count(*) AS n, sum(sold * price) AS revenue
  FROM 'sales.csv' GROUP BY city ORDER BY revenue DESC"
```

**Building in Zig?** Add it to your project, then follow [the guide](docs/zig.mdx), which has a complete program:

```sh
zig fetch --save git+https://github.com/dbrrt/scaupdb
```

## 🏁 Benchmark

<a href="https://dbrrt.github.io/scaupdb/#benchmark"><img src="docs/benchmark.svg" alt="Two bars with the time of all 22 TPC-H queries added up, for scaupdb and DuckDB" width="760" /></a>

On TPC-H in memory (scale factor 1), each query takes 0.16 to 0.80 of the time of DuckDB 2.0.1, on 1 and on 8 threads. The average at the top is the geometric mean of the 22 ratios. These numbers are provisional, from a laptop in use.

On TPC-DS it is not ahead everywhere yet: 84 of the 99 queries were faster, 12 were too close to call and 3 were slower.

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

## 🛠️ What's still missing

scaupdb is young, at version 0.0.1. Good to know before you start:

- The columns that a query reads have to fit in memory
- No transactions yet
- Parquet files can be read, but not written, and reading them is still slower than in DuckDB
- Texts in the database file are not compressed yet

[Limits](docs/reference/limits.mdx) has the full list.

## 💬 Tell us what you think

Try it on your own data. If a query fails, is slow, or differs from DuckDB, [open an issue](https://github.com/dbrrt/scaupdb/issues). And if you like where this is going, a ⭐ helps others find it.

<p align="center"><a href="docs/quickstart.mdx">Quickstart</a> · <a href="docs/reference/select.mdx">SELECT</a> · <a href="docs/reference/types.mdx">Data types</a> · <a href="docs/reference/cli.mdx">Command line</a> · <a href="docs/project/internals.mdx">How it works</a> · <a href="docs/project/development.mdx">Development</a></p>
