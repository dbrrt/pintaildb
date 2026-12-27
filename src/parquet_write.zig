//! Tables into Parquet files.
//!
//! Rows are cut into groups, and each column of a group is one page, made by any thread. Text that
//! repeats gets a dictionary. The footer has the smallest and largest values, so that readers can
//! leave out groups.
const std = @import("std");
const Pool = @import("pool.zig").Pool;
const Write = @import("sql.zig").Write;
const codec = @import("codec.zig");
const compress = @import("compress.zig").compress;
const table = @import("table.zig");
const Allocator = std.mem.Allocator;
const Column = table.Column;
const Table = table.Table;

/// Numbers of the format.
const Physical = enum(u8) { boolean = 0, int32 = 1, int64 = 2, float = 4, double = 5, bytes = 6 };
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
        return .{ .type = t, .physical = switch (t.kind) {
            .bigint => if (t.bits <= 33) .int32 else .int64,
            .decimal => if (t.precision <= 9 and (rows == 0 or (c.min >= std.math.minInt(i32) and c.max <= std.math.maxInt(i32)))) .int32 else .int64,
            .date => .int32,
            .timestamp => .int64,
            .boolean => .boolean,
            .double => if (t.bits == 32) .float else .double,
            .time => .int64,
            .varchar => .bytes,
        } };
    }

    fn write(k: Stored, t: *Thrift, name: []const u8) Allocator.Error!void {
        const before = try t.begin(null);
        try t.int(1, @intFromEnum(k.physical));
        try t.int(3, 1); // can be NULL
        try t.text(4, name);
        const converted: ?i64 = switch (k.type.kind) {
            .varchar => if (k.type.isText()) 0 else null,
            .decimal => 5,
            .date => 6,
            .bigint => switch (k.type.bits) {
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
        if (k.type.kind == .decimal) {
            try t.int(7, k.type.scale);
            try t.int(8, k.type.precision);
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

/// One column of one group.
const Chunk = struct {
    column: *const Column,
    kind: Stored,
    how: codec.Codec,
    from: usize,
    to: usize,
    arena: std.heap.ArenaAllocator,
    pages: [2][]const u8 = .{ "", "" },
    heads: [2][]const u8 = .{ "", "" },
    plain_size: usize = 0,
    nulls: usize = 0,
    /// As they are in the file.
    range: ?[2][]const u8 = null,
    dictionary: bool = false,
    failed: bool = false,

    fn work(c: *Chunk) void {
        c.make() catch {
            c.failed = true;
        };
    }

    fn there(c: *const Chunk, row: usize) bool {
        return c.column.valid == null or table.getBit(c.column.valid.?, row);
    }

    fn valueAt(c: *const Chunk, row: usize) i64 {
        return switch (c.column.values) {
            inline else => |items| items[row],
        };
    }

    fn make(c: *Chunk) Allocator.Error!void {
        const arena = c.arena.allocator();
        const rows = c.to - c.from;
        var page: std.ArrayList(u8) = .empty;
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
        if (c.kind.physical == .bytes) try c.texts(arena, &page) else try c.numbers(arena, &page);
        try c.finish(arena, 1, page.items, rows);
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

    fn texts(c: *Chunk, arena: Allocator, page: *std.ArrayList(u8)) Allocator.Error!void {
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
        if (min) |m| if (m.len <= 256 and max.len <= 256) {
            c.range = .{ m, max };
        };
        const put = struct {
            fn f(a: Allocator, to: *std.ArrayList(u8), text: []const u8) Allocator.Error!void {
                var length: [4]u8 = undefined;
                std.mem.writeInt(u32, &length, @intCast(text.len), .little);
                try to.appendSlice(a, &length);
                try to.appendSlice(a, text);
            }
        }.f;
        if (!with_dictionary or known.count() == 0) {
            for (c.from..c.to) |row| if (c.there(row)) try put(arena, page, all[@intCast(c.valueAt(row))]);
            return;
        }
        var entries: std.ArrayList(u8) = .empty;
        for (known.keys()) |text| try put(arena, &entries, text);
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
    fn finish(c: *Chunk, arena: Allocator, which: usize, page: []const u8, values: usize) Allocator.Error!void {
        const small = try compress(arena, c.how, page);
        var t: Thrift = .{ .arena = arena };
        const before = try t.begin(null);
        try t.int(1, if (which == 0) 2 else 0);
        try t.int(2, @intCast(page.len));
        try t.int(3, @intCast(small.len));
        const own = try t.begin(if (which == 0) 7 else 5);
        try t.int(1, @intCast(values));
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
    fn describe(c: *const Chunk, t: *Thrift, name: []const u8, start: u64) Allocator.Error!void {
        const before = try t.begin(null);
        try t.long(2, 0);
        const meta = try t.begin(3);
        try t.int(1, @intFromEnum(c.kind.physical));
        try t.list(2, .int, if (c.dictionary) 3 else 2);
        try t.zigzag(Encoding.plain);
        try t.zigzag(Encoding.rle);
        if (c.dictionary) try t.zigzag(Encoding.dictionary);
        try t.list(3, .binary, 1);
        try t.element(name);
        try t.int(4, switch (c.how) {
            .none => 0,
            .snappy => 1,
            .gzip => 2,
            .zstd => 6,
            .lz4 => 7,
            .lz4_frame => unreachable, // is for Arrow files
        });
        try t.long(5, @intCast(c.to - c.from));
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
    };
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const columns = t.columns.len;
    const group_count = std.math.divCeil(usize, t.rows, how.group_rows) catch unreachable;
    const kinds = try arena.alloc(Stored, columns);
    for (kinds, t.columns) |*k, *c| k.* = .of(c, t.rows);

    var groups: Thrift = .{ .arena = arena };
    try to.put("PAR1");
    var offset: u64 = 4;
    // Some groups at a time, so that not all of the file is in memory.
    const at_once = @max(1, 2 * pool.size() / columns);
    const chunks = try arena.alloc(Chunk, at_once * columns);
    var group: usize = 0;
    while (group < group_count) {
        const n = @min(at_once, group_count - group);
        const some = chunks[0 .. n * columns];
        for (some, 0..) |*c, i| {
            const from = (group + i / columns) * how.group_rows;
            c.* = .{ .column = &t.columns[i % columns], .kind = kinds[i % columns], .how = with, .from = from, .to = @min(t.rows, from +| how.group_rows), .arena = .init(gpa) };
        }
        defer for (some) |*c| c.arena.deinit();
        pool.parallel(Chunk, some, Chunk.work);
        for (some) |c| if (c.failed) return error.OutOfMemory;
        for (0..n) |i| {
            const before = try groups.begin(null);
            try groups.list(1, .structure, columns);
            var plain: usize = 0;
            for (some[i * columns ..][0..columns], t.columns) |*c, column| {
                for (c.heads, c.pages) |head, page| {
                    try to.put(head);
                    try to.put(page);
                }
                try c.describe(&groups, column.name, offset);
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
    try footer.list(2, .structure, columns + 1);
    const top = try footer.begin(null);
    try footer.text(4, "schema");
    try footer.int(5, @intCast(columns));
    try footer.end(top);
    for (kinds, t.columns) |k, c| try k.write(&footer, c.name);
    try footer.long(3, @intCast(t.rows));
    try footer.list(4, .structure, group_count);
    try footer.out.appendSlice(arena, groups.out.items);
    try footer.text(6, "scaupdb");
    // The order of the values that the ranges mean.
    try footer.list(7, .structure, columns);
    for (0..columns) |_| {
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

/// Writes a table with every kind of column, reads it again, and compares. Damages the file before
/// if `random` is there, and then only wants that nothing crashes.
fn roundTrip(gpa: Allocator, rows: usize, how: Write, threads: usize, random: ?std.Random) !void {
    const pool = try Pool.create(gpa, testing.io, threads);
    defer pool.destroy();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const kinds = [_]table.Type{ .{ .kind = .bigint }, .{ .kind = .bigint, .bits = 16 }, .{ .kind = .decimal, .precision = 9, .scale = 2 }, .{ .kind = .date }, .{ .kind = .timestamp }, .{ .kind = .boolean }, .{ .kind = .double }, .{ .kind = .varchar }, .{ .kind = .double, .bits = 32 }, .{ .kind = .time }, .{ .kind = .bigint, .bits = 9 } };
    var t: Table = .{ .name = "", .columns = try arena.alloc(Column, kinds.len), .rows = rows };
    const texts = try arena.alloc([]const u8, 5);
    for (texts, 0..) |*x, i| x.* = "abcdefgh"[0..i];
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
            const strings = try arena.create(table.Strings);
            strings.* = .{ .items = texts };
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
        try testing.expectEqual(own.type.kind, c.type.kind);
        for (0..rows) |i| {
            const there = table.getBit(own.valid.?, i);
            try testing.expectEqual(there, c.valid == null or table.getBit(c.valid.?, i));
            if (!there) continue;
            const v: i64 = switch (c.values) {
                inline else => |items| items[i],
            };
            if (own.type.kind == .varchar) {
                try testing.expectEqualStrings(texts[@intCast(own.values.w64[i])], c.allTexts()[@intCast(v)]);
            } else try testing.expectEqual(own.values.w64[i], v);
        }
    }
}

fn ways(compression: Write.Compression, rows: usize) Write {
    return .{ .path = "", .format = .parquet, .compression = compression, .group_rows = rows };
}

test "what is written is read again" {
    for ([_]Write.Compression{ .none, .snappy, .gzip, .zstd, .lz4 }) |c| for ([_]usize{ 0, 1, 2, 1000 }) |rows| for ([_]usize{ 1, 3 }) |threads|
        try roundTrip(testing.allocator, rows, ways(c, 300), threads, null);
}

test "damaged files of our own do not crash" {
    var random: std.Random.DefaultPrng = .init(8);
    for (0..400) |i| try roundTrip(testing.allocator, 50, ways(if (i % 2 == 0) .none else .zstd, 20), 1, random.random());
}

test "running out of memory while writing a Parquet file leaks nothing" {
    try testing.checkAllAllocationFailures(testing.allocator, roundTrip, .{ 20, ways(.snappy, 15), 1, null });
}
