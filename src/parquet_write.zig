//! Tables into Parquet files.
//!
//! Rows are cut into groups, and each column of a group is one page, made by any thread. Text that
//! repeats gets a dictionary. The footer has the smallest and largest values, so that readers can
//! leave out groups. Lists, structs and maps are taken apart into the columns of their parts, with
//! levels as `nested.zig` explains them.
const std = @import("std");
const Pool = @import("pool.zig").Pool;
const Write = @import("sql.zig").Write;
const boxed = @import("boxed.zig");
const codec = @import("codec.zig");
const compress = @import("compress.zig").compress;
const table = @import("table.zig");
const Allocator = std.mem.Allocator;
const Column = table.Column;
const Table = table.Table;

/// Numbers of the format.
const Physical = enum(u8) { boolean = 0, int32 = 1, int64 = 2, float = 4, double = 5, bytes = 6, fixed = 7 };
pub const Error = error{
    /// Parquet has no sign for the parts of an INTERVAL.
    NegativeInterval,
    /// The keys of a map cannot be NULL.
    NullInMapKey,
    /// The value of an expression does not fit into the type of its column.
    ValueOutOfRange,
    PageAbove2GB,
} || Allocator.Error;

const Encoding = struct {
    const plain = 0;
    const rle = 3;
    const dictionary = 8;
};

/// The compact protocol of Thrift.
const Thrift = struct {
    arena: Allocator,
    out: std.ArrayList(u8) = .empty,
    last: i16 = 0,

    const Kind = enum(u4) { yes = 1, no = 2, int = 5, long = 6, binary = 8, list = 9, structure = 12 };

    fn varint(t: *Thrift, given: u64) Allocator.Error!void {
        var v = given;
        while (v >= 128) : (v >>= 7) try t.out.append(t.arena, @as(u8, @truncate(v)) | 128);
        try t.out.append(t.arena, @intCast(v));
    }

    fn zigzag(t: *Thrift, v: i64) Allocator.Error!void {
        try t.varint(@bitCast((v << 1) ^ (v >> 63)));
    }

    /// Fields come in the order of their numbers, and close to each other.
    fn field(t: *Thrift, id: i16, kind: Kind) Allocator.Error!void {
        try t.out.append(t.arena, @intCast(@as(i16, id - t.last) << 4 | @intFromEnum(kind)));
        t.last = id;
    }

    fn int(t: *Thrift, id: i16, v: i64) Allocator.Error!void {
        try t.field(id, .int);
        try t.zigzag(v);
    }

    fn long(t: *Thrift, id: i16, v: i64) Allocator.Error!void {
        try t.field(id, .long);
        try t.zigzag(v);
    }

    fn truth(t: *Thrift, id: i16, v: bool) Allocator.Error!void {
        try t.field(id, if (v) .yes else .no);
    }

    fn text(t: *Thrift, id: i16, v: []const u8) Allocator.Error!void {
        try t.field(id, .binary);
        try t.element(v);
    }

    fn element(t: *Thrift, v: []const u8) Allocator.Error!void {
        try t.varint(v.len);
        try t.out.appendSlice(t.arena, v);
    }

    fn list(t: *Thrift, id: i16, kind: Kind, n: usize) Allocator.Error!void {
        try t.field(id, .list);
        if (n < 15) return t.out.append(t.arena, @intCast(n << 4 | @intFromEnum(kind)));
        try t.out.append(t.arena, @intCast(15 << 4 | @as(u8, @intFromEnum(kind))));
        try t.varint(n);
    }

    /// Give the result to `end`. Elements of lists have no field in front.
    fn begin(t: *Thrift, id: ?i16) Allocator.Error!i16 {
        if (id) |i| try t.field(i, .structure);
        defer t.last = 0;
        return t.last;
    }

    fn end(t: *Thrift, before: i16) Allocator.Error!void {
        try t.out.append(t.arena, 0);
        t.last = before;
    }
};

/// How a column is stored.
const Stored = struct {
    physical: Physical,
    type: table.Type,

    fn of(c: *const Column, rows: usize) Stored {
        var t = c.declaredType();
        // What was computed can be too large for the type that it comes from.
        if (t.kind == .bigint and rows > 0 and (c.min < t.range()[0] or c.max > t.range()[1])) t.bits = 64;
        var k: Stored = .ofType(t);
        if (t.kind == .decimal and rows > 0 and (c.min < std.math.minInt(i32) or c.max > std.math.maxInt(i32))) k.physical = .int64;
        return k;
    }

    fn ofType(t: table.Type) Stored {
        return .{ .type = t, .physical = switch (t.kind) {
            .bigint => if (t.bits <= 33) .int32 else .int64,
            .decimal => if (t.precision <= 9) .int32 else .int64,
            .date => .int32,
            .timestamp => .int64,
            .boolean => .boolean,
            .double => if (t.bits == 32) .float else .double,
            .time => .int64,
            .varchar => switch (t.form) {
                .uuid, .wide, .interval => .fixed,
                else => .bytes,
            },
        } };
    }

    /// Bytes of a `fixed` value.
    fn width(k: Stored) usize {
        return if (k.type.form == .interval) 12 else if (k.isUnsigned()) 8 else 16;
    }

    /// UBIGINT, whose bytes are those of an INT64.
    fn isUnsigned(k: Stored) bool {
        return k.type.same(.unsigned);
    }

    /// What the file says.
    fn shown(k: Stored) Physical {
        return if (k.isUnsigned()) .int64 else k.physical;
    }

    /// A value of a varchar as the file has it.
    fn bytesOf(k: Stored, text: []const u8, out: *[16]u8) Error![]const u8 {
        if (k.isUnsigned()) {
            std.mem.writeInt(u64, out[0..8], std.math.cast(u64, boxed.wideOf(text)) orelse return error.ValueOutOfRange, .little);
            return out[0..8];
        }
        switch (k.type.form) {
            // The highest byte is the first.
            .wide => std.mem.writeInt(i128, out, boxed.wideOf(text), .big),
            .uuid => {
                var n: usize = 0;
                for (text) |c| {
                    const digit = std.fmt.charToDigit(c, 16) catch continue;
                    if (n == 32) break;
                    out[n / 2] = if (n % 2 == 0) digit << 4 else out[n / 2] | digit;
                    n += 1;
                }
                if (n < 32) return error.ValueOutOfRange;
            },
            .interval => {
                const x = boxed.intervalOf(text);
                if (x.months < 0 or x.days < 0 or x.micros < 0) return error.NegativeInterval;
                std.mem.writeInt(i32, out[0..4], x.months, .little);
                std.mem.writeInt(i32, out[4..8], x.days, .little);
                // Less than a millisecond has no place there.
                std.mem.writeInt(u32, out[8..12], std.math.cast(u32, @divTrunc(x.micros, 1000)) orelse return error.ValueOutOfRange, .little);
                return out[0..12];
            },
            else => return text,
        }
        return out;
    }

    fn write(k: Stored, t: *Thrift, name: []const u8, repetition: Repetition) Allocator.Error!void {
        const before = try t.begin(null);
        try t.int(1, @intFromEnum(k.shown()));
        if (k.shown() == .fixed) try t.int(2, @intCast(k.width()));
        try t.int(3, @intFromEnum(repetition));
        try t.text(4, name);
        const converted: ?i64 = switch (k.type.kind) {
            .varchar => switch (k.type.form) {
                .text => 0,
                .wide => if (k.isUnsigned()) 14 else 5,
                .interval => 21,
                else => null,
            },
            .decimal => 5,
            .date => 6,
            .bigint => switch (k.type.bits) {
                0 => null,
                9 => 11,
                17 => 12,
                33 => 13,
                63 => 14,
                8 => 15,
                16 => 16,
                32 => 17,
                else => 18,
            },
            // The old way to say it means UTC, which these times are not.
            .timestamp, .time, .boolean, .double => null,
        };
        if (converted) |v| try t.int(6, v);
        if (converted == 5) {
            try t.int(7, k.type.scale);
            try t.int(8, k.type.precision);
        }
        // What has nothing but NULL, and UUID.
        if (k.type.isUnknown() or k.type.is(.uuid)) {
            const logical = try t.begin(10);
            try t.end(try t.begin(if (k.type.isUnknown()) 11 else 14));
            try t.end(logical);
        }
        if (k.type.kind == .timestamp or k.type.kind == .time) {
            const logical = try t.begin(10);
            const timestamp = try t.begin(if (k.type.kind == .time) 7 else 8);
            try t.truth(1, k.type.isZoned());
            const unit = try t.begin(2);
            try t.end(try t.begin(2)); // microseconds
            try t.end(unit);
            try t.end(timestamp);
            try t.end(logical);
        }
        try t.end(before);
    }
};

const Repetition = enum(u8) { required = 0, optional = 1, repeated = 2 };

/// A leaf of the tree of columns.
const Leaf = struct {
    kind: Stored,
    /// All names on the way to it.
    path: []const []const u8,
    /// The highest levels that it can have.
    definitions: u8,
    repetitions: u8,
};

/// Writes how the columns look, and collects their leaves on the way.
const Schema = struct {
    arena: Allocator,
    out: *Thrift,
    elements: usize = 0,
    leaves: std.ArrayList(Leaf) = .empty,

    fn group(s: *Schema, name: []const u8, repetition: Repetition, children: usize, kind: enum { none, map, list }) Allocator.Error!void {
        const t = s.out;
        s.elements += 1;
        const before = try t.begin(null);
        try t.int(3, @intFromEnum(repetition));
        try t.text(4, name);
        try t.int(5, @intCast(children));
        if (kind != .none) {
            try t.int(6, if (kind == .map) 1 else 3);
            const logical = try t.begin(10);
            try t.end(try t.begin(if (kind == .map) 2 else 3));
            try t.end(logical);
        }
        try t.end(before);
    }

    /// `definitions` and `repetitions` are the levels of what it is in. If there are more than 255,
    /// the levels do not fit.
    fn add(s: *Schema, before: []const []const u8, name: []const u8, k: Stored, repetition: Repetition, definitions: u8, repetitions: u8) Error!void {
        const path = try std.mem.concat(s.arena, []const u8, &.{ before, &.{name} });
        const own = std.math.add(u8, definitions, @intFromBool(repetition == .optional)) catch return error.ValueOutOfRange;
        if (!isNested(k.type)) {
            s.elements += 1;
            try k.write(s.out, name, repetition);
            return s.leaves.append(s.arena, .{ .kind = k, .path = path, .definitions = own, .repetitions = repetitions });
        }
        const parts = k.type.parts.?;
        if (k.type.form == .record) {
            try s.group(name, repetition, parts.types.len, .none);
            for (parts.types, 0..) |x, i| {
                const field = if (parts.names.len > 0) parts.names[i] else try std.fmt.allocPrint(s.arena, "element{d}", .{i + 1});
                try s.add(path, field, .ofType(x), .optional, own, repetitions);
            }
            return;
        }
        const is_map = k.type.form == .map;
        const middle = if (is_map) "key_value" else "list";
        try s.group(name, repetition, 1, if (is_map) .map else .list);
        try s.group(middle, .repeated, if (is_map) 2 else 1, .none);
        const inner = try std.mem.concat(s.arena, []const u8, &.{ path, &.{middle} });
        const below = std.math.add(u8, own, 1) catch return error.ValueOutOfRange;
        if (is_map) {
            const pair = parts.types[0].parts.?.types;
            try s.add(inner, "key", .ofType(pair[0]), .required, below, repetitions + 1);
            try s.add(inner, "value", .ofType(pair[1]), .optional, below, repetitions + 1);
        } else try s.add(inner, "element", .ofType(parts.types[0]), .optional, below, repetitions + 1);
    }
};

fn isNested(t: table.Type) bool {
    return t.is(.list) or t.is(.record) or t.is(.map);
}

/// What a part of a nested column has in one group.
const Entries = struct {
    definitions: std.ArrayList(u8) = .empty,
    repetitions: std.ArrayList(u8) = .empty,
    /// Numbers, or positions in `texts`.
    values: std.ArrayList(i64) = .empty,
    texts: std.ArrayList([]const u8) = .empty,
};

/// Takes the values of a nested column apart.
const Shredder = struct {
    arena: Allocator,
    leaves: []const Leaf,
    entries: []Entries,
    /// The next leaf.
    at: usize = 0,

    fn add(s: *Shredder, definition: u8, repetition: u8) Allocator.Error!void {
        const e = &s.entries[s.at];
        try e.definitions.append(s.arena, definition);
        if (s.leaves[s.at].repetitions > 0) try e.repetitions.append(s.arena, repetition);
        s.at += 1;
    }

    /// Notes for all leaves of a type that nothing is there.
    fn nothing(s: *Shredder, t: table.Type, definition: u8, repetition: u8) Allocator.Error!void {
        if (!isNested(t)) return s.add(definition, repetition);
        for (t.parts.?.types) |x| try s.nothing(x, definition, repetition);
    }

    /// `definition` is the level of what the value is in, and `lists` in how many lists that is.
    fn put(s: *Shredder, t: table.Type, cell: boxed.Cell, definition: u8, repetition: u8, lists: u8) Error!void {
        if (cell == .null) return s.nothing(t, definition, repetition);
        if (!isNested(t)) {
            try s.value(t, cell);
            return s.add(definition + 1, repetition);
        }
        const types = t.parts.?.types;
        var x: boxed.Elements = .{ .arena = s.arena, .type = t, .bytes = cell.bytes };
        if (t.form == .record) {
            for (types) |own| try s.put(own, try x.next() orelse .null, definition + 1, repetition, lists);
            return;
        }
        const first = s.at;
        var again = repetition;
        var empty = true;
        while (try x.next()) |element| {
            s.at = first;
            if (t.form == .map) {
                const pair = types[0].parts.?.types;
                var both: boxed.Elements = .{ .arena = s.arena, .type = types[0], .bytes = if (element == .bytes) element.bytes else "" };
                const key = try both.next() orelse .null;
                if (key == .null) return error.NullInMapKey;
                // It is always there, so it has no level of its own.
                try s.put(pair[0], key, definition + 1, again, lists + 1);
                try s.put(pair[1], try both.next() orelse .null, definition + 2, again, lists + 1);
            } else try s.put(types[0], element, definition + 2, again, lists + 1);
            again = lists + 1;
            empty = false;
        }
        if (empty) try s.nothing(t, definition + 1, repetition);
    }

    fn value(s: *Shredder, t: table.Type, cell: boxed.Cell) Error!void {
        const e = &s.entries[s.at];
        switch (cell) {
            .null => unreachable,
            .bytes => |bytes| {
                try e.values.append(s.arena, @intCast(e.texts.items.len));
                try e.texts.append(s.arena, bytes);
            },
            .int => |v| {
                const range = if (t.kind == .bigint or t.kind == .decimal) t.range() else [2]i64{ v, v };
                if (v < range[0] or v > range[1]) return error.ValueOutOfRange;
                try e.values.append(s.arena, v);
            },
        }
    }
};

/// One column of a table in one group, with all of its leaves.
const Work = struct {
    column: *const Column,
    leaves: []const Leaf,
    chunks: []Chunk,
    how: codec.Codec,
    from: usize,
    to: usize,
    arena: std.heap.ArenaAllocator,
    err: ?Error = null,

    fn work(w: *Work) void {
        w.make() catch |e| {
            w.err = e;
        };
    }

    fn make(w: *Work) Error!void {
        const arena = w.arena.allocator();
        if (!isNested(w.column.type)) {
            w.chunks[0] = .{ .column = w.column, .kind = w.leaves[0].kind, .how = w.how, .from = w.from, .to = w.to, .entries = w.to - w.from };
            return w.chunks[0].make(arena, null);
        }
        const entries = try arena.alloc(Entries, w.leaves.len);
        for (entries, w.leaves) |*e, leaf| {
            // Most have about one for each row. Growing leaves the old memory behind until the end.
            const room = (w.to - w.from) * @as(usize, if (leaf.repetitions > 0) 4 else 1);
            e.* = .{ .definitions = try .initCapacity(arena, room), .values = try .initCapacity(arena, room) };
            if (leaf.repetitions > 0) e.repetitions = try .initCapacity(arena, room);
            if (leaf.kind.type.kind == .varchar) e.texts = try .initCapacity(arena, room);
        }
        var s: Shredder = .{ .arena = arena, .leaves = w.leaves, .entries = entries };
        for (w.from..w.to) |row| {
            s.at = 0;
            const code = switch (w.column.values) {
                inline else => |items| @as(i64, items[row]),
            };
            const there = w.column.valid == null or table.getBit(w.column.valid.?, row);
            try s.put(w.column.type, if (there) .{ .bytes = w.column.strings.?.items[@intCast(code)] } else .null, 0, 0, 0);
        }
        for (w.chunks, w.leaves, entries) |*c, *leaf, *e| {
            // Only the values that are there, as a column.
            const strings = try arena.create(table.Strings);
            strings.* = .{ .items = e.texts.items };
            const column = try arena.create(Column);
            column.* = .{ .name = "", .type = leaf.kind.type, .values = .{ .w64 = e.values.items }, .strings = strings };
            c.* = .{ .column = column, .kind = leaf.kind, .how = w.how, .from = 0, .to = e.values.items.len, .entries = e.definitions.items.len };
            var levels: Thrift = .{ .arena = arena };
            if (leaf.repetitions > 0) try putLevels(&levels, e.repetitions.items, leaf.repetitions);
            try putLevels(&levels, e.definitions.items, leaf.definitions);
            try c.make(arena, levels.out.items);
        }
    }
};

/// Levels as a page has them: their size, and then runs of one value, mixed with packed ones.
fn putLevels(t: *Thrift, levels: []const u8, most: u8) Allocator.Error!void {
    const start = t.out.items.len;
    try t.out.appendNTimes(t.arena, 0, 4);
    const width: u4 = @intCast(8 - @clz(most));
    var i: usize = 0;
    while (i < levels.len) {
        const run = std.mem.indexOfNonePos(u8, levels, i, levels[i..][0..1]) orelse levels.len;
        if (run - i >= 8 or run == levels.len) {
            try t.varint((run - i) << 1);
            try t.out.append(t.arena, levels[i]);
            i = run;
            continue;
        }
        const from = i;
        while (i < levels.len and (i + 8 > levels.len or !std.mem.allEqual(u8, levels[i..][0..8], levels[i]))) i += 8;
        const groups = (i - from) / 8;
        try t.varint(groups << 1 | 1);
        var word: u32 = 0;
        var count: u5 = 0;
        for (from..i) |k| {
            word |= @as(u32, if (k < levels.len) levels[k] else 0) << count;
            count += width;
            while (count >= 8) : (count -= 8) {
                try t.out.append(t.arena, @truncate(word));
                word >>= 8;
            }
        }
    }
    std.mem.writeInt(u32, t.out.items[start..][0..4], @intCast(t.out.items.len - start - 4), .little);
}

/// One leaf of one group.
const Chunk = struct {
    column: *const Column,
    kind: Stored,
    how: codec.Codec,
    from: usize,
    to: usize,
    /// Values, and all that says that there is none.
    entries: usize,
    pages: [2][]const u8 = .{ "", "" },
    heads: [2][]const u8 = .{ "", "" },
    plain_size: usize = 0,
    nulls: usize = 0,
    /// As they are in the file.
    range: ?[2][]const u8 = null,
    dictionary: bool = false,

    fn there(c: *const Chunk, row: usize) bool {
        return c.column.valid == null or table.getBit(c.column.valid.?, row);
    }

    fn valueAt(c: *const Chunk, row: usize) i64 {
        return switch (c.column.values) {
            inline else => |items| items[row],
        };
    }

    /// The levels are given for parts of nested columns, whose values are all there.
    fn make(c: *Chunk, arena: Allocator, given: ?[]const u8) Error!void {
        const rows = c.to - c.from;
        var page: std.ArrayList(u8) = .empty;
        if (given) |levels| {
            try page.appendSlice(arena, levels);
            return c.values(arena, &page);
        }
        for (c.from..c.to) |row| c.nulls += @intFromBool(!c.there(row));
        // Which rows are there, as one bit each.
        var levels: Thrift = .{ .arena = arena };
        if (c.nulls == 0 or c.nulls == rows) {
            try levels.varint(@as(u64, rows) << 1);
            try levels.out.append(arena, @intFromBool(c.nulls == 0));
        } else {
            const bytes = (rows + 7) / 8;
            try levels.varint(@as(u64, bytes) << 1 | 1);
            for (0..bytes) |i| {
                var byte: u8 = 0;
                for (0..8) |k| {
                    const row = c.from + 8 * i + k;
                    if (row < c.to and c.there(row)) byte |= @as(u8, 1) << @intCast(k);
                }
                try levels.out.append(arena, byte);
            }
        }
        var number: [8]u8 = undefined;
        std.mem.writeInt(u32, number[0..4], @intCast(levels.out.items.len), .little);
        try page.appendSlice(arena, number[0..4]);
        try page.appendSlice(arena, levels.out.items);
        try c.values(arena, &page);
    }

    fn values(c: *Chunk, arena: Allocator, page: *std.ArrayList(u8)) Error!void {
        if (c.kind.type.kind == .varchar) try c.texts(arena, page) else try c.numbers(arena, page);
        try c.finish(arena, 1, page.items, c.entries);
        c.nulls = c.entries - (c.to - c.from - c.nulls);
    }

    fn numbers(c: *Chunk, arena: Allocator, page: *std.ArrayList(u8)) Allocator.Error!void {
        const n = c.to - c.from - c.nulls;
        if (c.kind.physical == .boolean) {
            const start = page.items.len;
            try page.appendNTimes(arena, 0, (n + 7) / 8);
            var i: usize = 0;
            for (c.from..c.to) |row| if (c.there(row)) {
                if (c.valueAt(row) != 0) page.items[start + i / 8] |= @as(u8, 1) << @intCast(i % 8);
                i += 1;
            };
            return;
        }
        const width: usize = if (c.kind.physical == .int32 or c.kind.physical == .float) 4 else 8;
        const out = try page.addManyAsSlice(arena, n * width);
        var at: usize = 0;
        var min: i64 = std.math.maxInt(i64);
        var max: i64 = std.math.minInt(i64);
        var least = std.math.inf(f64);
        var most = -std.math.inf(f64);
        var strange = false;
        const floating = c.kind.type.kind == .double;
        switch (c.column.values) {
            inline else => |items| for (items[c.from..c.to], c.from..) |v, row| {
                if (!c.there(row)) continue;
                if (c.kind.physical == .float) std.mem.writeInt(u32, out[at..][0..4], @bitCast(@as(f32, @floatCast(@as(f64, @bitCast(@as(i64, v)))))), .little) else if (width == 4) std.mem.writeInt(i32, out[at..][0..4], @truncate(v), .little) else std.mem.writeInt(i64, out[at..][0..8], v, .little);
                at += width;
                min = @min(min, v);
                max = @max(max, v);
                if (floating) {
                    const x: f64 = @bitCast(@as(i64, v));
                    strange = strange or std.math.isNan(x);
                    least = @min(least, x);
                    most = @max(most, x);
                }
            },
        }
        if (n == 0) return;
        const ends = try arena.alloc([8]u8, 2);
        if (floating) {
            // NaN has no place in an order that all readers share.
            if (strange) return;
            // Zero has two signs, and the range has to hold both.
            if (width == 4) {
                std.mem.writeInt(u32, ends[0][0..4], @bitCast(@as(f32, @floatCast(if (least == 0) -0.0 else least))), .little);
                std.mem.writeInt(u32, ends[1][0..4], @bitCast(@as(f32, @floatCast(if (most == 0) 0.0 else most))), .little);
            } else {
                std.mem.writeInt(u64, &ends[0], @bitCast(if (least == 0) -0.0 else least), .little);
                std.mem.writeInt(u64, &ends[1], @bitCast(if (most == 0) 0.0 else most), .little);
            }
        } else for (ends, [_]i64{ min, max }) |*to, v| std.mem.writeInt(i64, to, v, .little);
        c.range = .{ ends[0][0..width], ends[1][0..width] };
    }

    fn texts(c: *Chunk, arena: Allocator, page: *std.ArrayList(u8)) Error!void {
        const all = c.column.strings.?.items;
        const rows = c.to - c.from;
        var known: std.StringArrayHashMapUnmanaged(void) = .empty;
        const codes = try arena.alloc(u32, rows - c.nulls);
        var n: usize = 0;
        var min: ?[]const u8 = null;
        var max: []const u8 = "";
        // A dictionary has to be worth its place.
        const most = @max(16, rows / 4);
        var with_dictionary = true;
        for (c.from..c.to) |row| {
            if (!c.there(row)) continue;
            const text = all[@intCast(c.valueAt(row))];
            if (min == null or std.mem.lessThan(u8, text, min.?)) min = text;
            if (std.mem.lessThan(u8, max, text)) max = text;
            if (!with_dictionary) continue;
            const found = try known.getOrPut(arena, text);
            codes[n] = @intCast(found.index);
            n += 1;
            if (known.count() > most) with_dictionary = false;
        }
        // Readers do not agree on which interval is the smallest.
        if (min) |m| if (m.len <= 256 and max.len <= 256 and c.kind.type.form != .interval) {
            const ends = try arena.alloc([16]u8, 2);
            c.range = .{ try c.kind.bytesOf(m, &ends[0]), try c.kind.bytesOf(max, &ends[1]) };
        };
        const put = struct {
            fn f(k: Stored, a: Allocator, to: *std.ArrayList(u8), text: []const u8) Error!void {
                if (k.physical == .fixed) {
                    var out: [16]u8 = undefined;
                    return to.appendSlice(a, try k.bytesOf(text, &out));
                }
                var length: [4]u8 = undefined;
                std.mem.writeInt(u32, &length, @intCast(text.len), .little);
                try to.appendSlice(a, &length);
                try to.appendSlice(a, text);
            }
        }.f;
        if (!with_dictionary or known.count() == 0) {
            for (c.from..c.to) |row| if (c.there(row)) try put(c.kind, arena, page, all[@intCast(c.valueAt(row))]);
            return;
        }
        var entries: std.ArrayList(u8) = .empty;
        for (known.keys()) |text| try put(c.kind, arena, &entries, text);
        c.dictionary = true;
        try c.finish(arena, 0, entries.items, known.count());
        const width: u6 = if (known.count() == 1) 0 else @intCast(std.math.log2_int(usize, known.count() - 1) + 1);
        try page.append(arena, width);
        var head: Thrift = .{ .arena = arena };
        if (width == 0) {
            try head.varint(@as(u64, n) << 1);
            return page.appendSlice(arena, head.out.items);
        }
        const groups = (n + 7) / 8;
        try head.varint(@as(u64, groups) << 1 | 1);
        try page.appendSlice(arena, head.out.items);
        var word: u64 = 0;
        var count: u7 = 0;
        for (0..groups * 8) |i| {
            word |= @as(u64, if (i < n) codes[i] else 0) << @intCast(count);
            count += width;
            while (count >= 8) : (count -= 8) {
                try page.append(arena, @truncate(word));
                word >>= 8;
            }
        }
    }

    /// Compresses a page, 0 for the dictionary and 1 for the rows, and writes its head.
    fn finish(c: *Chunk, arena: Allocator, which: usize, page: []const u8, count: usize) Error!void {
        if (page.len > std.math.maxInt(i32)) return error.PageAbove2GB;
        const small = try compress(arena, c.how, page);
        var t: Thrift = .{ .arena = arena };
        const before = try t.begin(null);
        try t.int(1, if (which == 0) 2 else 0);
        try t.int(2, @intCast(page.len));
        try t.int(3, @intCast(small.len));
        const own = try t.begin(if (which == 0) 7 else 5);
        try t.int(1, @intCast(count));
        try t.int(2, if (which == 1 and c.dictionary) Encoding.dictionary else Encoding.plain);
        if (which == 1) {
            try t.int(3, Encoding.rle);
            try t.int(4, Encoding.rle);
        }
        try t.end(own);
        try t.end(before);
        c.pages[which] = small;
        c.heads[which] = t.out.items;
        c.plain_size += page.len + t.out.items.len;
    }

    fn size(c: *const Chunk) usize {
        return c.pages[0].len + c.heads[0].len + c.pages[1].len + c.heads[1].len;
    }

    /// What the footer says about it.
    fn describe(c: *const Chunk, t: *Thrift, path: []const []const u8, start: u64) Allocator.Error!void {
        const before = try t.begin(null);
        try t.long(2, 0);
        const meta = try t.begin(3);
        try t.int(1, @intFromEnum(c.kind.shown()));
        try t.list(2, .int, if (c.dictionary) 3 else 2);
        try t.zigzag(Encoding.plain);
        try t.zigzag(Encoding.rle);
        if (c.dictionary) try t.zigzag(Encoding.dictionary);
        try t.list(3, .binary, path.len);
        for (path) |name| try t.element(name);
        try t.int(4, switch (c.how) {
            .none => 0,
            .snappy => 1,
            .gzip => 2,
            .zstd => 6,
            .lz4 => 7,
            .brotli => 4,
            .lz4_frame => unreachable, // is for Arrow files
        });
        try t.long(5, @intCast(c.entries));
        try t.long(6, @intCast(c.plain_size));
        try t.long(7, @intCast(c.size()));
        try t.long(9, @intCast(start + c.pages[0].len + c.heads[0].len));
        if (c.dictionary) try t.long(11, @intCast(start));
        const statistics = try t.begin(12);
        try t.long(3, @intCast(c.nulls));
        if (c.range) |r| {
            try t.text(5, r[1]);
            try t.text(6, r[0]);
        }
        try t.end(statistics);
        try t.end(meta);
        try t.end(before);
    }
};

/// Gives each piece of the file to `to.put`.
pub fn write(gpa: Allocator, pool: *Pool, t: *const Table, how: *const Write, to: anytype) !void {
    const with: codec.Codec = switch (how.compression orelse .snappy) {
        .uncompressed, .none => .none,
        .snappy => .snappy,
        .gzip => .gzip,
        .zstd => .zstd,
        .lz4, .lz4_raw => .lz4,
        .brotli => .brotli,
    };
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const columns = t.columns.len;
    const group_count = std.math.divCeil(usize, t.rows, how.group_rows) catch unreachable;
    var elements: Thrift = .{ .arena = arena };
    var schema: Schema = .{ .arena = arena, .out = &elements };
    // Where the leaves of each column start.
    const starts = try arena.alloc(usize, columns + 1);
    starts[0] = 0;
    for (t.columns, starts[1..]) |*c, *end| {
        try schema.add(&.{}, c.name, if (isNested(c.type)) .ofType(c.type) else .of(c, t.rows), .optional, 0, 0);
        end.* = schema.leaves.items.len;
    }
    const leaves = schema.leaves.items;

    var groups: Thrift = .{ .arena = arena };
    try to.put("PAR1");
    var offset: u64 = 4;
    // Some groups at a time, so that not all of the file is in memory.
    const at_once = @max(1, 2 * pool.size() / columns);
    const works = try arena.alloc(Work, at_once * columns);
    const chunks = try arena.alloc(Chunk, at_once * leaves.len);
    var group: usize = 0;
    while (group < group_count) {
        const n = @min(at_once, group_count - group);
        const some = works[0 .. n * columns];
        for (some, 0..) |*w, i| {
            const from = (group + i / columns) * how.group_rows;
            const k = i % columns;
            const own = chunks[i / columns * leaves.len ..][0..leaves.len];
            w.* = .{ .column = &t.columns[k], .leaves = leaves[starts[k]..starts[k + 1]], .chunks = own[starts[k]..starts[k + 1]], .how = with, .from = from, .to = @min(t.rows, from +| how.group_rows), .arena = .init(gpa) };
        }
        defer for (some) |*w| w.arena.deinit();
        pool.parallel(Work, some, Work.work);
        for (some) |w| if (w.err) |e| return e;
        for (0..n) |i| {
            const before = try groups.begin(null);
            try groups.list(1, .structure, leaves.len);
            var plain: usize = 0;
            for (chunks[i * leaves.len ..][0..leaves.len], leaves) |*c, leaf| {
                for (c.heads, c.pages) |head, page| {
                    try to.put(head);
                    try to.put(page);
                }
                try c.describe(&groups, leaf.path, offset);
                offset += c.size();
                plain += c.plain_size;
            }
            try groups.long(2, @intCast(plain));
            try groups.long(3, @intCast(some[i * columns].to - some[i * columns].from));
            try groups.end(before);
        }
        group += n;
    }

    var footer: Thrift = .{ .arena = arena };
    const all = try footer.begin(null);
    try footer.int(1, 1);
    try footer.list(2, .structure, schema.elements + 1);
    const top = try footer.begin(null);
    try footer.text(4, "schema");
    try footer.int(5, @intCast(columns));
    try footer.end(top);
    try footer.out.appendSlice(arena, elements.out.items);
    try footer.long(3, @intCast(t.rows));
    try footer.list(4, .structure, group_count);
    try footer.out.appendSlice(arena, groups.out.items);
    try footer.text(6, "scaupdb");
    // The order of the values that the ranges mean.
    try footer.list(7, .structure, leaves.len);
    for (leaves) |_| {
        const order = try footer.begin(null);
        try footer.end(try footer.begin(1));
        try footer.end(order);
    }
    try footer.end(all);
    var end: [8]u8 = undefined;
    std.mem.writeInt(u32, end[0..4], @intCast(footer.out.items.len), .little);
    end[4..8].* = "PAR1".*;
    try to.put(footer.out.items);
    try to.put(&end);
}

const testing = std.testing;
const parquet = @import("parquet.zig");

const Memory = struct {
    gpa: Allocator,
    out: std.ArrayList(u8) = .empty,

    fn put(m: *Memory, text: []const u8) Allocator.Error!void {
        try m.out.appendSlice(m.gpa, text);
    }
};

const numbers: table.Type = .{ .kind = .varchar, .form = .list, .parts = &.{ .types = &.{.{ .kind = .bigint, .bits = 32 }} } };
const record: table.Type = .{ .kind = .varchar, .form = .record, .parts = &.{ .names = &.{ "x", "y" }, .types = &.{ .{ .kind = .varchar, .form = .interval }, .{ .kind = .varchar, .form = .list, .parts = &.{ .types = &.{numbers} } } } } };
/// A map to structs with lists of lists.
const deep: table.Type = .{ .kind = .varchar, .form = .map, .parts = &.{ .types = &.{.{ .kind = .varchar, .form = .record, .parts = &.{ .names = &.{ "key", "value" }, .types = &.{ .{ .kind = .varchar }, record } } }} } };

/// Writes a table with every kind of column, reads it again, and compares. Damages the file before
/// if `random` is there, and then only wants that nothing crashes.
fn roundTrip(gpa: Allocator, rows: usize, how: Write, threads: usize, random: ?std.Random) !void {
    const pool = try Pool.create(gpa, testing.io, threads);
    defer pool.destroy();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const kinds = [_]table.Type{
        .{ .kind = .bigint },                 .{ .kind = .bigint, .bits = 16 },                                  .{ .kind = .decimal, .precision = 9, .scale = 2 }, .{ .kind = .date },                   .{ .kind = .timestamp }, .{ .kind = .boolean }, .{ .kind = .double }, .{ .kind = .varchar }, .{ .kind = .double, .bits = 32 }, .{ .kind = .time }, .{ .kind = .bigint, .bits = 9 },
        .{ .kind = .varchar, .form = .uuid }, .{ .kind = .varchar, .form = .wide, .precision = 38, .scale = 2 }, .{ .kind = .varchar, .form = .interval },          .{ .kind = .varchar, .form = .blob }, numbers,                 deep,
    };
    var t: Table = .{ .name = "", .columns = try arena.alloc(Column, kinds.len), .rows = rows };
    const texts = try arena.alloc([]const u8, 5);
    for (t.columns, kinds, 0..) |*c, kind, k| {
        const values = try arena.alloc(i64, rows);
        const valid = try arena.alloc(u64, table.bitWords(rows));
        @memset(valid, std.math.maxInt(u64));
        c.* = .{ .name = try std.fmt.allocPrint(arena, "c{d}", .{k}), .type = kind, .values = .{ .w64 = values }, .valid = valid, .min = 0, .max = 0 };
        for (values, 0..) |*v, i| {
            v.* = @intCast(switch (kind.kind) {
                .boolean => i % 2,
                .varchar => i % texts.len,
                else => i * 7 % 1000,
            });
            if (kind.kind == .double) v.* = @bitCast(@as(f64, @floatFromInt(i)) / 8);
            if ((i + k) % 5 == 0) {
                v.* = 0;
                table.clearBit(valid, i);
            }
            c.min = @min(c.min, v.*);
            c.max = @max(c.max, v.*);
        }
        if (kind.kind == .varchar) {
            const own = try arena.alloc([]const u8, texts.len);
            for (own, 0..) |*x, i| x.* = (try boxed.parse(arena, switch (kind.form) {
                .uuid => ([5][]const u8{ "a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11", "00000000-0000-0000-0000-000000000000", "ffffffff-ffff-ffff-ffff-ffffffffffff", "00000000-0000-0000-0000-000000000001", "80000000-0000-0000-0000-000000000000" })[i],
                .wide => ([5][]const u8{ "0", "-0.01", "12345678901234567890.12", "-999999999999999999999999999999999999.99", "999999999999999999999999999999999999.99" })[i],
                .interval => ([5][]const u8{ "0 days", "1 month", "2 days", "03:04:05.678", "1 year 2 months 3 days 1000:00:00" })[i],
                .blob => ([5][]const u8{ "", "\\x00", "\\x00\\xFF", "abc", "\\x01\\x00\\x00" })[i],
                .list => ([5][]const u8{ "[]", "[1]", "[null]", "[1, null, -3]", "[1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20]" })[i],
                .map => ([5][]const u8{ "{}", "{a=null}", "{a={'x': null, 'y': []}}", "{a={'x': null, 'y': [null, [], [1, null]]}, 'b c'={'x': 00:00:01, 'y': null}}", "{''={'x': 1 day, 'y': [[1], [2, 3]]}, z=null}" })[i],
                else => "abcdefgh"[0..i],
            }, kind)).?;
            const strings = try arena.create(table.Strings);
            strings.* = .{ .items = own };
            c.strings = strings;
        }
    }
    var file: Memory = .{ .gpa = gpa };
    defer file.out.deinit(gpa);
    try write(gpa, pool, &t, &how, &file);
    if (random) |r| for (0..3) |_| {
        file.out.items[r.uintLessThan(usize, file.out.items.len)] = r.int(u8);
    };
    var diag: @import("sql.zig").Diagnostic = .{};
    const f = parquet.File.open(gpa, .{ .text = file.out.items }, "test", &diag) catch |e| return if (random != null and e == error.Sql) {} else e;
    defer f.close();
    var back = try f.makeTable(gpa);
    defer back.deinit(gpa);
    for (back.columns, 0..) |*c, k| {
        f.load(c, c.parquet.?.leaf, pool, &diag) catch |e| {
            if (random != null and e == error.Sql) continue;
            return e;
        };
        if (random != null) continue;
        const own = &t.columns[k];
        try testing.expectEqual(rows, back.rows);
        try testing.expectEqualStrings(own.name, c.name);
        try testing.expect(own.type.same(c.type) or (own.type.kind != .varchar and own.type.kind == c.type.kind));
        for (0..rows) |i| {
            const there = table.getBit(own.valid.?, i);
            try testing.expectEqual(there, c.valid == null or table.getBit(c.valid.?, i));
            if (!there) continue;
            const v: i64 = switch (c.values) {
                inline else => |items| items[i],
            };
            if (own.type.kind == .varchar) {
                try testing.expectEqualStrings(own.strings.?.items[@intCast(own.values.w64[i])], c.allTexts()[@intCast(v)]);
            } else try testing.expectEqual(own.values.w64[i], v);
        }
    }
}

fn ways(compression: Write.Compression, rows: usize) Write {
    return .{ .path = "", .format = .parquet, .compression = compression, .group_rows = rows };
}

test "what is written is read again" {
    for ([_]Write.Compression{ .none, .snappy, .gzip, .zstd, .lz4, .brotli }) |c| for ([_]usize{ 0, 1, 2, 1000 }) |rows| for ([_]usize{ 1, 3 }) |threads|
        try roundTrip(testing.allocator, rows, ways(c, 300), threads, null);
}

test "damaged files of our own do not crash" {
    var random: std.Random.DefaultPrng = .init(8);
    for (0..800) |i| try roundTrip(testing.allocator, 50, ways(([_]Write.Compression{ .none, .none, .zstd, .brotli })[i % 4], 20), 1, random.random());
}

test "running out of memory while writing a Parquet file leaks nothing" {
    for ([_]Write.Compression{ .snappy, .brotli }) |c| try testing.checkAllAllocationFailures(testing.allocator, roundTrip, .{ 20, ways(c, 15), 1, null });
}
