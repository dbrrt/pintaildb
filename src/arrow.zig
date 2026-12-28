//! Arrow files (also called Feather 2) and Arrow streams, both ways.
//!
//! A file is a list of messages. Each has a head, which is a flatbuffer, and a body, which has the
//! buffers of all columns. Lists, structs and maps have columns inside, whose buffers come behind
//! their own. In a table, each of their values is one text of bytes. Nothing here trusts its input: every offset is checked before it is used.
const std = @import("std");
const sql = @import("sql.zig");
const csv = @import("csv.zig");
const codec = @import("codec.zig");
const table = @import("table.zig");
const boxed = @import("boxed.zig");
const lists = @import("list.zig");
const zones = @import("zone.zig");
const Pool = @import("pool.zig").Pool;
const compress = @import("compress.zig").compress;
const Allocator = std.mem.Allocator;
const Type = table.Type;

const magic = "ARROW1";
const Damaged = error{Damaged};
/// Said about a column, after its name.
const Failure = error{ Damaged, OutOfMemory, Unsupported };

/// Lists inside of lists. Every reader has a limit, and this is the one of Arrow itself.
const max_depth = 64;

/// What the number of a type means.
const Kind = enum(u8) {
    none,
    null,
    int,
    floating,
    binary,
    utf8,
    boolean,
    decimal,
    date,
    time,
    timestamp,
    interval,
    list,
    record,
    any,
    fixed_binary,
    fixed_list,
    map,
    duration,
    large_binary,
    large_utf8,
    large_list,
    run_ends,
    binary_view,
    utf8_view,
    list_view,
    large_list_view,
    _,

    fn isText(k: Kind) bool {
        return switch (k) {
            .binary, .utf8, .large_binary, .large_utf8, .binary_view, .utf8_view => true,
            else => false,
        };
    }

    fn isNested(k: Kind) bool {
        return switch (k) {
            .list, .record, .fixed_list, .map, .large_list => true,
            else => false,
        };
    }

    fn isView(k: Kind) bool {
        return k == .binary_view or k == .utf8_view;
    }
};

const Head = enum(u8) { none, schema, dictionary, batch, _ };

// --- Flatbuffers

fn readAt(comptime T: type, bytes: []const u8, at: usize) Damaged!T {
    if (at > bytes.len or bytes.len - at < @sizeOf(T)) return error.Damaged;
    return std.mem.readInt(T, bytes[at..][0..@sizeOf(T)], .little);
}

/// Values with numbers, some of which are not there.
const Fields = struct {
    bytes: []const u8,
    at: usize,
    /// Where each value is, after `at`.
    places: []const u8,

    fn root(bytes: []const u8) Damaged!Fields {
        return open(bytes, try readAt(u32, bytes, 0));
    }

    fn open(bytes: []const u8, at: usize) Damaged!Fields {
        const back = try readAt(i32, bytes, at);
        const start = std.math.cast(usize, @as(i64, @intCast(at)) - back) orelse return error.Damaged;
        const size = try readAt(u16, bytes, start);
        if (size < 4 or size > bytes.len - start) return error.Damaged;
        return .{ .bytes = bytes, .at = at, .places = bytes[start + 4 .. start + size] };
    }

    fn place(f: Fields, i: usize) Damaged!?usize {
        if (2 * i + 2 > f.places.len) return null;
        const offset = try readAt(u16, f.places, 2 * i);
        return if (offset == 0) null else f.at + offset;
    }

    fn int(f: Fields, comptime T: type, i: usize, default: T) Damaged!T {
        return readAt(T, f.bytes, try f.place(i) orelse return default);
    }

    fn reference(f: Fields, i: usize) Damaged!?usize {
        const at = try f.place(i) orelse return null;
        const to = at + try readAt(u32, f.bytes, at);
        return if (to >= f.bytes.len) error.Damaged else to;
    }

    fn inner(f: Fields, i: usize) Damaged!?Fields {
        return try open(f.bytes, try f.reference(i) orelse return null);
    }

    /// The bytes of a list whose elements have this size.
    fn list(f: Fields, i: usize, size: usize) Damaged![]const u8 {
        const at = try f.reference(i) orelse return "";
        const n = try readAt(u32, f.bytes, at);
        if (n > (f.bytes.len - at - 4) / size) return error.Damaged;
        return f.bytes[at + 4 ..][0 .. n * size];
    }

    fn count(f: Fields, i: usize) Damaged!usize {
        return (try f.list(i, 4)).len / 4;
    }

    fn element(f: Fields, i: usize, k: usize) Damaged!Fields {
        const at = (try f.reference(i)).? + 4 + 4 * k;
        return open(f.bytes, at + try readAt(u32, f.bytes, at));
    }
};

/// Writes flatbuffers from their end to their start, as every writer does, because offsets only
/// go forward. The bytes are kept in the opposite order until all are there.
const Builder = struct {
    arena: Allocator,
    out: std.ArrayList(u8) = .empty,

    fn pad(b: *Builder, size: usize, before: usize) Allocator.Error!void {
        while ((b.out.items.len + before) % size != 0) try b.out.append(b.arena, 0);
    }

    fn put(b: *Builder, v: anytype) Allocator.Error!void {
        var bytes: [@sizeOf(@TypeOf(v))]u8 = undefined;
        std.mem.writeInt(@TypeOf(v), &bytes, v, .big);
        try b.out.appendSlice(b.arena, &bytes);
    }

    fn int(b: *Builder, v: anytype) Allocator.Error!usize {
        try b.pad(@sizeOf(@TypeOf(v)), 0);
        try b.put(v);
        return b.out.items.len;
    }

    fn reference(b: *Builder, to: usize) Allocator.Error!usize {
        try b.pad(4, 0);
        try b.put(@as(u32, @intCast(b.out.items.len + 4 - to)));
        return b.out.items.len;
    }

    fn text(b: *Builder, given: []const u8) Allocator.Error!usize {
        try b.pad(4, given.len + 1);
        try b.out.append(b.arena, 0);
        try b.out.appendSlice(b.arena, given);
        std.mem.reverse(u8, b.out.items[b.out.items.len - given.len ..]);
        return b.int(@as(u32, @intCast(given.len)));
    }

    fn references(b: *Builder, to: []const usize) Allocator.Error!usize {
        try b.pad(4, 4 * to.len);
        for (0..to.len) |i| _ = try b.reference(to[to.len - 1 - i]);
        return b.int(@as(u32, @intCast(to.len)));
    }

    /// Elements of some integers of 64 bits each.
    fn numbers(b: *Builder, all: []const i64, each: usize) Allocator.Error!usize {
        try b.pad(8, 8 * all.len);
        for (0..all.len) |i| try b.put(all[all.len - 1 - i]);
        return b.int(@as(u32, @intCast(all.len / each)));
    }

    /// The place of the values that a table has, or 0. They come after `start`.
    fn fields(b: *Builder, start: usize, places: []const usize) Allocator.Error!usize {
        const at = try b.int(@as(i32, 0));
        for (0..places.len) |i| {
            const p = places[places.len - 1 - i];
            try b.put(@as(u16, if (p == 0) 0 else @intCast(at - p)));
        }
        try b.put(@as(u16, @intCast(at - start)));
        try b.put(@as(u16, @intCast(4 + 2 * places.len)));
        std.mem.writeInt(i32, b.out.items[at - 4 ..][0..4], @intCast(b.out.items.len - at), .big);
        return at;
    }

    fn finish(b: *Builder, top: usize) Allocator.Error![]const u8 {
        try b.pad(8, 4);
        _ = try b.reference(top);
        std.mem.reverse(u8, b.out.items);
        return b.out.items;
    }
};

// --- Reading

const Field = struct {
    name: []const u8,
    kind: Kind,
    type: Type,
    /// Bytes of each value, or 0 for texts, bits and nothing.
    width: u8 = 0,
    signed: bool = true,
    /// What a value is multiplied with, or divided by if it is negative.
    unit: i64 = 1,
    dictionary: ?struct { id: i64, width: u8, signed: bool } = null,
    /// The elements of a list, the fields of a struct, or the structs of a map.
    inner: []const Field = &.{},
    /// How many elements each list has, if all have the same number.
    size: usize = 0,

    /// `left` is how many fields there can still be, because a damaged file can have one in many places.
    fn read(arena: Allocator, f: Fields, problem: *[]const u8, depth: usize, left: *usize) Failure!Field {
        if (depth > max_depth or left.* == 0) return error.Damaged;
        left.* -= 1;
        const name = try f.list(0, 1);
        const column = problem.*;
        if (!std.unicode.utf8ValidateSlice(name)) return error.Damaged;
        var r: Field = .{ .name = try arena.dupe(u8, name), .kind = @enumFromInt(try f.int(u8, 2, 0)), .type = .{ .kind = .varchar } };
        // Messages are about columns, and not about what is inside.
        problem.* = if (depth == 0) r.name else column;
        const nothing: Fields = .{ .bytes = "", .at = 0, .places = "" };
        const t = try f.inner(3) orelse nothing;
        switch (r.kind) {
            .none => return error.Damaged,
            .null => r.type = .unknown,
            .int => {
                r.width, r.signed = try intOf(t);
                r.type = .{ .kind = .bigint, .bits = if (r.signed) r.width * 8 else if (r.width == 8) 63 else r.width * 8 + 1 };
            },
            .floating => {
                r.width = switch (try t.int(i16, 0, 0)) {
                    1 => 4,
                    2 => 8,
                    else => return error.Unsupported,
                };
                r.type = .{ .kind = .double, .bits = r.width * 8 };
            },
            .binary, .large_binary, .binary_view => r.type.form = .blob,
            .utf8, .large_utf8, .utf8_view => {},
            .boolean => r.type = .{ .kind = .boolean },
            .decimal => {
                const precision = try t.int(i32, 0, 0);
                const scale = try t.int(i32, 1, 0);
                if (try t.int(i32, 2, 128) != 128 or scale < 0) return error.Unsupported;
                if (precision < 1 or precision > 38 or scale > precision) return error.Damaged;
                r.width = 16;
                r.type = .{ .kind = .decimal, .precision = @intCast(precision), .scale = @intCast(scale) };
                if (precision > 18) {
                    r.type.kind = .varchar;
                    r.type.form = .wide;
                }
            },
            .date => {
                const day = try t.int(i16, 0, 1) == 0;
                r.width = if (day) 4 else 8;
                r.unit = if (day) 1 else -86_400_000;
                r.type = .{ .kind = .date };
            },
            .time => {
                r.unit = try unitOf(try t.int(i16, 0, 1));
                r.width = if (try t.int(i32, 1, 32) == 32) 4 else 8;
                r.type = .{ .kind = .time };
            },
            .timestamp => {
                r.unit = try unitOf(try t.int(i16, 0, 0));
                r.width = 8;
                r.type = .{ .kind = .timestamp, .form = if ((try t.list(1, 1)).len > 0) .zoned else .text };
            },
            .list, .large_list, .fixed_list, .record, .map => {
                const inner = try arena.alloc(Field, try f.count(5));
                for (inner, 0..) |*to, i| to.* = try .read(arena, try f.element(5, i), problem, depth + 1, left);
                r.inner = inner;
                if (r.kind == .record) {
                    const names = try arena.alloc([]const u8, inner.len);
                    const types = try arena.alloc(Type, inner.len);
                    for (inner, names, types, 0..) |x, *n, *to, i| {
                        for (names[0..i]) |other| if (std.ascii.eqlIgnoreCase(other, x.name)) return error.Unsupported;
                        n.* = x.name;
                        to.* = x.type;
                    }
                    if (inner.len == 0) return error.Unsupported;
                    r.type = try lists.recordOf(arena, names, types);
                } else {
                    if (inner.len != 1) return error.Damaged;
                    if (r.kind == .map) {
                        const pair = inner[0];
                        if (pair.kind != .record or pair.dictionary != null or pair.inner.len != 2) return error.Damaged;
                        r.type = try lists.mapOf(arena, pair.inner[0].type, pair.inner[1].type);
                    } else r.type = try lists.listOf(arena, inner[0].type);
                    if (r.kind == .fixed_list) {
                        r.size = std.math.cast(u31, try t.int(i32, 0, 0)) orelse return error.Damaged;
                        if (r.size == 0) return error.Unsupported;
                    }
                }
            },
            else => return error.Unsupported,
        }
        if (try f.inner(4)) |d| {
            if (r.kind.isNested()) return error.Unsupported;
            const width, const signed = if (try d.inner(1)) |x| try intOf(x) else .{ 4, true };
            r.dictionary = .{ .id = try d.int(i64, 0, 0), .width = width, .signed = signed };
        }
        return r;
    }

    fn intOf(t: Fields) Damaged!struct { u8, bool } {
        const bits = try t.int(i32, 0, 0);
        if (bits != 8 and bits != 16 and bits != 32 and bits != 64) return error.Damaged;
        return .{ @intCast(@divExact(bits, 8)), try t.int(u8, 1, 0) != 0 };
    }

    fn unitOf(unit: i16) Damaged!i64 {
        return switch (unit) {
            0 => 1_000_000,
            1 => 1000,
            2 => 1,
            3 => -1000,
            else => error.Damaged,
        };
    }

    /// How many buffers a batch has for it, and `more` for texts that lie elsewhere.
    fn buffers(f: Field, more: usize) usize {
        if (f.dictionary != null) return 2;
        if (f.kind == .null) return 0;
        if (f.kind == .record or f.kind == .fixed_list) return 1;
        return if (f.kind.isView()) 2 + more else if (f.kind.isText()) 3 else 2;
    }

    /// How many fields it is, with those inside.
    fn nodes(f: *const Field) usize {
        var n: usize = 1;
        if (f.dictionary == null) for (f.inner) |*x| {
            n += x.nodes();
        };
        return n;
    }
};

/// Where a field is in a batch: the numbers of its first node, buffer, and buffer count.
const Cursor = struct { node: usize = 0, buffer: usize = 0, view: usize = 0 };

/// Some rows of all columns, or the values of a dictionary.
const Batch = struct {
    rows: usize,
    head: Fields,
    codec: codec.Codec = .none,
    /// Where its buffers are in the file.
    body: usize,
    size: usize,
    dictionary: i64 = 0,
    delta: bool = false,

    fn read(head: Fields, body: usize, size: usize) Damaged!Batch {
        const rows = try head.int(i64, 0, 0);
        if (rows < 0 or rows > std.math.maxInt(u32) - 1) return error.Damaged;
        var b: Batch = .{ .rows = @intCast(rows), .head = head, .body = body, .size = size };
        if (try head.inner(3)) |c| b.codec = switch (try c.int(u8, 0, 0)) {
            0 => .lz4_frame,
            1 => .zstd,
            else => return error.Damaged,
        };
        return b;
    }

    /// Where the buffer is in the file, and its length.
    fn buffer(b: *const Batch, i: usize) Damaged![2]usize {
        const all = try b.head.list(2, 16);
        const at = std.math.cast(usize, try readAt(i64, all, 16 * i)) orelse return error.Damaged;
        const n = std.math.cast(usize, try readAt(i64, all, 16 * i + 8)) orelse return error.Damaged;
        if (at > b.size or n > b.size - at) return error.Damaged;
        return .{ b.body + at, n };
    }

    /// How many values a field has.
    fn length(b: *const Batch, node: usize) Damaged!usize {
        const n = try readAt(i64, try b.head.list(1, 16), 16 * node);
        return if (n < 0 or n > std.math.maxInt(u32) - 1) error.Damaged else @intCast(n);
    }

    /// The first buffer of a field, and how many it has. Moves to the first field inside of it, or
    /// to the next one.
    fn step(b: *const Batch, f: *const Field, c: *Cursor) Damaged![2]usize {
        var more: usize = 0;
        if (f.dictionary == null and f.kind.isView()) {
            more = std.math.cast(u32, try readAt(i64, try b.head.list(4, 8), 8 * c.view)) orelse return error.Damaged;
            c.view += 1;
        }
        const place = [2]usize{ c.buffer, f.buffers(more) };
        c.buffer += place[1];
        c.node += 1;
        return place;
    }

    fn skip(b: *const Batch, f: *const Field, c: *Cursor) Damaged!void {
        _ = try b.step(f, c);
        if (f.dictionary == null) for (f.inner) |*x| try b.skip(x, c);
    }

    fn cursorOf(b: *const Batch, fields: []const Field, column: usize) Damaged!Cursor {
        var c: Cursor = .{};
        for (fields[0..column]) |*f| try b.skip(f, &c);
        return c;
    }

    /// Whether the file can have what the head says. To ask before there is memory for it.
    fn check(b: *const Batch, fields: []const Field) Damaged!void {
        var c: Cursor = .{};
        var some = false;
        for (fields) |*f| {
            if (try b.length(c.node) != b.rows) return error.Damaged;
            if (try b.checkField(f, &c)) some = true;
        }
        if (!some and b.rows > most_nothing) return error.Damaged;
    }

    /// Nothing in a file says that so many NULLs are right.
    const most_nothing = 1 << 24;

    /// Whether there are bytes for each value.
    fn checkField(b: *const Batch, f: *const Field, c: *Cursor) Damaged!bool {
        const n = try b.length(c.node);
        const place = try b.step(f, c);
        const bits: usize = if (f.dictionary) |d| @as(usize, d.width) * 8 else switch (f.kind) {
            .boolean => 1,
            .binary, .utf8, .list, .map => 32,
            .large_binary, .large_utf8, .large_list => 64,
            .binary_view, .utf8_view => 128,
            else => @as(usize, f.width) * 8,
        };
        var some = bits > 0;
        if (bits > 0) {
            _, const size = try b.buffer(place[0] + 1);
            if (!b.codec.canGive(size, n * bits / 8)) return error.Damaged;
        }
        if (f.dictionary == null) for (f.inner) |*x| {
            const inner = try b.length(c.node);
            if (f.kind == .record and inner != n) return error.Damaged;
            if (f.kind == .fixed_list and inner < n * f.size) return error.Damaged;
            const backed = try b.checkField(x, c);
            if (!backed and inner > most_nothing) return error.Damaged;
            some = some or backed;
        };
        return some;
    }
};

pub const File = struct {
    arena: Allocator,
    source: csv.Source,
    fields: []Field = &.{},
    batches: std.ArrayList(Batch) = .empty,
    dictionaries: std.ArrayList(Batch) = .empty,
    rows: usize = 0,

    /// Reads all heads. `problem` gets the name of a column with a type that is not supported.
    fn open(arena: Allocator, source: csv.Source, problem: *[]const u8) (Failure || error{ReadFailed})!File {
        var f: File = .{ .arena = arena, .source = source };
        const size = source.size();
        var start: [8]u8 = @splat(0);
        if (size < start.len) return error.Damaged;
        try source.read(0, &start);
        if (!std.mem.eql(u8, start[0..magic.len], magic)) {
            // A stream, which has nothing at its end that says where its parts are.
            var at: usize = 0;
            while (at < size) at = try f.message(at, problem) orelse break;
        } else {
            var end: [4 + magic.len]u8 = undefined;
            if (size < start.len + end.len) return error.Damaged;
            try source.read(size - end.len, &end);
            const n = std.mem.readInt(u32, end[0..4], .little);
            if (!std.mem.eql(u8, end[4..], magic) or n > size - start.len - end.len) return error.Damaged;
            const bytes = try arena.alloc(u8, n);
            try source.read(size - end.len - n, bytes);
            const footer = try Fields.root(bytes);
            try f.schema(try footer.inner(1) orelse return error.Damaged, problem);
            for ([_]usize{ 2, 3 }) |i| {
                const blocks = try footer.list(i, 24);
                for (0..blocks.len / 24) |k|
                    _ = try f.message(std.math.cast(usize, try readAt(i64, blocks, 24 * k)) orelse return error.Damaged, problem);
            }
        }
        if (f.fields.len == 0) return error.Damaged;
        for (f.batches.items) |*b| {
            try b.check(f.fields);
            f.rows += b.rows;
        }
        if (f.rows > std.math.maxInt(u32) - 1) return error.Damaged;
        return f;
    }

    /// Where the next one starts. Null after the last one.
    fn message(f: *File, from: usize, problem: *[]const u8) (Failure || error{ReadFailed})!?usize {
        const size = f.source.size();
        var at = from;
        var number: [4]u8 = undefined;
        if (at > size or size - at < 8) return error.Damaged;
        try f.source.read(at, &number);
        at += 4;
        // Old files have no mark in front of the size.
        if (std.mem.readInt(u32, &number, .little) == std.math.maxInt(u32)) {
            try f.source.read(at, &number);
            at += 4;
        }
        const n = std.mem.readInt(u32, &number, .little);
        if (n == 0) return null;
        if (n > size - at) return error.Damaged;
        const bytes = try f.arena.alloc(u8, n);
        try f.source.read(at, bytes);
        at += n;
        const m = try Fields.root(bytes);
        const body = std.math.cast(usize, try m.int(i64, 3, 0)) orelse return error.Damaged;
        if (body > size - at) return error.Damaged;
        const head = try m.inner(2) orelse return error.Damaged;
        switch (@as(Head, @enumFromInt(try m.int(u8, 1, 0)))) {
            // A file has it at its end too.
            .schema => if (f.fields.len == 0) try f.schema(head, problem),
            .batch => try f.batches.append(f.arena, try .read(head, at, body)),
            .dictionary => {
                var b = try Batch.read(try head.inner(1) orelse return error.Damaged, at, body);
                b.dictionary = try head.int(i64, 0, 0);
                b.delta = try head.int(u8, 2, 0) != 0;
                try f.dictionaries.append(f.arena, b);
            },
            else => return error.Damaged,
        }
        return at + body;
    }

    fn schema(f: *File, s: Fields, problem: *[]const u8) Failure!void {
        if (try s.int(i16, 0, 0) != 0) {
            problem.* = "";
            return error.Unsupported;
        }
        const fields = try f.arena.alloc(Field, try s.count(1));
        // Every field takes more bytes than this.
        var left = s.bytes.len / 8;
        for (fields, 0..) |*to, i| to.* = try .read(f.arena, try s.element(1, i), problem, 0, &left);
        f.fields = fields;
    }
};

/// The values of one column.
const Values = struct {
    values: []i64,
    valid: []u64,
    nulls: usize = 0,
    /// What the values of a text stand for.
    texts: [][]const u8 = &.{},
    rows: usize = 0,
    /// Where the elements of a list end. They start at its value.
    ends: []i64 = &.{},
    /// The values of a dictionary, whose places the values are.
    words: ?*const Values = null,
    /// Whether there are places that the dictionary does not have, which are `nowhere`.
    strange: bool = false,
    inner: []Values = &.{},

    /// For a field, and those inside of it. There are as many values as `counts` says for each.
    fn all(arena: Allocator, f: *const Field, counts: []const usize, next: *usize) Allocator.Error!Values {
        const rows = counts[next.*];
        next.* += 1;
        var v: Values = try .init(arena, f.*, rows);
        if (f.dictionary != null or f.inner.len == 0) return v;
        if (f.kind != .record) v.ends = try arena.alloc(i64, rows);
        v.inner = try arena.alloc(Values, f.inner.len);
        for (v.inner, f.inner) |*to, *x| to.* = try .all(arena, x, counts, next);
        return v;
    }

    fn init(arena: Allocator, f: Field, rows: usize) Allocator.Error!Values {
        const bytes = f.type.kind == .varchar and !f.kind.isNested() and f.dictionary == null;
        const v: Values = .{
            .values = try arena.alloc(i64, rows),
            .valid = try arena.alloc(u64, table.bitWords(rows)),
            .texts = try arena.alloc([]const u8, if (bytes) rows else 0),
        };
        @memset(v.valid, std.math.maxInt(u64));
        return v;
    }
};

/// Reads a column on a thread.
const Job = struct {
    file: *const File,
    column: usize,
    arena: std.heap.ArenaAllocator,
    decoder: *codec.Decoder = undefined,
    result: table.Column = undefined,
    failure: ?(Failure || error{ReadFailed}) = null,
    problem: []const u8 = "",

    fn work(j: *Job) void {
        j.run() catch |e| {
            j.failure = e;
        };
    }

    const nowhere = std.math.minInt(i64);

    fn unsupported(j: *Job, what: []const u8) Failure {
        j.problem = what;
        return error.Unsupported;
    }

    fn run(j: *Job) (Failure || error{ReadFailed})!void {
        const arena = j.arena.allocator();
        j.decoder = try arena.create(codec.Decoder);
        j.decoder.* = .{};
        const file = j.file;
        const f = &file.fields[j.column];
        const counts = try arena.alloc(usize, f.nodes());
        @memset(counts, 0);
        const cursors = try arena.alloc(Cursor, file.batches.items.len);
        for (file.batches.items, cursors) |*b, *c| {
            c.* = try b.cursorOf(file.fields, j.column);
            for (counts, c.node..) |*n, node| n.* += try b.length(node);
        }
        var next: usize = 0;
        var all: Values = try .all(arena, f, counts, &next);
        for (file.batches.items, cursors) |*b, *c| try j.add(b, f, c, &all);
        try j.translate(arena, f, &all);
        if (!f.kind.isNested()) {
            if (all.words) |words| all.texts = words.texts;
            return j.finish(arena, f.*, &all);
        }
        const texts_ = try arena.alloc([]const u8, all.rows);
        const values = try arena.alloc(i64, all.rows);
        var scratch: std.heap.ArenaAllocator = .init(j.arena.child_allocator);
        defer scratch.deinit();
        for (texts_, values, 0..) |*to, *v, i| {
            v.* = @intCast(i);
            _ = scratch.reset(.retain_capacity);
            to.* = switch (try cellOf(scratch.allocator(), f, &all, i)) {
                .bytes => |bytes| try arena.dupe(u8, bytes),
                else => "",
            };
        }
        all.texts = texts_;
        all.values = values;
        try j.finish(arena, f.*, &all);
    }

    /// Reads dictionaries, and finds out what their numbers mean.
    fn translate(j: *Job, arena: Allocator, f: *const Field, all: *Values) (Failure || error{ReadFailed})!void {
        const d = f.dictionary orelse {
            for (f.inner, all.inner) |*x, *v| try j.translate(arena, x, v);
            return;
        };
        var plain = f.*;
        plain.dictionary = null;
        var known: usize = 0;
        var seen = false;
        for (j.file.dictionaries.items) |*b| if (b.dictionary == d.id) {
            if (seen and !b.delta) return j.unsupported("a dictionary that changes is");
            seen = true;
            try b.check(&.{plain});
            known += b.rows;
        };
        const words = try arena.create(Values);
        words.* = try .init(arena, plain, known);
        for (j.file.dictionaries.items) |*b| if (b.dictionary == d.id) {
            var c: Cursor = .{};
            try j.add(b, &plain, &c, words);
        };
        var strange = false;
        for (all.values, 0..) |*v, i| if (table.getBit(all.valid, i)) {
            if (v.* < 0 or v.* >= known) {
                // Inside of a list or struct that is NULL, the number can be anything.
                v.* = nowhere;
                strange = true;
                continue;
            }
            const at: usize = @intCast(v.*);
            if (!table.getBit(words.valid, at)) {
                table.clearBit(all.valid, i);
                all.nulls += 1;
            } else if (f.type.kind != .varchar) v.* = words.values[at];
        };
        if (strange) {
            all.strange = true;
            if (f == &j.file.fields[j.column]) return error.Damaged;
        }
        all.words = words;
    }

    /// One value, as lists and structs have it.
    fn cellOf(arena: Allocator, f: *const Field, all: *const Values, i: usize) Failure!boxed.Cell {
        if (!table.getBit(all.valid, i)) return .null;
        const v = all.values[i];
        if (!f.kind.isNested()) {
            if (all.strange and v == nowhere) return error.Damaged;
            if (f.type.kind != .varchar) return .{ .int = v };
            return .{ .bytes = (if (all.words) |words| words.texts else all.texts)[@intCast(v)] };
        }
        var out: std.ArrayList(u8) = .empty;
        if (f.kind == .record) {
            for (f.inner, all.inner) |*x, *inner| try boxed.append(arena, &out, x.type, try cellOf(arena, x, inner, i));
            return .{ .bytes = out.items };
        }
        for (@intCast(v)..@intCast(all.ends[i])) |k| {
            const cell = try cellOf(arena, &f.inner[0], &all.inner[0], k);
            if (f.kind == .map) {
                // A map has a value for each of its keys.
                const keys = &all.inner[0].inner[0];
                if (cell == .null or !table.getBit(keys.valid, k)) return error.Damaged;
            }
            try boxed.append(arena, &out, f.type.parts.?.types[0], cell);
        }
        try boxed.finish(arena, &out);
        return .{ .bytes = out.items };
    }

    fn finish(j: *Job, arena: Allocator, f: Field, all: *Values) Allocator.Error!void {
        var min: i64 = std.math.maxInt(i64);
        var max: i64 = std.math.minInt(i64);
        for (all.values, 0..) |v, i| if (all.nulls == 0 or table.getBit(all.valid, i)) {
            min = @min(min, v);
            max = @max(max, v);
        };
        if (min > max) {
            min = 0;
            max = 0;
        }
        if (all.nulls > 0) for (all.values, 0..) |*v, i| if (!table.getBit(all.valid, i)) {
            v.* = min;
        };
        j.result = .{ .name = f.name, .type = f.type, .values = .{ .w64 = all.values }, .min = min, .max = max, .valid = if (all.nulls > 0) all.valid else null };
        if (f.type.kind != .varchar) return;
        // Codes of NULLs need a text too, even if there is none.
        if (all.texts.len == 0) all.texts = try arena.dupe([]const u8, &.{""});
        const strings = try arena.create(table.Strings);
        const equal = try arena.create(table.Equal);
        equal.* = .unknown;
        strings.* = .{ .items = all.texts, .repeats = equal, .temporary = true };
        j.result.strings = strings;
    }

    /// Adds the values of a batch, and moves behind the field.
    fn add(j: *Job, b: *const Batch, f: *const Field, c: *Cursor, to: *Values) (Failure || error{ReadFailed})!void {
        const n = try b.length(c.node);
        const place = try b.step(f, c);
        if (f.dictionary) |d| {
            const codes: Field = .{ .name = "", .kind = .int, .type = .{ .kind = .bigint }, .width = d.width, .signed = d.signed };
            return j.fill(b, place, codes, n, to);
        }
        if (f.kind == .null) {
            for (to.rows..to.rows + n) |i| {
                to.values[i] = 0;
                table.clearBit(to.valid, i);
            }
            to.nulls += n;
            to.rows += n;
            return;
        }
        try j.fill(b, place, f.*, n, to);
        for (f.inner, to.inner) |*x, *inner| try j.add(b, x, c, inner);
    }

    /// Where the elements of lists are, which is behind those of the batches before.
    fn places(f: Field, data: []const u8, from: usize, n: usize, to: *Values) Damaged!void {
        const values = to.values[from..][0..n];
        if (f.kind == .record) return @memset(values, 0);
        const base: i64 = @intCast(to.inner[0].rows);
        if (f.kind == .fixed_list) {
            for (values, to.ends[from..][0..n], 0..) |*v, *end, i| {
                v.* = base + @as(i64, @intCast(i * f.size));
                end.* = v.* + @as(i64, @intCast(f.size));
            }
            return;
        }
        const width: usize = if (f.kind == .large_list) 8 else 4;
        if (data.len / width < n + 1) return error.Damaged;
        // How many elements there are in the batch, the next step has to say. All have to be there.
        const most = to.inner[0].values.len - to.inner[0].rows;
        var start: i64 = 0;
        for (0..n + 1) |i| {
            const end = if (width == 8) std.mem.readInt(i64, data[8 * i ..][0..8], .little) else std.mem.readInt(i32, data[4 * i ..][0..4], .little);
            if (end < start or end > most) return error.Damaged;
            if (i > 0) {
                values[i - 1] = base + start;
                to.ends[from + i - 1] = base + end;
            }
            start = end;
        }
    }

    fn buffer(j: *Job, b: *const Batch, i: usize) (Failure || error{ReadFailed})![]const u8 {
        const arena = j.arena.allocator();
        const at, const n = try b.buffer(i);
        const bytes = try arena.alloc(u8, n);
        try j.file.source.read(at, bytes);
        if (b.codec == .none or n == 0) return bytes;
        const size = try readAt(i64, bytes, 0);
        if (size == -1) return bytes[8..];
        if (size < 0 or !b.codec.canGive(n - 8, @intCast(size))) return error.Damaged;
        const out = try arena.alloc(u8, @intCast(size));
        try j.decoder.decompress(b.codec, bytes[8..], out);
        return out;
    }

    /// Adds the own values of a field.
    fn fill(j: *Job, b: *const Batch, place: [2]usize, f: Field, n: usize, to: *Values) (Failure || error{ReadFailed})!void {
        const from = to.rows;
        to.rows += n;
        if (n == 0) return;
        const bits = try j.buffer(b, place[0]);
        const data = if (place[1] > 1) try j.buffer(b, place[0] + 1) else "";
        if (bits.len > 0) {
            if (bits.len < (n + 7) / 8) return error.Damaged;
            for (0..n) |i| if (bits[i / 8] >> @intCast(i % 8) & 1 == 0) {
                table.clearBit(to.valid, from + i);
                to.nulls += 1;
            };
        }
        if (f.kind.isNested()) return places(f, data, from, n, to);
        const out = to.values[from..][0..n];
        if (f.kind.isText()) return j.texts(b, place, f, data, from, n, to);
        if (f.kind == .boolean) {
            if (data.len < (n + 7) / 8) return error.Damaged;
            for (out, 0..) |*v, i| v.* = data[i / 8] >> @intCast(i % 8) & 1;
            return;
        }
        if (data.len / f.width < n) return error.Damaged;
        if (f.kind == .decimal) return j.decimals(f, data, from, to);
        if (f.kind == .floating) {
            for (out, 0..) |*v, i| v.* = if (f.width == 8) std.mem.readInt(i64, data[8 * i ..][0..8], .little) else @bitCast(@as(f64, @as(f32, @bitCast(std.mem.readInt(u32, data[4 * i ..][0..4], .little)))));
            return;
        }
        inline for (.{ i8, i16, i32, i64, u8, u16, u32, u64 }) |T| {
            if (@sizeOf(T) == f.width and (@typeInfo(T).int.signedness == .signed) == f.signed) for (out, 0..) |*v, i| {
                v.* = @bitCast(@as(if (T == u64) u64 else i64, std.mem.readInt(T, data[@sizeOf(T) * i ..][0..@sizeOf(T)], .little)));
            };
        }
        try j.settle(f, from, out, to.valid);
    }

    /// Changes units, and checks that all values are in the range of the type.
    fn settle(j: *Job, f: Field, from: usize, out: []i64, valid: []const u64) Failure!void {
        const limits: [2]i64 = switch (f.type.kind) {
            .date => .{ -table.max_days, table.max_days },
            .timestamp => .{ -table.max_days * table.day_micros, table.max_days * table.day_micros },
            .time => .{ 0, table.day_micros },
            else => if (f.signed or f.width < 8) return else .{ 0, std.math.maxInt(i64) },
        };
        for (out, from..) |*v, i| if (table.getBit(valid, i)) {
            if (f.unit > 1) v.* = std.math.mul(i64, v.*, f.unit) catch return j.unsupported("a time that far away is");
            if (f.unit < 0) v.* = if (f.type.kind == .date) @divFloor(v.*, -f.unit) else std.math.divExact(i64, v.*, -f.unit) catch return j.unsupported("a time with nanoseconds is");
            if (v.* < limits[0] or v.* > limits[1]) return j.unsupported(if (f.type.kind == .bigint) "an integer above 63 bits is" else "a time that far away is");
        };
    }

    fn decimals(j: *Job, f: Field, data: []const u8, from: usize, to: *Values) Failure!void {
        const wide = f.type.kind == .varchar;
        const limit = boxed.power(f.type.precision);
        const bytes = try j.arena.allocator().alloc([16]u8, if (wide) data.len / 16 else 0);
        for (0..data.len / 16) |i| {
            if (from + i >= to.rows) break;
            var v = std.mem.readInt(i128, data[16 * i ..][0..16], .little);
            if (!table.getBit(to.valid, from + i)) v = 0;
            if (v <= -limit or v >= limit) return error.Damaged;
            if (wide) {
                bytes[i] = boxed.putWide(v);
                to.values[from + i] = @intCast(from + i);
                to.texts[from + i] = &bytes[i];
            } else to.values[from + i] = @intCast(v);
        }
    }

    fn texts(j: *Job, b: *const Batch, place: [2]usize, f: Field, data: []const u8, from: usize, n: usize, to: *Values) (Failure || error{ReadFailed})!void {
        const out = to.texts[from..][0..n];
        for (to.values[from..][0..n], from..) |*v, i| v.* = @intCast(i);
        if (f.kind.isView()) {
            if (data.len / 16 < n) return error.Damaged;
            const others = try j.arena.allocator().alloc([]const u8, place[1] - 2);
            for (others, 2..) |*o, i| o.* = try j.buffer(b, place[0] + i);
            for (out, 0..) |*text, i| {
                text.* = "";
                if (!table.getBit(to.valid, from + i)) continue;
                const view = data[16 * i ..][0..16];
                const size = std.mem.readInt(u32, view[0..4], .little);
                if (size <= 12) {
                    text.* = view[4..][0..size];
                    continue;
                }
                const which = std.mem.readInt(u32, view[8..12], .little);
                const at = std.mem.readInt(u32, view[12..16], .little);
                if (which >= others.len or at > others[which].len or size > others[which].len - at) return error.Damaged;
                text.* = others[which][at..][0..size];
            }
        } else {
            const large = f.kind == .large_utf8 or f.kind == .large_binary;
            const width: usize = if (large) 8 else 4;
            if (data.len / width < n + 1) return error.Damaged;
            const all = try j.buffer(b, place[0] + 2);
            var start: usize = 0;
            for (0..n + 1) |i| {
                const end: usize = if (large) std.math.cast(usize, std.mem.readInt(u64, data[8 * i ..][0..8], .little)) orelse return error.Damaged else std.mem.readInt(u32, data[4 * i ..][0..4], .little);
                if (end > all.len or (i > 0 and end < start)) return error.Damaged;
                if (i > 0) out[i - 1] = if (table.getBit(to.valid, from + i - 1)) all[start..end] else "";
                start = end;
            }
        }
        if (f.type.isText()) for (out) |text| if (!std.unicode.utf8ValidateSlice(text)) return error.Damaged;
    }
};

/// A file in memory.
pub const Loaded = struct {
    table: table.Table,
    jobs: []Job,

    pub fn deinit(l: *const Loaded) void {
        for (l.jobs) |*j| j.arena.deinit();
    }
};

/// All columns and rows of a file. What is not in the arenas of the jobs is on `arena`.
pub fn read(gpa: Allocator, arena: Allocator, pool: *Pool, diag: *sql.Diagnostic, source: csv.Source, path: []const u8) sql.Error!Loaded {
    var problem: []const u8 = "";
    const file = File.open(arena, source, &problem) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ReadFailed => return diag.fail("{s} could not be read to its end", .{path}),
        error.Damaged => return diag.fail("{s} is not an Arrow file, or is damaged", .{path}),
        error.Unsupported => return if (problem.len == 0) diag.fail("{s} has numbers whose bytes are in the other order, which is not supported", .{path}) else diag.fail("the type of the column {s} in {s} is not supported yet", .{ problem, path }),
    };
    const columns = try arena.alloc(table.Column, file.fields.len);
    const jobs = try arena.alloc(Job, file.fields.len);
    for (jobs, 0..) |*j, i| j.* = .{ .file = &file, .column = i, .arena = .init(gpa) };
    errdefer for (jobs) |*j| j.arena.deinit();
    pool.parallel(Job, jobs, Job.work);
    for (columns, jobs, file.fields) |*c, *j, f| {
        if (j.failure) |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ReadFailed => return diag.fail("{s} could not be read to its end", .{path}),
            error.Damaged => return diag.fail("{s} is damaged in the column {s}", .{ path, f.name }),
            error.Unsupported => return diag.fail("{s} not supported yet, and the column {s} of {s} has one", .{ j.problem, f.name, path }),
        };
        c.* = j.result;
    }
    return .{ .table = .{ .name = "", .columns = columns, .rows = file.rows }, .jobs = jobs };
}

// --- Writing

/// How a column is in a file.
const Stored = struct {
    kind: Kind,
    type: Type,
    width: u8 = 0,
    inner: []Stored = &.{},

    fn of(arena: Allocator, c: *const table.Column, rows: usize) Allocator.Error!Stored {
        var t = c.declaredType();
        // What was computed can be too large for the type that it comes from.
        if (t.kind == .bigint and rows > 0 and (c.min < t.range()[0] or c.max > t.range()[1])) t.bits = 64;
        // The places of texts and elements have 32 bits, unless there is too much for them.
        var size: usize = 0;
        if (t.kind == .varchar) for (0..rows) |row| {
            size += textAt(c, row).len;
        };
        var k: Stored = try .ofType(arena, t, size > std.math.maxInt(i32));
        if (k.kind.isNested() and hasSmall(t)) {
            var scratch: std.heap.ArenaAllocator = .init(arena);
            defer scratch.deinit();
            for (0..rows) |row| if (there(c, row)) {
                _ = scratch.reset(.retain_capacity);
                try k.widen(scratch.allocator(), .{ .bytes = textAt(c, row) });
            };
        }
        return k;
    }

    fn hasSmall(t: Type) bool {
        if (t.kind == .bigint) return t.bits != 0 and t.bits < 63;
        if (t.kind == .varchar) if (t.parts) |parts| for (parts.types) |x| if (hasSmall(x)) return true;
        return false;
    }

    /// The same inside of lists and structs, where only a look at all values tells.
    fn widen(k: *Stored, arena: Allocator, cell: boxed.Cell) Allocator.Error!void {
        if (cell == .null or !hasSmall(k.type)) return;
        if (k.type.kind == .bigint) {
            if (cell.int >= k.type.range()[0] and cell.int <= k.type.range()[1]) return;
            k.type.bits = 64;
            k.width = 8;
            return;
        }
        var x: boxed.Elements = .{ .arena = arena, .type = k.type, .bytes = cell.bytes };
        while (try x.next()) |element| try k.inner[if (k.kind == .record) x.index - 1 else 0].widen(arena, element);
    }

    fn ofType(arena: Allocator, t: Type, large: bool) Allocator.Error!Stored {
        return switch (t.kind) {
            .bigint => .{ .kind = .int, .type = t, .width = if (t.bits == 0) 8 else (t.bits + 7) / 8 - @intFromBool(t.isUnsigned() and t.bits != 63) },
            .double => .{ .kind = .floating, .type = t, .width = if (t.bits == 32) 4 else 8 },
            .decimal => .{ .kind = .decimal, .type = t, .width = 16 },
            .date => .{ .kind = .date, .type = t, .width = 4 },
            .time => .{ .kind = .time, .type = t, .width = 8 },
            .timestamp => .{ .kind = .timestamp, .type = t, .width = 8 },
            .boolean => .{ .kind = .boolean, .type = t },
            .varchar => switch (t.form) {
                .wide => .{ .kind = .decimal, .type = t, .width = 16 },
                .list, .record, .map => nested: {
                    const types = t.parts.?.types;
                    const inner = try arena.alloc(Stored, types.len);
                    for (inner, types) |*to, x| to.* = try .ofType(arena, x, large);
                    // Maps have no way to say that they are large.
                    const wide = large and t.form == .list;
                    break :nested .{ .kind = if (t.form == .record) .record else if (t.form == .map) .map else if (wide) .large_list else .list, .type = t, .width = if (wide) 8 else 4, .inner = inner };
                },
                else => .{ .kind = if (t.isText()) (if (large) .large_utf8 else .utf8) else if (large) .large_binary else .binary, .type = t, .width = if (large) 8 else 4 },
            },
        };
    }

    fn write(k: Stored, b: *Builder, name: []const u8, can_be_null: bool) Allocator.Error!usize {
        const zone = if (k.kind == .timestamp and k.type.isZoned()) try b.text(zones.of(k.type).name) else 0;
        const inner = try b.arena.alloc(usize, k.inner.len);
        for (inner, k.inner, 0..) |*to, x, i| to.* = switch (k.kind) {
            .record => try x.write(b, k.type.parts.?.names[i], can_be_null or i > 0),
            // The structs of a map, and their keys, are always there.
            .map => try x.write(b, "entries", false),
            else => try x.write(b, "item", true),
        };
        const child = try b.references(inner);
        const label = try b.text(name);
        var start = b.out.items.len;
        const t = switch (k.kind) {
            .int => t: {
                const signed = try b.int(@as(u8, @intFromBool(!k.type.isUnsigned())));
                break :t try b.fields(start, &.{ try b.int(@as(i32, k.width) * 8), signed });
            },
            .floating => try b.fields(start, &.{try b.int(@as(i16, if (k.width == 4) 1 else 2))}),
            .decimal => t: {
                const bits = try b.int(@as(i32, 128));
                const scale = try b.int(@as(i32, k.type.scale));
                break :t try b.fields(start, &.{ try b.int(@as(i32, k.type.precision)), scale, bits });
            },
            .date => try b.fields(start, &.{try b.int(@as(i16, 0))}),
            .time => t: {
                const bits = try b.int(@as(i32, 64));
                break :t try b.fields(start, &.{ try b.int(@as(i16, 2)), bits });
            },
            .timestamp => t: {
                const place = if (zone > 0) try b.reference(zone) else 0;
                break :t try b.fields(start, &.{ try b.int(@as(i16, 2)), place });
            },
            else => try b.fields(start, &.{}),
        };
        start = b.out.items.len;
        const children = try b.reference(child);
        const of_type = try b.reference(t);
        const named = try b.reference(label);
        const kind = try b.int(@as(u8, @intFromEnum(k.kind)));
        const nullable = try b.int(@as(u8, @intFromBool(can_be_null)));
        return b.fields(start, &.{ named, nullable, kind, of_type, 0, children });
    }
};

fn valueAt(c: *const table.Column, row: usize) i64 {
    return switch (c.values) {
        inline else => |items| items[row],
    };
}

fn there(c: *const table.Column, row: usize) bool {
    return c.valid == null or table.getBit(c.valid.?, row);
}

fn textAt(c: *const table.Column, row: usize) []const u8 {
    return if (there(c, row)) c.strings.?.items[@intCast(valueAt(c, row))] else "";
}

/// One column of one batch, made on a thread.
const Chunk = struct {
    column: *const table.Column,
    kind: Stored,
    how: codec.Codec,
    from: usize,
    to: usize,
    arena: std.heap.ArenaAllocator,
    /// The number of values and of NULLs of the column, and of all that are inside.
    nodes: std.ArrayList(i64) = .empty,
    buffers: std.ArrayList([]const u8) = .empty,
    failed: bool = false,

    fn work(c: *Chunk) void {
        c.make() catch {
            c.failed = true;
        };
    }

    /// The rows of a column.
    const Rows = struct {
        column: *const table.Column,
        from: usize,

        fn has(r: Rows, i: usize) bool {
            return there(r.column, r.from + i);
        }

        fn int(r: Rows, i: usize) i64 {
            return valueAt(r.column, r.from + i);
        }

        fn bytes(r: Rows, i: usize) []const u8 {
            return textAt(r.column, r.from + i);
        }
    };

    /// Values from inside of lists and structs.
    const Cells = struct {
        items: []const boxed.Cell,

        fn has(r: Cells, i: usize) bool {
            return r.items[i] != .null;
        }

        fn int(r: Cells, i: usize) i64 {
            return r.items[i].int;
        }

        fn bytes(r: Cells, i: usize) []const u8 {
            return if (r.items[i] == .bytes) r.items[i].bytes else "";
        }
    };

    fn put(c: *Chunk, k: *const Stored, from: anytype, n: usize) Allocator.Error!void {
        const arena = c.arena.allocator();
        var nulls: usize = 0;
        for (0..n) |i| nulls += @intFromBool(!from.has(i));
        try c.nodes.appendSlice(arena, &.{ @intCast(n), @intCast(nulls) });
        var known: []const u8 = "";
        if (nulls > 0) {
            const bits = try arena.alloc(u8, (n + 7) / 8);
            @memset(bits, 0);
            for (0..n) |i| bits[i / 8] |= @as(u8, @intFromBool(from.has(i))) << @intCast(i % 8);
            known = bits;
        }
        try c.buffers.append(arena, known);
        const width: usize = k.width;
        if (k.kind.isNested()) {
            var cells: std.ArrayList(boxed.Cell) = .empty;
            if (k.kind == .record) {
                // One field after the other, while the values have them side by side.
                const all = try arena.alloc(boxed.Cell, n * k.inner.len);
                @memset(all, .null);
                for (0..n) |i| if (from.has(i)) {
                    var x: boxed.Elements = .{ .arena = arena, .type = k.type, .bytes = from.bytes(i) };
                    while (try x.next()) |cell| all[(x.index - 1) * n + i] = cell;
                };
                for (k.inner, 0..) |*inner, i| try c.put(inner, Cells{ .items = all[i * n ..][0..n] }, n);
                return;
            }
            const ends = try arena.alloc(u8, (n + 1) * width);
            for (0..n + 1) |i| {
                if (i > 0 and from.has(i - 1)) {
                    var x: boxed.Elements = .{ .arena = arena, .type = k.type, .bytes = from.bytes(i - 1) };
                    while (try x.next()) |cell| try cells.append(arena, cell);
                }
                if (width == 8) std.mem.writeInt(u64, ends[8 * i ..][0..8], cells.items.len, .little) else std.mem.writeInt(u32, ends[4 * i ..][0..4], @intCast(cells.items.len), .little);
            }
            try c.buffers.append(arena, ends);
            return c.put(&k.inner[0], Cells{ .items = cells.items }, cells.items.len);
        }
        if (k.kind.isText()) {
            const ends = try arena.alloc(u8, (n + 1) * width);
            var texts: std.ArrayList(u8) = .empty;
            for (0..n + 1) |i| {
                if (i > 0) try texts.appendSlice(arena, from.bytes(i - 1));
                if (width == 8) std.mem.writeInt(u64, ends[8 * i ..][0..8], texts.items.len, .little) else std.mem.writeInt(u32, ends[4 * i ..][0..4], @intCast(texts.items.len), .little);
            }
            return c.buffers.appendSlice(arena, &.{ ends, texts.items });
        }
        if (k.kind == .boolean) {
            const bits = try arena.alloc(u8, (n + 7) / 8);
            @memset(bits, 0);
            for (0..n) |i| bits[i / 8] |= @as(u8, @intFromBool(from.has(i) and from.int(i) != 0)) << @intCast(i % 8);
            return c.buffers.append(arena, bits);
        }
        const out = try arena.alloc(u8, n * width);
        for (0..n) |i| {
            const is_there = from.has(i);
            const wide = k.type.kind == .varchar;
            const v: i64 = if (is_there and !wide) from.int(i) else 0;
            const to = out[i * width ..];
            switch (k.kind) {
                .decimal => std.mem.writeInt(i128, to[0..16], if (!wide) v else if (is_there) boxed.wideOf(from.bytes(i)) else 0, .little),
                .floating => if (width == 4) std.mem.writeInt(u32, to[0..4], @bitCast(@as(f32, @floatCast(@as(f64, @bitCast(v))))), .little) else std.mem.writeInt(i64, to[0..8], v, .little),
                else => switch (width) {
                    1 => to[0] = @truncate(@as(u64, @bitCast(v))),
                    2 => std.mem.writeInt(i16, to[0..2], @truncate(v), .little),
                    4 => std.mem.writeInt(i32, to[0..4], @truncate(v), .little),
                    else => std.mem.writeInt(i64, to[0..8], v, .little),
                },
            }
        }
        try c.buffers.append(arena, out);
    }

    fn make(c: *Chunk) Allocator.Error!void {
        const arena = c.arena.allocator();
        try c.put(&c.kind, Rows{ .column = c.column, .from = c.from }, c.to - c.from);
        if (c.how != .none) for (c.buffers.items) |*b| if (b.len > 0) {
            const packed_ = try compress(arena, c.how, b.*);
            const smaller = packed_.len < b.len;
            const out = try arena.alloc(u8, 8 + if (smaller) packed_.len else b.len);
            std.mem.writeInt(i64, out[0..8], if (smaller) @intCast(b.len) else -1, .little);
            @memcpy(out[8..], if (smaller) packed_ else b.*);
            b.* = out;
        };
    }
};

fn schemaOf(b: *Builder, kinds: []const Stored, t: *const table.Table) Allocator.Error!usize {
    const fields = try b.arena.alloc(usize, kinds.len);
    for (fields, kinds, t.columns) |*f, k, c| f.* = try k.write(b, c.name, true);
    const all = try b.references(fields);
    const start = b.out.items.len;
    return b.fields(start, &.{ 0, try b.reference(all) });
}

const version: i16 = 4; // the fifth

/// The mark, the size and the head of a message.
fn messageOf(b: *Builder, kind: Head, head: usize, body: usize) Allocator.Error![]const u8 {
    const start = b.out.items.len;
    const size = try b.int(@as(i64, @intCast(body)));
    const place = try b.reference(head);
    const number = try b.int(version);
    const what = try b.int(@as(u8, @intFromEnum(kind)));
    const bytes = try b.finish(try b.fields(start, &.{ number, what, place, size }));
    const all = try b.arena.alloc(u8, 8 + bytes.len);
    std.mem.writeInt(u32, all[0..4], std.math.maxInt(u32), .little);
    std.mem.writeInt(u32, all[4..8], @intCast(bytes.len), .little);
    @memcpy(all[8..], bytes);
    return all;
}

/// Where buffers start, so that other programs can use them in place.
const alignment = 64;

/// Writes a table as an Arrow file.
pub fn write(gpa: Allocator, pool: *Pool, t: *const table.Table, how: *const sql.Write, to: anytype) !void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const columns = t.columns.len;
    const with: codec.Codec = switch (how.compression orelse .none) {
        .zstd => .zstd,
        .lz4 => .lz4_frame,
        else => .none, // the parser refuses others
    };
    const kinds = try arena.alloc(Stored, columns);
    for (kinds, t.columns) |*k, *c| k.* = try .of(arena, c, t.rows);

    try to.put(magic ++ "\x00\x00");
    var offset: usize = 8;
    {
        var b: Builder = .{ .arena = arena };
        const bytes = try messageOf(&b, .schema, try schemaOf(&b, kinds, t), 0);
        try to.put(bytes);
        offset += bytes.len;
    }
    const zeros: [alignment]u8 = @splat(0);
    const batch_count = std.math.divCeil(usize, t.rows, how.group_rows) catch unreachable;
    const blocks = try arena.alloc(i64, 3 * batch_count);
    // Some batches at a time, so that not all of the file is in memory.
    const at_once = @max(1, 2 * pool.size() / columns);
    const chunks = try arena.alloc(Chunk, at_once * columns);
    var batch: usize = 0;
    while (batch < batch_count) {
        const n = @min(at_once, batch_count - batch);
        const some = chunks[0 .. n * columns];
        for (some, 0..) |*c, i| {
            const from = (batch + i / columns) * how.group_rows;
            c.* = .{ .column = &t.columns[i % columns], .kind = kinds[i % columns], .how = with, .from = from, .to = @min(t.rows, from +| how.group_rows), .arena = .init(gpa) };
        }
        defer for (some) |*c| c.arena.deinit();
        pool.parallel(Chunk, some, Chunk.work);
        for (some) |c| if (c.failed) return error.OutOfMemory;
        for (0..n) |i| {
            const own = some[i * columns ..][0..columns];
            const rows: i64 = @intCast(own[0].to - own[0].from);
            var nodes: std.ArrayList(i64) = .empty;
            var buffers: std.ArrayList(i64) = .empty;
            var size: usize = 0;
            for (own) |*c| {
                try nodes.appendSlice(arena, c.nodes.items);
                for (c.buffers.items) |bytes| {
                    try buffers.appendSlice(arena, &.{ @intCast(size), @intCast(bytes.len) });
                    size += std.mem.alignForward(usize, bytes.len, alignment);
                }
            }
            var b: Builder = .{ .arena = arena };
            const packed_ = if (with != .none) packed_: {
                const start = b.out.items.len;
                break :packed_ try b.fields(start, &.{try b.int(@as(u8, @intFromBool(with == .zstd)))});
            } else 0;
            const at_buffers = try b.numbers(buffers.items, 2);
            const at_nodes = try b.numbers(nodes.items, 2);
            const start = b.out.items.len;
            const count = try b.int(rows);
            const places = [_]usize{ count, try b.reference(at_nodes), try b.reference(at_buffers), if (packed_ > 0) try b.reference(packed_) else 0 };
            const head = try messageOf(&b, .batch, try b.fields(start, &places), size);
            // A block is an offset, a size of 32 bits and 32 bits of nothing, and another size.
            blocks[3 * (batch + i) ..][0..3].* = .{ @intCast(offset), @intCast(head.len), @intCast(size) };
            try to.put(head);
            for (own) |*c| for (c.buffers.items) |bytes| {
                try to.put(bytes);
                try to.put(zeros[0 .. std.mem.alignForward(usize, bytes.len, alignment) - bytes.len]);
            };
            offset += head.len + size;
        }
        batch += n;
    }
    try to.put("\xff\xff\xff\xff\x00\x00\x00\x00");
    var b: Builder = .{ .arena = arena };
    const none = try b.numbers(&.{}, 3);
    const all = try b.numbers(blocks, 3);
    const schema = try schemaOf(&b, kinds, t);
    const start = b.out.items.len;
    const places = [_]usize{ try b.reference(schema), try b.reference(none), try b.reference(all) };
    const number = try b.int(version);
    const footer = try b.finish(try b.fields(start, &.{ number, places[0], places[1], places[2] }));
    try to.put(footer);
    var size: [4]u8 = undefined;
    std.mem.writeInt(u32, &size, @intCast(footer.len), .little);
    try to.put(&size);
    try to.put(magic);
}

const testing = std.testing;

const Memory = struct {
    gpa: Allocator,
    out: std.ArrayList(u8) = .empty,

    fn put(m: *Memory, bytes: []const u8) Allocator.Error!void {
        try m.out.appendSlice(m.gpa, bytes);
    }
};

/// A column of every type that files can have, with NULLs.
fn sample(arena: Allocator, rows: usize) !table.Table {
    const word: Type = .{ .kind = .varchar };
    const small = try lists.listOf(arena, .{ .kind = .bigint, .bits = 16 });
    const pair = try lists.recordOf(arena, &.{ "x", "y" }, &.{ small, word });
    const types = [_]Type{
        small,                                try lists.listOf(arena, pair),                                     try lists.mapOf(arena, word, small), try lists.recordOf(arena, &.{ "p", "q" }, &.{ pair, .{ .kind = .boolean } }),
        .{ .kind = .bigint, .bits = 8 },      .{ .kind = .bigint, .bits = 33 },                                  .{ .kind = .bigint },                .{ .kind = .double, .bits = 32 },
        .{ .kind = .double },                 .{ .kind = .decimal, .scale = 2 },                                 .{ .kind = .date },                  .{ .kind = .timestamp },
        zones.utc.typeOf(),                   .{ .kind = .time },                                                .{ .kind = .boolean },               .{ .kind = .varchar },
        .{ .kind = .varchar, .form = .blob }, .{ .kind = .varchar, .form = .wide, .precision = 30, .scale = 4 },
    };
    const columns = try arena.alloc(table.Column, types.len);
    for (columns, types, 0..) |*c, t, k| {
        const values = try arena.alloc(i64, rows);
        const valid = try arena.alloc(u64, table.bitWords(rows));
        @memset(valid, std.math.maxInt(u64));
        for (values, 0..) |*v, i| {
            const n: i64 = @intCast((i * 7 + k) % 100);
            v.* = switch (t.kind) {
                .double => @bitCast(@as(f64, @floatFromInt(n)) / 4),
                .boolean => @mod(n, 2),
                .varchar => @intCast(i % 5),
                else => n,
            };
            if ((i + k) % 6 == 0) table.clearBit(valid, i);
        }
        c.* = .{ .name = try std.fmt.allocPrint(arena, "c{d}", .{k}), .type = t, .values = .{ .w64 = values }, .valid = valid, .max = std.math.maxInt(i64) };
        if (t.kind == .bigint) c.max = 99;
        if (t.kind == .varchar) {
            const items = try arena.alloc([]const u8, 5);
            for (items, 0..) |*text, i| text.* = if (t.parts != null) (try boxedSample(arena, t, i * 3 + 1, 0)).bytes else if (t.is(.wide)) try arena.dupe(u8, &boxed.putWide(@as(i128, @intCast(i)) * boxed.power(25) - 7)) else ([_][]const u8{ "", "a", "Zürich", "more than twelve bytes", "日本" })[i];
            const strings = try arena.create(table.Strings);
            strings.* = .{ .items = items };
            c.strings = strings;
        }
    }
    return .{ .name = "", .columns = columns, .rows = rows };
}

/// A value with some of everything inside, also NULLs, zeros and nothing.
fn boxedSample(arena: Allocator, t: Type, seed: usize, depth: usize) !boxed.Cell {
    if (depth > 0 and seed % 7 == 3) return .null;
    if (t.kind != .varchar) return .{ .int = @intCast(if (t.kind == .boolean) seed % 2 else seed * 4 % 256) };
    const parts = t.parts orelse return .{ .bytes = ([_][]const u8{ "", "a\x00b", "Zürich", "\x00" })[seed % 4] };
    var out: std.ArrayList(u8) = .empty;
    if (t.form == .record) {
        for (parts.types, 0..) |x, i| try boxed.append(arena, &out, x, try boxedSample(arena, x, seed + i, depth + 1));
        return .{ .bytes = out.items };
    }
    for (0..seed % 4) |i| {
        // Neither the pairs of a map nor their keys can be NULL.
        const cell = if (t.form != .map) try boxedSample(arena, parts.types[0], seed + i, depth + 1) else pair: {
            var pair: std.ArrayList(u8) = .empty;
            const inner = parts.types[0].parts.?.types;
            try boxed.append(arena, &pair, inner[0], .{ .bytes = try std.fmt.allocPrint(arena, "k{d}", .{i}) });
            try boxed.append(arena, &pair, inner[1], try boxedSample(arena, inner[1], seed + i, depth + 1));
            break :pair boxed.Cell{ .bytes = pair.items };
        };
        try boxed.append(arena, &out, parts.types[0], cell);
    }
    try boxed.finish(arena, &out);
    return .{ .bytes = out.items };
}

fn roundTrip(gpa: Allocator, rows: usize, compression: ?sql.Write.Compression) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const pool = try Pool.create(gpa, testing.io, 2);
    defer pool.destroy();
    const t = try sample(arena.allocator(), rows);
    var file: Memory = .{ .gpa = gpa };
    defer file.out.deinit(gpa);
    try write(gpa, pool, &t, &.{ .path = "", .format = .arrow, .group_rows = 100, .compression = compression }, &file);
    var diag: sql.Diagnostic = .{};
    const back = try read(gpa, arena.allocator(), pool, &diag, .{ .text = file.out.items }, "x");
    defer back.deinit();
    try testing.expectEqual(rows, back.table.rows);
    for (t.columns, back.table.columns) |*a, *b| {
        try testing.expectEqualStrings(a.name, b.name);
        try testing.expectEqual(a.type.kind, b.type.kind);
        try testing.expectEqual(a.type.form, b.type.form);
        if (a.type.parts != null and !a.type.isZoned()) try testing.expect(a.type.same(b.type));
        for (0..rows) |row| {
            try testing.expectEqual(there(a, row), there(b, row));
            if (!there(a, row)) continue;
            if (a.type.kind == .varchar) try testing.expectEqualStrings(textAt(a, row), textAt(b, row)) else try testing.expectEqual(valueAt(a, row), valueAt(b, row));
        }
    }
}

test "what is written can be read" {
    for ([_]usize{ 0, 1, 99, 350 }) |rows| for ([_]?sql.Write.Compression{ null, .zstd, .lz4 }) |how| try roundTrip(testing.allocator, rows, how);
}

test "Arrow files without enough memory" {
    // One thread, so that the allocations have an order.
    const Case = struct {
        fn both(gpa: Allocator) !void {
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            const pool = try Pool.create(gpa, testing.io, 1);
            defer pool.destroy();
            const t = try sample(arena.allocator(), 20);
            var file: Memory = .{ .gpa = gpa };
            defer file.out.deinit(gpa);
            try write(gpa, pool, &t, &.{ .path = "", .format = .arrow }, &file);
            var diag: sql.Diagnostic = .{};
            const back = try read(gpa, arena.allocator(), pool, &diag, .{ .text = file.out.items }, "x");
            back.deinit();
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, Case.both, .{});
}

test "a damaged Arrow file does not crash" {
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const pool = try Pool.create(gpa, testing.io, 1);
    defer pool.destroy();
    var random: std.Random.DefaultPrng = .init(7);
    const r = random.random();
    for ([_]?sql.Write.Compression{ null, .zstd, .lz4 }) |how| {
        var keep: std.heap.ArenaAllocator = .init(gpa);
        defer keep.deinit();
        const t = try sample(keep.allocator(), 40);
        var file: Memory = .{ .gpa = gpa };
        defer file.out.deinit(gpa);
        try write(gpa, pool, &t, &.{ .path = "", .format = .arrow, .compression = how }, &file);
        // Without its first 8 bytes, it is a stream.
        const whole = file.out.items;
        const bytes = try gpa.dupe(u8, whole);
        defer gpa.free(bytes);
        var refused: usize = 0;
        for (0..4000) |round| {
            @memcpy(bytes, whole);
            for (0..r.intRangeAtMost(usize, 1, 3)) |_| bytes[r.uintLessThan(usize, bytes.len)] = if (r.boolean()) r.int(u8) else @as(u8, 1) << r.int(u3);
            const from: usize = if (round % 2 == 0) 0 else 8;
            const to = if (round % 8 < 2) r.intRangeAtMost(usize, from, bytes.len) else bytes.len;
            _ = arena.reset(.retain_capacity);
            var diag: sql.Diagnostic = .{};
            const back = read(gpa, arena.allocator(), pool, &diag, .{ .text = bytes[from..to] }, "x") catch |e| switch (e) {
                error.OutOfMemory => return e,
                error.Sql => {
                    refused += 1;
                    continue;
                },
            };
            back.deinit();
        }
        try testing.expect(refused > 300);
    }
}
