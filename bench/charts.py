"""Writes the numbers of docs/project/benchmark.mdx to the README, the home page, docs/benchmark.svg and docs/metrics.svg.

    python3 bench/charts.py

Run it after every change of the table of all 22 queries on that page.
"""
import html, math, pathlib, re

ROOT = pathlib.Path(__file__).resolve().parent.parent


def read(page, heading):
    """(name, threads, ours, duckdb, ratio with its interval) of each row under the heading."""
    section = page.split(heading + "\n", 1)[1].split("\n## ", 1)[0]
    rows = [[c.strip() for c in line.strip("|").split("|")] for line in section.splitlines() if line.startswith("|")]
    return [(r[0], int(r[1]), r[2], r[3], r[4]) for r in rows[2:]]


def is_query(row):
    return not row[0].startswith(("Load", "Peak"))


def replace(path, text, marker="numbers"):
    old = path.read_text()
    new, n = re.subn(rf"(<!-- {marker} -->\n).*?([ ]*<!-- /{marker} -->)", lambda m: m[1] + text + m[2], old, flags=re.S)
    assert n == 1, f"{path} needs one pair of {marker} markers"
    path.write_text(new)


def total(rows):
    """Milliseconds of all queries on 8 threads, ours and those of DuckDB."""
    rows = [r for r in rows if is_query(r) and r[1] == 8]
    return sum(float(r[2]) for r in rows), sum(float(r[3]) for r in rows)


def site_rows(rows):
    out = ""
    for name, threads, ours, duck, _ in rows:
        if threads == 8 and not name.startswith("Peak"):
            out += (f'          <tr><th scope="row">{html.escape(name.removeprefix("TPC-H "))}</th>'
                    f"<td>{ours}</td><td>{duck}</td><td>{float(duck) / float(ours):.1f}×</td></tr>\n")
    return out


def site_race(rows, facts):
    times = total(rows)
    out = '    <dl class="race">\n'
    for css, name, ms in zip(("us", "duck"), ("scaupdb", "DuckDB"), times):
        out += (f'      <div class="{css}"><dt>{name}</dt><dd>{ms:.0f} ms</dd><dd class="bar" aria-hidden="true" style="--size: {ms / max(times):.1%}; --time: {ms:.0f}ms"></dd></div>\n')
    out += '    </dl>\n    <dl class="facts">\n'
    for number, label in facts:
        out += f"      <div><dt>{label}</dt><dd>{number}</dd></div>\n"
    return out + "    </dl>\n"


def readme_table(rows):
    by_name = {}
    for name, threads, ours, duck, _ in rows:
        by_name.setdefault(name, {})[threads] = (ours, duck)
    out = "| Measured | 1 thread | DuckDB | 8 threads | DuckDB |\n| --- | ---: | ---: | ---: | ---: |\n"
    for name, t in by_name.items():
        out += f"| {name.removeprefix('TPC-H ')} | {t[1][0]} | {t[1][1]} | {t[8][0]} | {t[8][1]} |\n"
    return out


def svg(rows, duckdb):
    """Two bars: all queries added up, ours and those of DuckDB."""
    times, width, left, full = total(rows), 760, 104, 540
    out = f'''<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {width} 172" font-family="system-ui, sans-serif" font-size="15">
  <title>All 22 TPC-H queries added up: {times[0]:.0f} ms, and {times[1]:.0f} ms for {duckdb}</title>
  <style>
    .bg {{ fill: #fff }} text {{ fill: #57524e }} .h {{ fill: #211915; font-weight: 650 }} .us {{ fill: #9a4a1f }} .duck {{ fill: #0f70a2 }}
    @media (prefers-color-scheme: dark) {{
      .bg {{ fill: #1e2224 }} text {{ fill: #aab0b2 }} .h {{ fill: #eef0f0 }} .us {{ fill: #cf7a45 }} .duck {{ fill: #3e93c0 }}
    }}
  </style>
  <rect class="bg" width="{width}" height="172" rx="10"/>
  <text class="h" x="24" y="38">All 22 TPC-H queries on 8 threads. Shorter is better.</text>
'''
    for css, name, ms, y in zip(("us", "duck"), ("scaupdb", "DuckDB"), times, (62, 108)):
        bar = full * ms / max(times)
        out += (f'  <text x="24" y="{y + 21}">{name}</text><rect class="{css}" x="{left}" y="{y}" width="{bar:.0f}" height="32" rx="4"/>'
                f'<text class="h" x="{left + bar + 12:.0f}" y="{y + 21}">{ms:.0f} ms</text>\n')
    return out + "</svg>\n"


def metrics(rows):
    """(number, what it says) of the results to show large, all on 8 threads."""
    ratio = {r[0]: float(r[2]) / float(r[3]) for r in rows if r[1] == 8}
    queries = [ratio[r[0]] for r in rows if is_query(r) and r[1] == 8]
    mean = math.exp(sum(map(math.log, queries)) / len(queries))
    return [(f"{1 / mean:.1f}×", "faster on average"),
            (f"{sum(q < 1 for q in queries)} of {len(queries)}", "queries faster"),
            (f"{1 / ratio['Load the CSV']:.1f}×", "faster CSV load"),
            (f"{1 - ratio['Peak memory, MB']:.0%}", "less peak memory")]


def metrics_svg(items, note):
    width, height = 760, 148
    out = f'''<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {width} {height}" font-family="system-ui, sans-serif" text-anchor="middle">
  <title>{note}</title>
  <style>
    .bg {{ fill: #fff }} text {{ fill: #57524e; font-size: 15px }} .n {{ fill: #9a4a1f; font-size: 44px; font-weight: 700 }} .s {{ font-size: 12px }}
    @media (prefers-color-scheme: dark) {{ .bg {{ fill: #1e2224 }} text {{ fill: #aab0b2 }} .n {{ fill: #cf7a45 }} }}
  </style>
  <rect class="bg" width="{width}" height="{height}" rx="10"/>
'''
    for i, (number, label) in enumerate(items):
        x = width * (2 * i + 1) / (2 * len(items))
        out += f'  <text class="n" x="{x:g}" y="60">{number}</text><text x="{x:g}" y="86">{label}</text>\n'
    return out + f'  <text class="s" x="{width // 2}" y="126">{note}</text>\n</svg>\n'


def readme_metrics(items, note):
    alt = f"{note}: " + ", ".join(f"{number} {label}" for number, label in items)
    return f'<p align="center"><a href="#-benchmark"><img src="docs/metrics.svg" alt="{alt}" width="760" /></a></p>\n'


if __name__ == "__main__":
    page = (ROOT / "docs/project/benchmark.mdx").read_text()
    rows = read(page, "## All 22 TPC-H queries")
    duckdb = re.search(r"DuckDB [0-9.]+[0-9]", page)[0]
    big = metrics(rows)
    replace(ROOT / "site/src/components/Benchmark.astro", site_rows(rows))
    replace(ROOT / "site/src/components/Benchmark.astro", site_race(rows, big[1:]), "race")  # the bars stand for the first
    replace(ROOT / "README.md", readme_table(rows))
    (ROOT / "docs/benchmark.svg").write_text(svg(rows, duckdb))
    note = f"TPC-H against {duckdb}, in memory, scale factor 1, 8 threads. Provisional"
    replace(ROOT / "README.md", readme_metrics(big, note), "metrics")
    (ROOT / "docs/metrics.svg").write_text(metrics_svg(big, note))
