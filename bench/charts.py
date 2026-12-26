"""Writes the numbers of docs/project/benchmark.mdx to the README, the home page and docs/benchmark.svg.

    python3 bench/charts.py

Run it after every change of the two TPC-H tables on that page.
"""
import html, pathlib, re

ROOT = pathlib.Path(__file__).resolve().parent.parent
SUITES = {"tpch": "## All 22 TPC-H queries", "lineitem": "## Six queries on lineitem"}


def read(page, heading):
    """(name, threads, ours, duckdb, ratio with its interval) of each row under the heading."""
    section = page.split(heading + "\n", 1)[1].split("\n## ", 1)[0]
    rows = [[c.strip() for c in line.strip("|").split("|")] for line in section.splitlines() if line.startswith("|")]
    return [(r[0], int(r[1]), r[2], r[3], r[4]) for r in rows[2:]]


def is_query(row):
    return not row[0].startswith(("Load", "Peak"))


def replace(path, text):
    old = path.read_text()
    new, n = re.subn(r"(<!-- numbers -->\n).*?([ ]*<!-- /numbers -->)", lambda m: m[1] + text + m[2], old, flags=re.S)
    assert n == 1, f"{path} needs one pair of markers"
    path.write_text(new)


def site_rows(suites):
    out = ""
    for suite, rows in suites.items():
        for row in rows:
            name, threads, ours, duck, ratio = row
            kind = "query" if is_query(row) else "other"
            out += (f'            <tr data-suite="{suite}" data-threads="{threads}" data-kind="{kind}"><th scope="row">{html.escape(name)}</th>'
                    f"<td>{threads}</td><td>{ours}</td><td>{duck}</td><td>{ratio}</td></tr>\n")
    return out


def readme_table(rows):
    by_name = {}
    for name, threads, ours, duck, _ in rows:
        by_name.setdefault(name, {})[threads] = (ours, duck)
    out = "| Measured | 1 thread | DuckDB | 8 threads | DuckDB |\n| --- | ---: | ---: | ---: | ---: |\n"
    for name, t in by_name.items():
        out += f"| {name.removeprefix('TPC-H ')} | {t[1][0]} | {t[1][1]} | {t[8][0]} | {t[8][1]} |\n"
    return out


def svg(rows):
    """A chart whose bars all start together and grow at the speed of the queries, slowed down."""
    rows = [r for r in rows if is_query(r) and r[1] == 8]
    slow, left, top, step, scale = 50, 56, 84, 21, 10.0  # scale: pixels per millisecond
    longest = max(float(r[3]) for r in rows)
    width, bottom = 760, top + step * len(rows)
    out = f'''<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {width} {bottom + 34}" font-family="system-ui, sans-serif" font-size="12">
  <title>Times of the 22 TPC-H queries on 8 threads, next to those of DuckDB</title>
  <style>
    .bg {{ fill: #fff }} text {{ fill: #57524e }} .h {{ fill: #211915; font-size: 16px; font-weight: 650 }}
    .g {{ stroke: #e3e6e7 }} .us {{ fill: #9a4a1f }} .duck {{ fill: #0f70a2 }}
    @media (prefers-color-scheme: dark) {{
      .bg {{ fill: #1e2224 }} text {{ fill: #aab0b2 }} .h {{ fill: #eef0f0 }}
      .g {{ stroke: #373d40 }} .us {{ fill: #cf7a45 }} .duck {{ fill: #3e93c0 }}
    }}
    @media (prefers-reduced-motion: no-preference) {{
      .run {{ animation: run {longest * slow / 1000:.2f}s linear .6s backwards }}
      @keyframes run {{ from {{ transform: translateX(-{longest * scale:.0f}px) }} }}
    }}
  </style>
  <rect class="bg" width="{width}" height="{bottom + 34}" rx="10"/>
  <text class="h" x="20" y="32">TPC-H, 22 queries on 8 threads</text>
  <rect class="us" x="20" y="47" width="12" height="12" rx="3"/><text x="38" y="57">Ours</text>
  <rect class="duck" x="84" y="47" width="12" height="12" rx="3"/><text x="102" y="57">DuckDB</text>
  <text x="{width - 20}" y="57" text-anchor="end">Milliseconds, shorter is better. Replayed {slow} times slower.</text>
'''
    for ms in range(0, int(longest) + 1, 10):
        x = left + ms * scale
        out += f'  <path class="g" d="M{x:g} {top - 6}V{bottom}"/><text x="{x:g}" y="{bottom + 18}" text-anchor="middle">{ms}</text>\n'
    bars = ""
    for i, (name, _, ours, duck, _) in enumerate(rows):
        y = top + i * step
        out += f'  <text x="{left - 8}" y="{y + 12}" text-anchor="end">{name.removeprefix("TPC-H ")}</text>\n'
        for css, ms, dy in (("us", ours, 0), ("duck", duck, 8)):
            bars += f'<rect class="{css}" x="{left}" y="{y + dy}" width="{float(ms) * scale:.0f}" height="7" rx="2"/>'
    # One edge moves over all bars, so that each stops when its query is done.
    out += f'  <clipPath id="c"><rect class="run" x="{left}" y="0" width="{longest * scale:.0f}" height="{bottom}"/></clipPath>\n'
    return out + f'  <g clip-path="url(#c)">{bars}</g>\n</svg>\n'


if __name__ == "__main__":
    page = (ROOT / "docs/project/benchmark.mdx").read_text()
    suites = {name: read(page, heading) for name, heading in SUITES.items()}
    replace(ROOT / "site/index.html", site_rows(suites))
    replace(ROOT / "README.md", readme_table(suites["tpch"]))
    (ROOT / "docs/benchmark.svg").write_text(svg(suites["tpch"]))
