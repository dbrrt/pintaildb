# /// script
# requires-python = ">=3.10"
# dependencies = ["duckdb==2.0.1"]
# ///
"""Runs the exit tests of the waves in test/waves.sql, and compares the results with DuckDB.

    uv run test/waves.py [--only 061-084] [--wrong] [--oracle] [--binary zig-out/bin/scaupdb]

A wave is met if all of its lines are equal. Fails if a line that was equal is not anymore: the list
of waves that are met is in test/waves-met.txt, and --record writes it.
"""
import argparse, concurrent.futures, csv, datetime, io, pathlib, re, subprocess, sys, tempfile
import duckdb
import compare

ROOT = pathlib.Path(__file__).resolve().parent.parent
PLAIN = r"(BOOLEAN|TINYINT|SMALLINT|INTEGER|BIGINT|UTINYINT|USMALLINT|UINTEGER|UBIGINT|HUGEINT|DOUBLE|DATE|TIMESTAMP|VARCHAR|DECIMAL\(\d+,\d+\)|NUMBER|STRING|DATETIME|\"?NULL\"?)$"
MET = ROOT / "test/waves-met.txt"


def parse():
    waves, setup, title, now = {}, "", None, None
    lines = (ROOT / "test/waves.sql").read_text().splitlines()
    i = 0
    while i < len(lines):
        line = lines[i]
        i += 1
        if m := re.match(r"-- (\d{3}) (.*)", line):
            now = waves.setdefault(int(m[1]), (m[2], []))
        elif line == "-- setup":
            now = "setup"
        elif line.startswith("-- ") or not line:
            continue
        elif now == "setup":
            setup += line + "\n"
        elif line[0] in "=$":
            now[1].append((line[0], line[1:].strip(), lines[i]))
            i += 1
        else:
            now[1].append(("", line, None))
    return setup, waves


def split(text):
    """The statements of a line. A ; inside of quotes does not end one."""
    return [s for s in re.findall(r"(?:'(?:[^']|'')*'|[^;'])+", text) if s.strip()]


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--only", default="061-374")
    p.add_argument("--wrong", action="store_true", help="show every line that is not equal")
    p.add_argument("--oracle", action="store_true", help="show the lines that DuckDB itself refuses")
    p.add_argument("--record", action="store_true")
    p.add_argument("--jobs", type=int, default=6)
    p.add_argument("--binary", default=str(ROOT / "zig-out/bin/scaupdb"))
    a = p.parse_args()
    first, last = (int(x) for x in (a.only + "-" + a.only).split("-")[:2])
    setup, waves = parse()
    with tempfile.TemporaryDirectory() as folder:
        base = pathlib.Path(folder)
        (base / "data").mkdir()
        load = compare.make_data(base / "data", 1)
        load = load.rstrip().rstrip(";") + ";\n" + setup

        def check(job):
            wave, i, (kind, line, expected) = job
            for who in "od":
                (base / f"{who}{wave}-{i}").mkdir()
            place = lambda who, s: s.replace("{dir}", str(base / f"{who}{wave}-{i}")).replace("{bin}", a.binary)
            if kind == "$":
                out = subprocess.run(["sh", "-c", place("o", line)], capture_output=True, text=True, errors="replace", timeout=60)
                got = out.stdout.strip()
                same = got.replace("\n", "|") == expected or got.replace("\n", "") == expected
                return wave, "equal" if same else "wrong", line, repr(got[:200]) + out.stderr[:200]
            if not kind:
                try:
                    con = duckdb.connect(config={"TimeZone": "UTC"})
                    con.execute(load)
                    *before, query = split(place("d", line))
                    for s in before:
                        con.execute(s).fetchall()
                    rows = con.execute(query).fetchall()
                    names = [d[0] for d in con.description]
                    # Python has other values for these types, so their text is compared.
                    special = [k for k, d in enumerate(con.description) if not re.match(PLAIN, str(d[1])) or any(isinstance(r[k], datetime.date) and r[k].year in (1, 9999) for r in rows)]
                    floats = [str(d[1]) == "FLOAT" for d in con.description]
                    if special:
                        texts = con.execute(f"SELECT COLUMNS(*)::VARCHAR FROM ({query}) ").fetchall()
                        rows = [tuple((v and float(t[k]) if floats[k] else t[k]) if k in special else v for k, v in enumerate(r)) for r, t in zip(rows, texts, strict=True)]
                except duckdb.Error as e:
                    return wave, "oracle", line, str(e)[:200]
            *before, query = split(place("o", line))
            # What the statements before print is not of interest.
            script = load + ";".join(before) + "; SELECT 'the last one' AS mark;" + query
            out = subprocess.run([a.binary, "--threads", "2", "-c", script], capture_output=True, text=True, errors="replace", timeout=60)
            if out.returncode:
                crash = out.returncode != 1 or "panic" in out.stderr
                return wave, "crashed" if crash else "refused", line, " | ".join(x.strip()[:140] for x in out.stderr.splitlines() if not crash or "panic" in x or "src/" in x)[:700]
            text = out.stdout.split("mark\nthe last one\n", 1)[1]
            if kind:
                return wave, "equal" if text.strip().replace("\n", "|") == expected else "wrong", line, text[:200]
            mine = list(csv.reader(io.StringIO(text)))
            head, mine = (mine[0], mine[1:]) if mine else ([], [])
            sample = [next((r[k] for r in rows if r[k] is not None), None) for k in range(len(names))]
            try:
                mine = [[compare.ours(v, like) for v, like in zip(row, sample, strict=True)] for row in mine]
            except ValueError as e:
                return wave, "wrong", line, f"{e}: {text[:200]}"
            theirs = [[compare.cell(v) for v in row] for row in rows]
            if "ORDER BY" in query.split(")")[-1] and mine != theirs or not compare.alike(mine, theirs):
                pairs = [(x, y) for x, y in zip(mine, theirs) if x != y] or [(len(mine), len(theirs))]
                return wave, "wrong", line, f"ours, theirs: {pairs[:2]}"[:600]
            return wave, "equal", line, ""

        jobs = [(w, i, x) for w, (_, tests) in waves.items() if first <= w <= last for i, x in enumerate(tests)]
        state = {w: True for w, (_, tests) in waves.items() if tests and first <= w <= last}
        counts = {}
        with concurrent.futures.ThreadPoolExecutor(a.jobs) as pool:
            for wave, verdict, line, detail in pool.map(check, jobs):
                counts[verdict] = counts.get(verdict, 0) + 1
                if verdict != "equal":
                    state[wave] = False
                    if a.wrong and verdict != "oracle" or a.oracle and verdict == "oracle" or verdict == "crashed":
                        print(f"{wave} {verdict.upper()}: {line[:230]}\n    {detail}")
    met = {w for w, ok in state.items() if ok}
    before = {int(x) for x in MET.read_text().split()} if MET.exists() else set()
    lost = sorted(w for w in before - met if w in state)
    print(counts, f"{len(met)} of {len(state)} waves are met. Open:", " ".join(str(w) for w in sorted(set(state) - met)))
    if lost:
        print("No longer met:", *lost)
    if a.record:
        MET.write_text("\n".join(str(w) for w in sorted((before - set(lost)) | met)) + "\n")
    sys.exit(bool(lost) or counts.get("crashed", 0) > 0)


if __name__ == "__main__":
    main()
