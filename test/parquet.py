# /// script
# requires-python = ">=3.10"
# dependencies = ["duckdb==2.0.1", "pyarrow==27.0.0", "pytz"]
# ///
"""Writes random Parquet files with pyarrow and DuckDB, and compares what scaupdb and DuckDB read.
Others have lists, structs, maps, UUID, INTERVAL and wide decimals. scaupdb writes those again, and
DuckDB compares both files.

    uv run test/parquet.py [--files 120] [--seed 1] [--binary zig-out/bin/scaupdb]
"""
import argparse, concurrent.futures, csv, datetime, decimal, io, os, pathlib, random, subprocess, sys, tempfile
import duckdb, pyarrow as pa, pyarrow.parquet as pq

ROOT = pathlib.Path(__file__).resolve().parent.parent
CODECS = ["NONE", "SNAPPY", "GZIP", "ZSTD", "LZ4", "BROTLI"]
INTS, TEXTS, WIDE = ["DELTA_BINARY_PACKED", "BYTE_STREAM_SPLIT"], ["DELTA_LENGTH_BYTE_ARRAY", "DELTA_BYTE_ARRAY"], ["BYTE_STREAM_SPLIT"]
KINDS = {
    "i8": (pa.int8(), []), "i16": (pa.int16(), []), "i32": (pa.int32(), INTS), "i64": (pa.int64(), INTS), "u8": (pa.uint8(), []), "u32": (pa.uint32(), []), "u64": (pa.uint64(), []),
    "f64": (pa.float64(), WIDE), "ok": (pa.bool_(), ["RLE"]), "day": (pa.date32(), INTS), "us": (pa.timestamp("us"), INTS), "ms": (pa.timestamp("ms"), INTS), "utc": (pa.timestamp("us", "UTC"), INTS),
    "small": (pa.decimal128(5, 2), WIDE), "price": (pa.decimal128(18, 3), WIDE), "s": (pa.string(), TEXTS),
}


def exact(text, like):
    """What scaupdb printed, as the kind of value that DuckDB gave."""
    if text == "NULL" or like is None:
        return None if text == "NULL" else text
    if isinstance(like, bool):
        return {"true": True, "false": False}[text]
    if isinstance(like, datetime.datetime):
        return datetime.datetime.fromisoformat(text)
    return datetime.date.fromisoformat(text) if isinstance(like, datetime.date) else type(like)(text)


def value(r, kind, few):
    n = r.randrange(5) if few else r.getrandbits(62) >> r.randrange(62)
    sign = r.choice([1, 1, -1])
    if kind[1:].isdigit() and kind != "f64":
        bits = int(kind[1:]) - (kind[0] == "i")
        return min(n, 2 ** min(bits, 63) - 1) * (sign if kind[0] == "i" else 1)
    if kind == "f64":
        return n * sign / 8
    if kind == "ok":
        return n % 2 == 1
    if kind == "day":
        return datetime.date(1970, 1, 1) + datetime.timedelta(n % 40000 * sign)
    if kind == "utc":
        return value(r, "us", few).replace(tzinfo=datetime.timezone.utc)
    if kind in ("us", "ms"):
        return datetime.datetime(1970, 1, 1) + datetime.timedelta(microseconds=n % 10**15 * sign * (1 if kind == "us" else 1000) // (1 if kind == "us" else 1000) // 1000 * 1000)
    if kind == "small":
        return decimal.Decimal(n % 100000 * sign).scaleb(-2)
    if kind == "price":
        return decimal.Decimal(n % 10**18 * sign).scaleb(-3)
    return r.choice(["", "a", "Zürich", "日本", "a,b", 'say "hi"']) if few else "x" * r.randrange(4) + str(n) * r.randrange(1, 4)


def make(r, path):
    """A file, and how it was written."""
    rows = r.choice([0, 1, 7, 64, 1000, 5000, 20000])
    columns, encodings = {}, {}
    for kind, (type_, some) in KINDS.items():
        few, nulls, run = r.random() < 0.5, r.choice([0, 0, 0.1, 0.9, 1]), r.choice([1, 1, 50])
        values = []
        while len(values) < rows:
            values += [None if r.random() < nulls else value(r, kind, few)] * run
        columns[kind] = pa.array(values[:rows], type_)
        if some and r.random() < 0.6:
            encodings[kind] = r.choice(some)
    table = pa.table(columns)
    how = dict(compression=r.choice(CODECS), row_group_size=r.choice([500, 3000, 100000]))
    if r.random() < 0.3:
        con = duckdb.connect(config={"TimeZone": "UTC"})
        con.register("t", table)
        name = {"NONE": "UNCOMPRESSED", "LZ4": "LZ4_RAW"}.get(how["compression"], how["compression"])
        version = r.choice(["V1", "V2"])
        con.execute(f"COPY t TO '{path}' (FORMAT parquet, COMPRESSION {name}, PARQUET_VERSION {version}, ROW_GROUP_SIZE {max(how['row_group_size'], 2048)})")
        return table, f"DuckDB {name} {version}"
    how.update(data_page_version=r.choice(["1.0", "2.0"]), data_page_size=r.choice([200, 5000, 1 << 20]), store_decimal_as_integer=r.random() < 0.5, write_page_checksum=r.random() < 0.3)
    how["use_dictionary"] = [k for k in KINDS if k not in encodings and k != "ok"] if r.random() < 0.7 else False
    if how["use_dictionary"] == []:
        how["use_dictionary"] = False
    if not how["store_decimal_as_integer"]:
        # DuckDB cannot read this encoding for them.
        encodings = {k: v for k, v in encodings.items() if k not in ("small", "price")}
        how["use_deprecated_int96_timestamps"] = r.random() < 0.3
        if how["use_deprecated_int96_timestamps"]:
            encodings = {k: v for k, v in encodings.items() if k not in ("us", "ms", "utc")}
    try:
        pq.write_table(table, path, column_encoding=encodings or None, **how)
    except (pa.ArrowException, OSError) as e:
        raise SystemExit(f"pyarrow cannot write {how} {encodings}: {e}")
    return table, f"{how} {encodings}"


PARTS = {
    "int": (pa.int32(), lambda r: r.randrange(-1000, 1000)), "long": (pa.int64(), lambda r: r.getrandbits(62) >> r.randrange(62)), "ok": (pa.bool_(), lambda r: r.random() < 0.5),
    "text": (pa.string(), lambda r: r.choice(["", "a", "Zürich", "x,y", "it's", "null", "long " * 9])), "day": (pa.date32(), lambda r: datetime.date(1990, 1, 1) + datetime.timedelta(r.randrange(20000))),
    "us": (pa.timestamp("us"), lambda r: datetime.datetime(2000, 1, 1) + datetime.timedelta(microseconds=r.getrandbits(50))), "half": (pa.float64(), lambda r: r.randrange(-99, 99) + 0.5),
    "price": (pa.decimal128(9, 2), lambda r: decimal.Decimal(r.randrange(-(10**9) + 1, 10**9)).scaleb(-2)), "wide": (pa.decimal128(38, 5), lambda r: decimal.Decimal(r.choice([-1, 1]) * r.randrange(10 ** r.randrange(1, 39))).scaleb(-5)),
    "blob": (pa.binary(), lambda r: r.choice([b"", b"\0", b"a\0\xff"])), "fixed": (pa.binary(3), lambda r: r.choice([b"abc", b"\0\0\0"])),
}


def part(r, depth):
    """A random type, and a function that makes a value of it."""
    nulls = r.choice([0, 0, 0.2, 0.9])
    kind = r.choice(["list", "struct", "map"]) if r.random() < 0.6 and depth < 4 else "leaf"
    if kind == "leaf":
        type_, one = PARTS[r.choice(list(PARTS))]
        make_ = lambda: one(r)
    elif kind == "list":
        inner, one = part(r, depth + 1)
        type_, most = pa.list_(inner), r.choice([1, 3, 12])
        make_ = lambda: [one() for _ in range(r.randrange(most + 1))]
    elif kind == "struct":
        fields = [part(r, depth + 1) for _ in range(r.randrange(1, 4))]
        type_ = pa.struct([(f"f{i}", t) for i, (t, _) in enumerate(fields)])
        make_ = lambda: {f"f{i}": one() for i, (_, one) in enumerate(fields)}
    else:
        inner, one = part(r, depth + 1)
        type_ = pa.map_(pa.string(), inner)
        make_ = lambda: [(f"k{i}", one()) for i in range(r.randrange(4))]
    return type_, lambda: None if r.random() < nulls else make_()


def make_nested(r, path):
    """A file whose columns are nested, and how it was written."""
    rows, columns = r.choice([0, 1, 9, 300, 3000, 5000]), {}
    for i in range(4):
        type_, one = part(r, i % 2)
        columns[f"c{i}"] = pa.array([one() for _ in range(rows)], type_)
    columns["wide"] = pa.array([PARTS["wide"][1](r) if r.random() < 0.8 else None for _ in range(rows)], pa.decimal128(38, 5))
    table = pa.table(columns)
    codec, size = r.choice(CODECS), r.choice([100, 2048, 100000])
    if r.random() < 0.4:
        con = duckdb.connect(config={"TimeZone": "UTC"})
        con.register("t", table)
        name = {"NONE": "UNCOMPRESSED", "LZ4": "LZ4_RAW"}.get(codec, codec)
        version = r.choice(["V1", "V2"])
        span = "CASE WHEN wide > 0 THEN to_months(17) + to_days(3) + to_milliseconds(4005) END"
        con.execute(f"COPY (SELECT *, {span} AS span, [{span}] AS spans, md5(wide::VARCHAR)::UUID AS id, [{{'u': id, 'n': NULL}}, NULL] AS ids FROM t) TO '{path}' (FORMAT parquet, COMPRESSION {name}, PARQUET_VERSION {version}, ROW_GROUP_SIZE {max(size, 2048)})")
        return f"DuckDB {name} {version} {table.schema}"
    how = dict(compression=codec, row_group_size=size, data_page_version=r.choice(["1.0", "2.0"]), data_page_size=r.choice([200, 5000, 1 << 20]), use_dictionary=r.random() < 0.6, use_compliant_nested_type=r.random() < 0.5)
    pq.write_table(table, path, **how)
    return f"{how} {table.schema}"


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--files", type=int, default=120)
    p.add_argument("--seed", type=int, default=1)
    p.add_argument("--binary", default=str(ROOT / "zig-out/bin/scaupdb"))
    a = p.parse_args()

    def check(i):
        r = random.Random(a.seed * 1_000_003 + i)
        path = f"{folder}/{i}.parquet"
        _, how = make(r, path)
        names = r.sample(list(KINDS), 4)
        for query in ["SELECT * FROM {}", f"SELECT {', '.join(names)} FROM {{}}", "SELECT count(*), min(i64), max(i64), count(s), min(s), max(day), sum(small) FROM {}", "SELECT s, count(*), max(us) FROM {} GROUP BY s ORDER BY s", f"SELECT i32 FROM {{}} WHERE {r.choice(names)} IS NOT NULL AND i32 > 2"]:
            query = query.format(f"'{path}'")
            rows = duckdb.connect(config={"TimeZone": "UTC"}).execute(query).fetchall()
            out = subprocess.run([a.binary, "--threads", "3", "-c", query], capture_output=True, text=True, timeout=60)
            if out.returncode:
                return f"{how}\n  {query}\n  {out.stderr.strip()[-600:]}"
            mine = list(csv.reader(io.StringIO(out.stdout)))[1:]
            sample = [next((x[k] for x in rows if x[k] is not None), None) for k in range(len(rows[0]))] if rows else []
            mine = [[exact(v, like) for v, like in zip(row, sample, strict=True)] for row in mine]
            theirs = [list(row) for row in rows]
            if mine != theirs:
                bad = next((n for n, (x, y) in enumerate(zip(mine, theirs)) if x != y), min(len(mine), len(theirs)))
                return f"{how}\n  {query}\n  row {bad} of {len(theirs)}: {mine[bad:bad + 1]} for {theirs[bad:bad + 1]}"

    def plain(text):
        """Numbers are equal if they are written in another way."""
        try:
            return float(text) if text[:1].isdigit() and len(text) < 15 else text
        except ValueError:
            return text

    def check_nested(i):
        r = random.Random(a.seed * 1_000_003 + i)
        path, again = f"{folder}/n{i}.parquet", f"{folder}/again{i}.parquet"
        how = make_nested(r, path)
        con = duckdb.connect(config={"TimeZone": "UTC"})
        query = f"SELECT * FROM '{path}'"
        out = subprocess.run([a.binary, "--threads", "3", "-c", query], capture_output=True, text=True, timeout=60)
        if out.returncode:
            return f"{how}\n  {query}\n  {out.stderr.strip()[-600:]}"
        mine = [[plain(v) for v in row] for row in list(csv.reader(io.StringIO(out.stdout)))[1:]]
        theirs = [["NULL" if v is None else plain(v) for v in row] for row in con.execute(f"SELECT columns(*)::VARCHAR FROM '{path}'").fetchall()]
        if mine != theirs:
            bad = next((n for n, (x, y) in enumerate(zip(mine, theirs)) if x != y), min(len(mine), len(theirs)))
            return f"{how}\n  {query}\n  row {bad} of {len(theirs)}: {str(mine[bad:bad + 1])[:900]} for {str(theirs[bad:bad + 1])[:900]}"
        copy = f"COPY ({query}) TO '{again}' (COMPRESSION {r.choice(CODECS)}, ROW_GROUP_SIZE {r.choice([70, 2048, 100000])})"
        out = subprocess.run([a.binary, "--threads", "3", "-c", copy], capture_output=True, text=True, timeout=60)
        if out.returncode:
            return f"{how}\n  {copy}\n  {out.stderr.strip()[-600:]}"
        tables = []
        for file in (path, again):
            got = con.execute(f"SELECT * FROM '{file}'")
            tables.append(([(d[0], str(d[1])) for d in got.description], got.fetchall()))
        if tables[0] != tables[1]:
            bad = next((n for n, (x, y) in enumerate(zip(tables[0][1], tables[1][1])) if x != y), None)
            return f"{how}\n  {copy}\n  row {bad}: {[str(t[1][bad])[:900] if bad is not None else t[0] for t in tables]}"

    def large():
        """Integers that need all 64 bits, if the footer says so."""
        path = f"{folder}/large.parquet"
        values = [0, 5, 2**63, 2**64 - 1, None]
        for encoding in ["PLAIN", "DELTA_BINARY_PACKED", "BYTE_STREAM_SPLIT"]:
            pq.write_table(pa.table({"n": pa.array(values, pa.uint64()), "l": pa.array([values, None, [], [2**64 - 1], [1]], pa.list_(pa.uint64()))}), path, use_dictionary=False, column_encoding=encoding)
            out = subprocess.run([a.binary, "-c", f"SELECT n, l FROM '{path}'"], capture_output=True, text=True, timeout=60)
            want = [["0", "[0, 5, 9223372036854775808, 18446744073709551615, NULL]"], ["5", "NULL"], [str(2**63), "[]"], [str(2**64 - 1), "[18446744073709551615]"], ["NULL", "[1]"]]
            if list(csv.reader(io.StringIO(out.stdout)))[1:] != want:
                return f"UINT64 as {encoding}: {out.stdout} {out.stderr}"

    def unused():
        """The range of a column is not that of its dictionary, if no row has the ends of that."""
        path = pathlib.Path(folder, "unused.parquet")
        pq.write_table(pa.table({"n": pa.array([-50, 3, 7, 900] + [3, 7] * 2000, pa.int64())}), path, compression="NONE", write_statistics=False)
        # Nobody writes this, so the first eight positions, of 2 bits, change from 0 1 2 3 to 1 1 2 2.
        data = path.read_bytes()
        assert data.count(b"\xe4\x99") == 1
        path.write_bytes(data.replace(b"\xe4\x99", b"\xa5\x99"))
        out = subprocess.run([a.binary, "-c", f"SELECT min(n), max(n), count(n) FROM '{path}'"], capture_output=True, text=True, timeout=60).stdout.split()[-1:]
        if out != ["3,7,4004"]:
            return f"a dictionary with numbers that no row has: {out} for 3,7,4004"

    with tempfile.TemporaryDirectory() as folder, concurrent.futures.ThreadPoolExecutor(6) as pool:
        wrong = [w for w in [unused(), large(), *pool.map(check, range(a.files)), *pool.map(check_nested, range(a.files))] if w]
    for w in wrong[:5]:
        print("WRONG:", w)
    print(f"{2 * a.files + 2 - len(wrong)} of {2 * a.files + 2} files are equal")
    sys.exit(bool(wrong))


if __name__ == "__main__":
    main()
