# /// script
# requires-python = ">=3.10"
# dependencies = ["duckdb==2.0.1", "pyarrow==27.0.0", "pytz"]
# ///
"""Writes random Parquet files with pyarrow and DuckDB, and compares what scaupdb and DuckDB read.

    uv run test/parquet.py [--files 120] [--seed 1] [--binary zig-out/bin/scaupdb]
"""
import argparse, concurrent.futures, csv, datetime, decimal, io, os, pathlib, random, subprocess, sys, tempfile
import duckdb, pyarrow as pa, pyarrow.parquet as pq

ROOT = pathlib.Path(__file__).resolve().parent.parent
CODECS = ["NONE", "SNAPPY", "GZIP", "ZSTD", "LZ4"]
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
        wrong = [w for w in [unused(), *pool.map(check, range(a.files))] if w]
    for w in wrong[:5]:
        print("WRONG:", w)
    print(f"{a.files + 1 - len(wrong)} of {a.files + 1} files are equal")
    sys.exit(bool(wrong))


if __name__ == "__main__":
    main()
