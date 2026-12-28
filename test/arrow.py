# /// script
# requires-python = ">=3.10"
# dependencies = ["pyarrow==27.0.0"]
# ///
"""Writes random Arrow files and streams with pyarrow, and checks what scaupdb reads and writes.

scaupdb copies each file to another Arrow file and to CSV. pyarrow reads the copy, which has to
have the same values. The CSV shows that scaupdb did not only pass bytes on.

    uv run test/arrow.py [--files 120] [--seed 1] [--binary zig-out/bin/scaupdb]
"""
import argparse, concurrent.futures, csv, datetime, decimal, io, os, pathlib, random, subprocess, sys, tempfile
import pyarrow as pa, pyarrow.ipc as ipc

ROOT = pathlib.Path(__file__).resolve().parent.parent
KINDS = {
    **{f"{s}{b}": getattr(pa, f"{'u' if s == 'u' else ''}int{b}")() for s in "iu" for b in (8, 16, 32, 64)},
    "f32": pa.float32(), "f64": pa.float64(), "ok": pa.bool_(), "day": pa.date32(), "day64": pa.date64(), "clock": pa.time64("us"), "clock32": pa.time32("ms"),
    "us": pa.timestamp("us"), "ms": pa.timestamp("ms"), "sec": pa.timestamp("s"), "zoned": pa.timestamp("us", "UTC"), "small": pa.decimal128(5, 2), "price": pa.decimal128(38, 3),
    "text": pa.string(), "long": pa.large_string(), "view": pa.string_view(), "bytes": pa.binary(), "bytes_view": pa.binary_view(), "nothing": pa.null(),
    "words": pa.dictionary(pa.int8(), pa.string()), "numbers": pa.dictionary(pa.int32(), pa.int64()),
}
# What lists, structs and maps have inside. Not all of KINDS, since a value inside of a list has fewer ways to be printed.
INSIDE = [k for k in KINDS if k not in ("bytes", "bytes_view", "view", "clock32", "day64")]
START = datetime.datetime(1970, 1, 1)


def value(r, kind, few):
    n = r.randrange(5) if few else r.getrandbits(62) >> r.randrange(62)
    sign = r.choice([1, 1, -1])
    if kind[0] in "iu" and kind[1:].isdigit():
        bits = int(kind[1:]) - (kind[0] == "i")
        return min(n, 2 ** min(bits, 63) - 1) * (sign if kind[0] == "i" else 1)
    if kind in ("f32", "f64"):
        return n % 2**20 * sign / 8
    if kind == "ok":
        return n % 2 == 1
    if kind.startswith("day"):
        return datetime.date(1970, 1, 1) + datetime.timedelta(n % 40000 * sign)
    if kind.startswith("clock"):
        return (START + datetime.timedelta(milliseconds=n % 86_400_000)).time()
    if kind in ("us", "ms", "sec", "zoned"):
        unit = {"ms": 1000, "sec": 10**6}.get(kind, 1)
        moment = START + datetime.timedelta(microseconds=n % 10**15 // unit * unit * sign)
        return moment.replace(tzinfo=datetime.timezone.utc) if kind == "zoned" else moment
    if kind == "small":
        return decimal.Decimal(n % 100000 * sign).scaleb(-2)
    if kind == "price":
        return decimal.Decimal(n * 10**18 * sign + n).scaleb(-3)
    if kind == "numbers":
        return n % 100
    if kind == "words":
        return "word" * (n % 9) + str(n % 9)
    text = r.choice(["", "a", "Zürich", "日本", "a,b", 'say "hi"']) if few else "x" * r.randrange(4) + str(n) * r.randrange(1, 4)
    return text.encode() if kind.startswith("bytes") else text


def nested(r, depth=0):
    """A type with others inside, as (what, inner). The leaves are names of KINDS."""
    if depth == 3 or (depth > 0 and r.random() < 0.6):
        return r.choice(INSIDE)
    what = r.choice(["list", "large", "fixed", "struct", "map"])
    if what == "struct":
        return what, [nested(r, depth + 1) for _ in range(r.randrange(1, 4))]
    if what == "map":
        return what, [r.choice(["text", "i32", "day"]), nested(r, depth + 1)]
    return what, [nested(r, depth + 1)]


def arrow_type(t):
    if isinstance(t, str):
        return KINDS[t]
    what, inner = t[0], [arrow_type(x) for x in t[1]]
    if what == "struct":
        return pa.struct([(f"f{i}", x) for i, x in enumerate(inner)])
    return pa.map_(*inner) if what == "map" else {"list": pa.list_, "large": pa.large_list, "fixed": lambda x: pa.list_(x, 2)}[what](inner[0])


def inner_value(r, t, nulls):
    if t == "nothing" or r.random() < nulls:
        return None
    if isinstance(t, str):
        return value(r, t, r.random() < 0.5)
    what, inner = t
    if what == "struct":
        return {f"f{i}": inner_value(r, x, nulls) for i, x in enumerate(inner)}
    n = 2 if what == "fixed" else r.choice([0, 1, 2, 5])
    if what == "map":
        keys = {value(r, inner[0], False): None for _ in range(n)}
        return [(k, inner_value(r, inner[1], nulls)) for k in keys]
    return [inner_value(r, inner[0], nulls) for _ in range(n)]


def stored(t):
    """The type that a copy has."""
    if pa.types.is_struct(t):
        return pa.struct([(f.name, stored(f.type)) for f in t])
    if pa.types.is_map(t):
        return pa.map_(stored(t.key_type), stored(t.item_type))
    if pa.types.is_list(t) or pa.types.is_large_list(t) or pa.types.is_fixed_size_list(t):
        return pa.list_(stored(t.value_type))
    if pa.types.is_dictionary(t):
        t = t.value_type
    if pa.types.is_timestamp(t):
        return pa.timestamp("us", t.tz)
    same = {pa.date64(): pa.date32(), pa.time32("ms"): pa.time64("us"), pa.large_string(): pa.string(), pa.string_view(): pa.string(), pa.binary_view(): pa.binary()}
    return same.get(t, t)


def printed_as(v, t, inside=False):
    """How SQL writes a value, or None if that is not worth to repeat here."""
    if v is None:
        return "NULL"
    if pa.types.is_struct(t):
        parts = [printed_as(v[f.name], f.type, True) for f in t]
        return None if None in parts else "{" + ", ".join(f"'{f.name}': {p}" for f, p in zip(t, parts)) + "}"
    if pa.types.is_map(t):
        parts = [(printed_as(k, t.key_type, True), printed_as(x, t.item_type, True)) for k, x in v]
        return None if any(None in p for p in parts) else "{" + ", ".join(f"{k}={x}" for k, x in parts) + "}"
    if pa.types.is_nested(t):
        parts = [printed_as(x, t.value_type, True) for x in v]
        return None if None in parts else "[" + ", ".join(parts) + "]"
    if isinstance(v, bool):
        return str(v).lower()
    return str(v) if isinstance(v, int) else None


def make(r, path):
    """A file, and how it was written."""
    rows = r.choice([0, 1, 7, 64, 1000, 5000, 20000])
    kinds = r.sample(sorted(KINDS), r.randrange(1, 12))
    columns = {}
    for kind in kinds:
        few, nulls, run = r.random() < 0.5, r.choice([0, 0, 0.1, 0.9, 1]), r.choice([1, 1, 50])
        values = []
        while len(values) < rows:
            values += [None if kind == "nothing" or r.random() < nulls else value(r, kind, few)] * run
        columns[kind] = pa.array(values[:rows], KINDS[kind])
    for i in range(r.choice([0, 1, 1, 2])):
        t, nulls, count = nested(r), r.choice([0, 0.1, 0.5]), min(rows, 3000)
        some = [inner_value(r, t, nulls) for _ in range(count)]
        columns[f"n{i}"] = pa.array([some[k % count] for k in range(rows)], arrow_type(t))
    table = pa.table(columns)
    how = dict(stream=r.random() < 0.4, compression=r.choice([None, "lz4", "zstd"]), size=r.choice([500, 3000, 100000]))
    options = ipc.IpcWriteOptions(compression=how["compression"])
    with (ipc.new_stream if how["stream"] else ipc.new_file)(path, table.schema, options=options) as out:
        out.write_table(table.slice(r.choice([0, 0, 3])) if rows > 3 and r.random() < 0.3 else table, max_chunksize=how["size"])
    with (ipc.open_stream if how["stream"] else ipc.open_file)(path) as back:
        return back.read_all(), how


def bare(v):
    if isinstance(v, dict):
        return {k: bare(x) for k, x in v.items()}
    if isinstance(v, (list, tuple)):
        return [bare(x) for x in v]
    return v.replace(tzinfo=None) if isinstance(v, datetime.datetime) else v


def plain(column):
    values = column.to_pylist()
    if pa.types.is_nested(column.type):
        return [bare(v) for v in values]
    return [None if v is None else v.replace(tzinfo=None) if isinstance(v, datetime.datetime) else v for v in values]


def shown(text, like):
    """What scaupdb printed, as the kind of value that pyarrow gave."""
    if text == "" and like is None:
        return None
    if isinstance(like, bool):
        return {"true": True, "false": False}[text]
    if isinstance(like, bytes):
        return like if text == "".join(chr(c) if 32 <= c < 127 and chr(c) not in "\\'\"" else f"\\x{c:02X}" for c in like) else text
    if isinstance(like, datetime.datetime):
        return datetime.datetime.fromisoformat(text).replace(tzinfo=None)
    if isinstance(like, (datetime.date, datetime.time)):
        return type(like).fromisoformat(text)
    return type(like)(text)


def check(seed, binary, folder):
    r = random.Random(seed)
    path = os.path.join(folder, f"{seed}.{'arrow'}")
    table, how = make(r, path)
    copy, text = os.path.join(folder, f"{seed}-copy.arrow"), os.path.join(folder, f"{seed}.csv")
    packed = r.choice(["", " (COMPRESSION zstd)", " (COMPRESSION lz4)", f" (ROW_GROUP_SIZE {r.choice([100, 7777])})"])
    script = f"COPY (SELECT * FROM '{path}') TO '{copy}'{packed}; COPY (SELECT * FROM '{path}') TO '{text}'"
    done = subprocess.run([binary, "--threads", r.choice(["1", "4"]), "-c", script], capture_output=True, text=True, timeout=120)
    about = f"seed {seed}: {table.num_rows} rows, {table.column_names}, {how}{packed}"
    if done.returncode:
        return f"{about}\n    {done.stderr.strip()[:400]}"
    with ipc.open_file(copy) as back:
        copied = back.read_all()
    copied.validate(full=True)
    with open(text, newline="", encoding="utf-8") as f:
        printed = list(csv.reader(f))[1:]
    if copied.column_names != table.column_names or copied.num_rows != table.num_rows:
        return f"{about}\n    the copy has {copied.num_rows} rows and {copied.column_names}"
    for i, name in enumerate(table.column_names):
        wanted = plain(table[i])
        if (got := plain(copied[i])) != wanted:
            row = next(k for k, (a, b) in enumerate(zip(got, wanted)) if a != b)
            return f"{about}\n    {name}, row {row} of the copy: {got[row]!r}, not {wanted[row]!r}"
        kind = table.schema.field(i).type
        if pa.types.is_nested(kind):
            # A field that has only NULL is an integer in the copy.
            if "null" not in str(kind) and copied.schema.field(i).type != stored(kind):
                return f"{about}\n    {name} became {copied.schema.field(i).type}, not {stored(kind)}"
            for row, like in enumerate(table[i].to_pylist()):
                text = "" if like is None else printed_as(like, kind)
                if len(table.column_names) > 1 and text is not None and printed[row][i] != text:
                    return f"{about}\n    {name}, row {row} of the CSV: {printed[row][i]!r}, not {text!r}"
            continue
        same = {pa.date64(): pa.date32(), pa.time32("ms"): pa.time64("us"), pa.null(): pa.int32(), pa.large_string(): pa.string(), pa.string_view(): pa.string(), pa.binary_view(): pa.binary()}
        kind = kind.value_type if pa.types.is_dictionary(kind) else same.get(kind, kind)
        if pa.types.is_timestamp(kind):
            kind = pa.timestamp("us", kind.tz)
        if copied.schema.field(i).type != kind:
            return f"{about}\n    {name} became {copied.schema.field(i).type}, not {kind}"
        for row, like in enumerate(wanted):
            # A line of one empty field is no line for Python.
            if len(table.column_names) > 1 and shown(printed[row][i], like) != like:
                return f"{about}\n    {name}, row {row} of the CSV: {printed[row][i]!r}, not {like!r}"
    return None


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--files", type=int, default=120)
    p.add_argument("--seed", type=int, default=1)
    p.add_argument("--binary", default=ROOT / "zig-out/bin/scaupdb")
    a = p.parse_args()
    with tempfile.TemporaryDirectory() as folder, concurrent.futures.ThreadPoolExecutor(4) as pool:
        wrong = [x for x in pool.map(lambda s: check(s, str(a.binary), folder), range(a.seed, a.seed + a.files)) if x]
    print("\n".join(wrong[:20]))
    print(f"{a.files - len(wrong)} of {a.files} files are equal")
    sys.exit(bool(wrong))


main()
