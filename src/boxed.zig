//! Values that do not fit into 64 bits, as bytes: HUGEINT and wide decimals, INTERVAL, BLOB, UUID,
//! ENUM, lists, structs and maps.
//!
//! To the rest of the engine they are strings. Their bytes have the order of the values, so that
//! sorting, groups, joins, min and max need nothing else. Whatever is in the bytes, which can come
//! from a file, reading them is safe.
const std = @import("std");
const table = @import("table.zig");
const write = @import("write.zig");
const zones = @import("zone.zig");
const kinds = @import("kind.zig");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Type = table.Type;

// --- Whole numbers of 128 bits, which are also the digits of wide decimals

pub fn putWide(v: i128) [16]u8 {
    var out: [16]u8 = undefined;
    std.mem.writeInt(u128, &out, @as(u128, @bitCast(v)) ^ (1 << 127), .big);
    return out;
}

pub fn wideOf(bytes: []const u8) i128 {
    if (bytes.len != 16) return 0;
    return @bitCast(std.mem.readInt(u128, bytes[0..16], .big) ^ (1 << 127));
}

pub fn power(n: usize) i128 {
    var result: i128 = 1;
    for (0..@min(n, 38)) |_| result *= 10;
    return result;
}

/// With `to` digits after the point in place of `from`, half away from zero. Null if too large.
pub fn rescale(v: i128, from: u8, to: u8) ?i128 {
    if (to >= from) return std.math.mul(i128, v, power(to - from)) catch null;
    const unit = power(from - to);
    const rest = @rem(v, unit);
    const kept = @divTrunc(v, unit);
    return if (@abs(rest) >= @as(u128, @intCast(@divTrunc(unit, 2)))) kept + @as(i128, if (v < 0) -1 else 1) else kept;
}

/// Whether the digits of a value are not more than its type allows.
pub fn fitsWide(v: i128, t: Type) bool {
    if (t.precision == Type.unsigned.precision) return v >= 0 and v <= std.math.maxInt(u64);
    return t.precision > 38 or @abs(v) < @as(u128, @intCast(power(t.precision)));
}

fn printWide(w: *Writer, v: i128, scale: u8) Writer.Error!void {
    if (v < 0) try w.writeByte('-');
    const unit: u128 = @intCast(power(scale));
    try w.print("{d}", .{@abs(v) / unit});
    if (scale > 0) try w.print(".{d:0>[1]}", .{ @abs(v) % unit, @as(usize, scale) });
}

pub fn parseWide(text: []const u8, scale: u8) ?i128 {
    var at: usize = 0;
    const negative = text.len > 0 and text[0] == '-';
    if (text.len > 0 and (negative or text[0] == '+')) at = 1;
    var v: i128 = 0;
    var digits: usize = 0;
    var behind: ?u8 = null;
    var round_up = false;
    while (at < text.len) : (at += 1) {
        const c = text[at];
        if (c == '.' and behind == null) {
            behind = 0;
            continue;
        }
        if (!std.ascii.isDigit(c)) {
            if (c != 'e' and c != 'E') return null;
            return wideOfDouble(std.fmt.parseFloat(f64, text) catch return null, scale);
        }
        digits += 1;
        if (behind) |*n| {
            if (n.* >= scale) {
                if (n.* == scale) round_up = c >= '5';
                n.* +|= 1;
                continue;
            }
            n.* += 1;
        }
        // Down from zero, because there is one more negative number.
        v = std.math.sub(i128, std.math.mul(i128, v, 10) catch return null, c - '0') catch return null;
    }
    if (digits == 0) return null;
    v = std.math.mul(i128, v, power(scale - @min(scale, behind orelse 0))) catch return null;
    if (round_up) v = std.math.sub(i128, v, 1) catch return null;
    return if (negative) v else std.math.negate(v) catch null;
}

pub fn wideOfDouble(x: f64, scale: u8) ?i128 {
    const v = x * @as(f64, @floatFromInt(power(scale)));
    const rounded = if (scale == 0) nearestEven(v) else @round(v);
    if (!(rounded >= -0x1p127 and rounded < 0x1p127)) return null;
    return @intFromFloat(rounded);
}

fn nearestEven(v: f64) f64 {
    const r = @round(v);
    return if (@abs(v - @trunc(v)) == 0.5 and @rem(r, 2) != 0) r - std.math.sign(v) else r;
}

pub fn doubleOf(v: i128, scale: u8) f64 {
    return @as(f64, @floatFromInt(v)) / @as(f64, @floatFromInt(power(scale)));
}

// --- Intervals

pub const Interval = struct {
    months: i32 = 0,
    days: i32 = 0,
    micros: i64 = 0,

    /// What intervals are compared by: a month has 30 days.
    fn length(x: Interval) i128 {
        return (@as(i128, x.months) * 30 + x.days) * table.day_micros + x.micros;
    }
};

pub fn putInterval(x: Interval) [32]u8 {
    var out: [32]u8 = undefined;
    out[0..16].* = putWide(x.length());
    std.mem.writeInt(i32, out[16..20], x.months, .big);
    std.mem.writeInt(i32, out[20..24], x.days, .big);
    std.mem.writeInt(i64, out[24..32], x.micros, .big);
    return out;
}

pub fn intervalOf(bytes: []const u8) Interval {
    if (bytes.len != 32) return .{};
    return .{ .months = std.mem.readInt(i32, bytes[16..20], .big), .days = std.mem.readInt(i32, bytes[20..24], .big), .micros = std.mem.readInt(i64, bytes[24..32], .big) };
}

fn printInterval(w: *Writer, x: Interval) Writer.Error!void {
    var any = false;
    for ([_]struct { i32, []const u8 }{ .{ @divTrunc(x.months, 12), "year" }, .{ @rem(x.months, 12), "month" }, .{ x.days, "day" } }) |part| {
        if (part[0] == 0) continue;
        if (any) try w.writeByte(' ');
        any = true;
        try w.print("{d} {s}{s}", .{ part[0], part[1], if (@abs(part[0]) == 1) "" else "s" });
    }
    if (any and x.micros == 0) return;
    if (any) try w.writeByte(' ');
    if (x.micros < 0) try w.writeByte('-');
    try write.writeClock(w, @abs(x.micros));
}

/// Such as '1 year 2 days 03:04:05'.
pub fn parseInterval(text: []const u8) ?Interval {
    var parts = std.mem.tokenizeAny(u8, text, " \t\n");
    var months: i128 = 0;
    var days: i128 = 0;
    var micros: i128 = 0;
    var any = false;
    while (parts.next()) |word| {
        any = true;
        if (std.mem.indexOfScalar(u8, word, ':') != null) {
            const negative = word[0] == '-';
            const v = table.parseClock(word[@intFromBool(negative)..], true) orelse return null;
            micros += if (negative) -v else v;
            continue;
        }
        const n = parseWide(word, 9) orelse return null;
        if (@abs(n) > 1 << 80) return null;
        const unit = parts.next() orelse return null;
        const u = table.TimeUnit.named(unit) orelse return null;
        const one = power(9);
        if (u.months()) |by| {
            // What is left of a month is in days of 30 to the month.
            const own = n * by;
            const more = @rem(own, one) * 30;
            months += @divTrunc(own, one);
            days += @divTrunc(more, one);
            micros += @divTrunc(@rem(more, one) * table.day_micros, one);
        } else if (u == .day or u == .week) {
            const own = n * @as(i128, if (u == .week) 7 else 1);
            days += @divTrunc(own, one);
            micros += @divTrunc(@rem(own, one) * table.day_micros, one);
        } else micros += @divTrunc(n * u.micros().?, one);
    }
    if (!any) return null;
    return make(months, days, micros);
}

/// Null if a part is too large.
pub fn make(months: i128, days: i128, micros: i128) ?Interval {
    return .{
        .months = std.math.cast(i32, months) orelse return null,
        .days = std.math.cast(i32, days) orelse return null,
        .micros = std.math.cast(i64, micros) orelse return null,
    };
}

/// The type of what lies between two values of a type with bytes. Null for a double.
pub fn middleOf(t: Type) ?Type {
    return if (t.is(.big) or (t.is(.wide) and t.precision > 38)) null else t;
}

/// What lies at a part of the way between two wide decimals, intervals, or times in nanoseconds.
pub fn between(gpa: Allocator, out: *std.ArrayList(u8), t: Type, a: []const u8, b: []const u8, rest: f64) Allocator.Error!void {
    const way = struct {
        fn f(low: i128, high: i128, part: f64) i128 {
            const all = std.math.sub(i128, high, low) catch return low;
            return low + std.math.lossyCast(i128, @as(f64, @floatFromInt(all)) * part);
        }
    }.f;
    if (rest == 0) return out.appendSlice(gpa, a);
    if (t.is(.nanos)) return out.appendSlice(gpa, &kinds.putNanos(std.math.lossyCast(i64, way(kinds.nanosOf(a), kinds.nanosOf(b), rest))));
    if (t.is(.wide)) return out.appendSlice(gpa, &putWide(way(wideOf(a), wideOf(b), rest)));
    // What is left of a month is in days, and what is left of a day in microseconds.
    const x = intervalOf(a);
    const y = intervalOf(b);
    const months = @as(f64, @floatFromInt(@as(i64, y.months) - x.months)) * rest;
    const days = @as(f64, @floatFromInt(@as(i64, y.days) - x.days)) * rest + (months - @trunc(months)) * 30;
    const micros = @as(f64, @floatFromInt(@as(i128, y.micros) - x.micros)) * rest + (days - @trunc(days)) * table.day_micros;
    const result = make(@as(i128, x.months) + std.math.lossyCast(i64, months), @as(i128, x.days) + std.math.lossyCast(i64, days), @as(i128, x.micros) + std.math.lossyCast(i64, @round(micros))) orelse x;
    return out.appendSlice(gpa, &putInterval(result));
}

/// The type that has the values of both without a loss, or with the loss that DuckDB accepts too.
pub fn common(arena: Allocator, x: Type, y: Type) Allocator.Error!?Type {
    if (x.same(y)) return x;
    if (x.isUnknown()) return y;
    if (y.isUnknown()) return x;
    const wide = x.is(.wide) or y.is(.wide);
    if (x.is(.json) or y.is(.json)) return .{ .kind = .varchar, .form = .json };
    if (x.is(.big) or y.is(.big)) {
        if (!isNumeric(x) or !isNumeric(y)) return null;
        const own = if (x.is(.big)) x else y;
        const other = if (x.is(.big)) y else x;
        if (other.is(.big)) return .{ .kind = .varchar, .form = .big };
        return if (other.scale > 0 or other.kind == .double or other.kind == .decimal) .{ .kind = .double } else own;
    }
    if (x.is(.nanos) and (y.kind == .date or y.kind == .timestamp)) return if (y.isZoned()) y else x;
    if (y.is(.nanos) and (x.kind == .date or x.kind == .timestamp)) return if (x.isZoned()) x else y;
    if (x.kind == .timestamp and y.kind == .timestamp and !x.isZoned() and !y.isZoned()) return .{ .kind = .timestamp };
    if ((x.is(.clock) and y.kind == .time) or (x.kind == .time and y.is(.clock))) return .{ .kind = .varchar, .form = .clock };
    if (x.is(.choice) and !y.is(.choice)) return if (kinds.memberFor(y, x) != null) x else null;
    if (y.is(.choice) and !x.is(.choice)) return if (kinds.memberFor(x, y) != null) y else null;
    if (isNumeric(x) and isNumeric(y)) {
        if (x.kind == .double or y.kind == .double) {
            const double = (x.kind == .double and x.bits == 64) or (y.kind == .double and y.bits == 64);
            return .{ .kind = .double, .bits = if (double) 64 else 32 };
        }
        const scale = @max(x.scale, y.scale);
        if (!wide) return .{ .kind = if (scale > 0) .decimal else .bigint, .scale = scale };
        return if (scale == 0 and (x.precision > 38 or y.precision > 38 or x.kind == .bigint or y.kind == .bigint)) .huge else .{ .kind = .varchar, .form = .wide, .precision = 38, .scale = scale };
    }
    if (x.isZoned() and (y.kind == .date or y.kind == .timestamp)) return x;
    if (y.isZoned() and (x.kind == .date or x.kind == .timestamp)) return y;
    if ((x.kind == .date and y.kind == .timestamp) or (x.kind == .timestamp and y.kind == .date)) return .{ .kind = .timestamp };
    if ((x.isText() and y.is(.member)) or (x.is(.member) and y.isText()) or (x.is(.member) and y.is(.member))) return .{ .kind = .varchar };
    if (x.kind != .varchar or y.kind != .varchar or x.form != y.form) return if (x.kind == y.kind and x.kind != .varchar) x else null;
    const a = x.parts orelse return null;
    const b = y.parts orelse return null;
    if (a.types.len != b.types.len or a.names.len != b.names.len) return null;
    for (a.names, b.names) |m, n| if (!std.ascii.eqlIgnoreCase(m, n)) return null;
    const types = try arena.alloc(Type, a.types.len);
    for (types, a.types, b.types) |*to, m, n| to.* = try common(arena, m, n) orelse return null;
    const parts = try arena.create(table.Parts);
    parts.* = .{ .names = a.names, .types = types, .size = if (a.size == b.size) a.size else 0 };
    var result = x;
    result.parts = parts;
    return result;
}

pub fn isNumeric(t: Type) bool {
    return t.kind == .bigint or t.kind == .decimal or t.kind == .double or t.is(.wide) or t.is(.big);
}

// --- Lists, structs and maps

/// One element. A text or boxed value has its bytes, and all others their integer.
pub const Cell = union(enum) { null, int: i64, bytes: []const u8 };

const end_mark = 0;
const value_mark = 1;
/// Behind all values.
const null_mark = 2;

/// Adds an element of a list, or a field of a struct.
pub fn append(gpa: Allocator, out: *std.ArrayList(u8), t: Type, cell: Cell) Allocator.Error!void {
    if (cell == .null) return out.append(gpa, null_mark);
    try out.ensureUnusedCapacity(gpa, 9);
    out.appendAssumeCapacity(value_mark);
    switch (cell) {
        .null => unreachable,
        .int => |v| {
            var bits: u64 = @bitCast(v);
            // Negative doubles have the opposite order.
            bits = if (t.kind == .double and v < 0) ~bits else bits ^ (1 << 63);
            var bytes: [8]u8 = undefined;
            std.mem.writeInt(u64, &bytes, bits, .big);
            out.appendSliceAssumeCapacity(&bytes);
        },
        .bytes => |bytes| {
            if (sizeOf(t)) |n| {
                std.debug.assert(bytes.len == n);
                return out.appendSlice(gpa, bytes);
            }
            var rest = bytes;
            while (std.mem.indexOfScalar(u8, rest, 0)) |zero| {
                try out.appendSlice(gpa, rest[0 .. zero + 1]);
                try out.append(gpa, 255);
                rest = rest[zero + 1 ..];
            }
            try out.appendSlice(gpa, rest);
            try out.appendSlice(gpa, &.{ 0, 1 });
        },
    }
}

pub fn finish(gpa: Allocator, out: *std.ArrayList(u8)) Allocator.Error!void {
    try out.append(gpa, end_mark);
}

/// How many bytes each value has, if all have the same.
fn sizeOf(t: Type) ?usize {
    if (t.kind != .varchar) return 8;
    return switch (t.form) {
        .wide => 16,
        .interval => 32,
        .clock => 12,
        .nanos => 8,
        else => null,
    };
}

/// Goes through the elements of a list or map, or the fields of a struct.
pub const Elements = struct {
    arena: Allocator,
    type: Type,
    bytes: []const u8,
    at: usize = 0,
    index: usize = 0,

    pub fn next(x: *Elements) Allocator.Error!?Cell {
        const parts = (x.type.parts orelse return null).types;
        if (x.at >= x.bytes.len or (x.type.form == .record and x.index >= parts.len)) return null;
        const t = parts[if (x.type.form == .record) x.index else 0];
        const mark = x.bytes[x.at];
        x.at += 1;
        x.index += 1;
        if (mark == null_mark) return .null;
        if (mark != value_mark) return null;
        const rest = x.bytes[x.at..];
        if (sizeOf(t)) |n| {
            if (rest.len < n) return null;
            x.at += n;
            if (t.kind == .varchar) return .{ .bytes = rest[0..n] };
            const bits = std.mem.readInt(u64, rest[0..8], .big);
            return .{ .int = @bitCast(if (t.kind == .double and bits >> 63 == 0) ~bits else bits ^ (1 << 63)) };
        }
        var out: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        while (std.mem.indexOfScalarPos(u8, rest, i, 0)) |zero| {
            if (zero + 1 >= rest.len) return null;
            if (rest[zero + 1] == 1) {
                x.at += zero + 2;
                if (i == 0) return .{ .bytes = rest[0..zero] };
                try out.appendSlice(x.arena, rest[i..zero]);
                return .{ .bytes = out.items };
            }
            try out.appendSlice(x.arena, rest[i .. zero + 1]);
            i = zero + 2;
        }
        return null;
    }
};

/// All elements of a value.
pub fn elementsOf(arena: Allocator, t: Type, bytes: []const u8) Allocator.Error![]const Cell {
    var x: Elements = .{ .arena = arena, .type = t, .bytes = bytes };
    var out: std.ArrayList(Cell) = .empty;
    while (try x.next()) |cell| try out.append(arena, cell);
    return out.items;
}

// --- Casts

/// A value as another type has it. Null if it does not fit, or if there is no way from one type to
/// the other.
pub fn cast(arena: Allocator, from: Type, to: Type, cell: Cell) Allocator.Error!?Cell {
    if (cell == .null or from.same(to)) return cell;
    if (to.isText()) {
        var out: Writer.Allocating = .init(arena);
        printCell(arena, &out.writer, from, cell) catch return error.OutOfMemory;
        return .{ .bytes = out.written() };
    }
    if (from.isText()) {
        if (to.kind == .varchar) return .{ .bytes = try parse(arena, cell.bytes, to) orelse return null };
        return .{ .int = table.parseValue(cell.bytes, to) orelse return null };
    }
    if (kinds.known(from, to)) return kinds.cast(arena, from, to, cell);
    if (from.kind == .varchar and to.kind == .varchar and from.form != .wide) {
        const inner = from.parts orelse return null;
        const outer = to.parts orelse return null;
        if (from.form != to.form or (from.form != .list and from.form != .record and from.form != .map)) return null;
        if (from.form == .record and inner.types.len != outer.types.len) return null;
        var out: std.ArrayList(u8) = .empty;
        var x: Elements = .{ .arena = arena, .type = from, .bytes = cell.bytes };
        if (outer.size > 0 and from.form == .list and (try elementsOf(arena, from, cell.bytes)).len != outer.size) return null;
        while (try x.next()) |element| {
            const i = if (from.form == .record) x.index - 1 else 0;
            try append(arena, &out, outer.types[i], try cast(arena, inner.types[i], outer.types[i], element) orelse return null);
        }
        if (from.form != .record) try finish(arena, &out);
        return .{ .bytes = out.items };
    }
    if (from.isZoned() and @abs(cell.int) >= table.infinite_time and to.kind == .timestamp) return cell;
    if (from.isZoned()) {
        const local: Cell = .{ .int = zones.of(from).toLocal(cell.int) };
        return cast(arena, .{ .kind = .timestamp }, to, local);
    }
    if (to.isZoned()) {
        const local = try cast(arena, from, .{ .kind = .timestamp }, cell) orelse return null;
        if (@abs(local.int) >= table.infinite_time) return local;
        return .{ .int = zones.of(to).toUtc(local.int) };
    }
    if (from.kind == .timestamp and to.kind == .timestamp) return .{ .int = table.roundMoment(cell.int, to) };
    if (from.kind == .date and to.kind == .timestamp) return .{ .int = if (@abs(cell.int) >= table.infinite_date) @as(i64, std.math.sign(cell.int)) * table.infinite_time else std.math.mul(i64, cell.int, table.day_micros) catch return null };
    if (from.kind == .timestamp and @abs(cell.int) >= table.infinite_time) return if (to.kind == .date) .{ .int = @as(i64, std.math.sign(cell.int)) * table.infinite_date } else null;
    if (from.kind == .timestamp and to.kind == .date) return .{ .int = @divFloor(cell.int, table.day_micros) };
    if (from.kind == .timestamp and to.kind == .time) return .{ .int = @mod(cell.int, table.day_micros) };
    if (from.kind == .double) {
        const x: f64 = @bitCast(cell.int);
        if (to.kind == .double) {
            const rounded = table.parseRounded(x, to);
            // Too large for FLOAT.
            return if (std.math.isFinite(x) and !std.math.isFinite(@as(f64, @bitCast(rounded)))) null else .{ .int = rounded };
        }
        if (to.kind == .boolean) return .{ .int = @intFromBool(x != 0) };
        return whole(arena, wideOfDouble(x, to.scale) orelse return null, to);
    }
    const scale = from.scale;
    const v: i128 = if (from.kind == .varchar) (if (from.form == .wide) wideOf(cell.bytes) else return null) else switch (from.kind) {
        .bigint, .decimal, .boolean => cell.int,
        else => return null,
    };
    if (to.kind == .double) return .{ .int = table.parseRounded(doubleOf(v, scale), to) };
    if (to.kind == .boolean) return .{ .int = @intFromBool(v != 0) };
    return whole(arena, rescale(v, scale, to.scale) orelse return null, to);
}

fn whole(arena: Allocator, v: i128, to: Type) Allocator.Error!?Cell {
    if (to.kind == .varchar) {
        if (to.form != .wide or !fitsWide(v, to)) return null;
        return .{ .bytes = try arena.dupe(u8, &putWide(v)) };
    }
    if (to.kind != .bigint and to.kind != .decimal) return null;
    const range = to.range();
    return if (v >= range[0] and v <= range[1]) .{ .int = @intCast(v) } else null;
}

// --- Text

pub const PrintError = Writer.Error || Allocator.Error;

/// A value of a type that has a form, as text.
pub fn print(arena: Allocator, w: *Writer, t: Type, bytes: []const u8) PrintError!void {
    switch (t.form) {
        .text, .uuid => try w.writeAll(bytes),
        .zoned => unreachable, // is no varchar
        .member => try w.writeAll(bytes[@min(2, bytes.len)..]),
        .wide => try printWide(w, wideOf(bytes), t.scale),
        .interval => try printInterval(w, intervalOf(bytes)),
        .big, .bits, .choice, .json, .clock, .nanos => try kinds.print(arena, w, t, bytes),
        .blob => for (bytes) |c| {
            if (std.ascii.isPrint(c) and c != '\\' and c != '\'' and c != '"') try w.writeByte(c) else try w.print("\\x{X:0>2}", .{c});
        },
        .list, .record, .map => {
            const parts = t.parts orelse return;
            const unnamed = t.form == .record and parts.names.len == 0;
            try w.writeByte(if (t.form == .list) '[' else if (unnamed) '(' else '{');
            var x: Elements = .{ .arena = arena, .type = t, .bytes = bytes };
            while (try x.next()) |cell| {
                const i = x.index - 1;
                if (i > 0) try w.writeAll(", ");
                if (t.form == .map) {
                    const pair = try elementsOf(arena, parts.types[0], if (cell == .bytes) cell.bytes else "");
                    const own = parts.types[0].parts.?.types;
                    if (pair.len != 2) continue;
                    try printInside(arena, w, own[0], pair[0]);
                    try w.writeByte('=');
                    try printInside(arena, w, own[1], pair[1]);
                    continue;
                }
                if (t.form == .record and !unnamed) {
                    try writeQuoted(w, parts.names[i]);
                    try w.writeAll(": ");
                }
                const own = parts.types[if (t.form == .record) i else 0];
                // Without quotes, as in DuckDB.
                if (t.form == .list and own.is(.json)) try printCell(arena, w, own, cell) else try printInside(arena, w, own, cell);
            }
            try w.writeByte(if (t.form == .list) ']' else if (unnamed) ')' else '}');
        },
    }
}

fn printInside(arena: Allocator, w: *Writer, t: Type, cell: Cell) PrintError!void {
    if (t.kind == .varchar and (t.form == .list or t.form == .record or t.form == .map or t.form == .wide or t.form == .big or t.form == .choice)) return printCell(arena, w, t, cell);
    if (cell == .null or t.kind == .bigint or t.kind == .decimal or t.kind == .double) return printCell(arena, w, t, cell);
    var out: Writer.Allocating = .init(arena);
    try printCell(arena, &out.writer, t, cell);
    const text = out.written();
    const special = text.len == 0 or text[0] == ' ' or text[text.len - 1] == ' ' or std.ascii.eqlIgnoreCase(text, "null") or
        std.mem.indexOfAny(u8, text, ",[]{}()\"'\\:=") != null;
    if (special) try writeQuoted(w, text) else try w.writeAll(text);
}

fn writeQuoted(w: *Writer, text: []const u8) Writer.Error!void {
    try w.writeByte('\'');
    for (text) |c| {
        if (c == '\'' or c == '\\') try w.writeByte('\\');
        try w.writeByte(c);
    }
    try w.writeByte('\'');
}

/// Any value as text. NULL is the word.
pub fn printCell(arena: Allocator, w: *Writer, t: Type, cell: Cell) PrintError!void {
    switch (cell) {
        .null => try w.writeAll("NULL"),
        .int => |v| if (t.kind == .double) try write.writeFloating(w, t, @bitCast(v)) else try write.writeInteger(w, t, v),
        .bytes => |bytes| try print(arena, w, t, bytes),
    }
}

pub fn printJson(arena: Allocator, w: *Writer, t: Type, cell: Cell) PrintError!void {
    switch (cell) {
        .null => return w.writeAll("null"),
        .int => |v| return write.writeJsonNumber(w, t, v),
        .bytes => {},
    }
    const bytes = cell.bytes;
    switch (t.form) {
        .text => try write.writeJsonText(w, bytes),
        .wide => try printWide(w, wideOf(bytes), t.scale),
        .json => try w.writeAll(if (bytes.len == 0) "null" else bytes),
        .big => try kinds.print(arena, w, t, bytes),
        .choice => {
            const i, const inner = try kinds.memberOf(arena, t, bytes) orelse return w.writeAll("null");
            try w.writeByte('{');
            try write.writeJsonText(w, t.parts.?.names[i]);
            try w.writeByte(':');
            try printJson(arena, w, t.parts.?.types[i], inner);
            try w.writeByte('}');
        },
        .list, .record, .map => {
            const parts = t.parts orelse return w.writeAll("null");
            const array = t.form == .list or (t.form == .record and parts.names.len == 0);
            try w.writeByte(if (array) '[' else '{');
            var x: Elements = .{ .arena = arena, .type = t, .bytes = bytes };
            while (try x.next()) |element| {
                const i = x.index - 1;
                if (i > 0) try w.writeByte(',');
                if (t.form == .map) {
                    const pair = try elementsOf(arena, parts.types[0], if (element == .bytes) element.bytes else "");
                    if (pair.len != 2) continue;
                    const own = parts.types[0].parts.?.types;
                    var name: Writer.Allocating = .init(arena);
                    try printCell(arena, &name.writer, own[0], pair[0]);
                    try write.writeJsonText(w, name.written());
                    try w.writeByte(':');
                    try printJson(arena, w, own[1], pair[1]);
                    continue;
                }
                if (!array) {
                    try write.writeJsonText(w, parts.names[i]);
                    try w.writeByte(':');
                }
                try printJson(arena, w, parts.types[if (t.form == .record) i else 0], element);
            }
            try w.writeByte(if (array) ']' else '}');
        },
        else => {
            var out: Writer.Allocating = .init(arena);
            try print(arena, &out.writer, t, bytes);
            try write.writeJsonText(w, out.written());
        },
    }
}

/// The bytes of a value that is written as text. Null if it is not one.
pub fn parse(arena: Allocator, given: []const u8, t: Type) Allocator.Error!?[]const u8 {
    const text = std.mem.trim(u8, given, " \t\r\n");
    switch (t.form) {
        .text => return given,
        .zoned => unreachable, // is no varchar
        .wide => {
            const v = parseWide(text, t.scale) orelse return null;
            return if (fitsWide(v, t)) try arena.dupe(u8, &putWide(v)) else null;
        },
        .interval => return try arena.dupe(u8, &putInterval(parseInterval(text) orelse return null)),
        .big, .bits, .choice, .json, .clock, .nanos => return kinds.parse(arena, text, t),
        .uuid => {
            var from = text;
            if (from.len > 1 and from[0] == '{' and from[from.len - 1] == '}') from = from[1 .. from.len - 1];
            const out = try arena.alloc(u8, 36);
            var n: usize = 0;
            for (from) |c| {
                if (c == '-') {
                    if (n == 0) return null;
                    continue;
                }
                if (n == 8 or n == 13 or n == 18 or n == 23) {
                    out[n] = '-';
                    n += 1;
                }
                if (n == 36 or !std.ascii.isHex(c)) return null;
                out[n] = std.ascii.toLower(c);
                n += 1;
            }
            return if (n == 36 and from[from.len - 1] != '-') out else null;
        },
        .blob => {
            var out: std.ArrayList(u8) = try .initCapacity(arena, given.len);
            var i: usize = 0;
            while (i < given.len) : (i += 1) {
                if (given[i] != '\\') {
                    // Other letters would need an encoding.
                    if (given[i] > 127) return null;
                    out.appendAssumeCapacity(given[i]);
                    continue;
                }
                if (given.len - i < 4 or given[i + 1] != 'x') return null;
                out.appendAssumeCapacity(std.fmt.parseInt(u8, given[i + 2 ..][0..2], 16) catch return null);
                i += 3;
            }
            return out.items;
        },
        .member => {
            const names = (t.parts orelse return null).names;
            for (names, 0..) |name, i| if (std.mem.eql(u8, name, given)) return try member(arena, t, i);
            return null;
        },
        .list, .record, .map => {
            var p: Nested = .{ .arena = arena, .text = text };
            const cell = try p.value(t) orelse return null;
            p.space();
            return if (p.at == text.len and cell == .bytes) cell.bytes else null;
        },
    }
}

/// The value of an ENUM at a place in its list.
pub fn member(arena: Allocator, t: Type, i: usize) Allocator.Error![]const u8 {
    const name = t.parts.?.names[i];
    const out = try arena.alloc(u8, name.len + 2);
    std.mem.writeInt(u16, out[0..2], @intCast(i), .big);
    @memcpy(out[2..], name);
    return out;
}

/// Lists and structs that are written as text. The type says how deep they go.
const Nested = struct {
    arena: Allocator,
    text: []const u8,
    at: usize = 0,

    fn space(p: *Nested) void {
        while (p.at < p.text.len and std.ascii.isWhitespace(p.text[p.at])) p.at += 1;
    }

    fn accept(p: *Nested, c: u8) bool {
        p.space();
        if (p.at >= p.text.len or p.text[p.at] != c) return false;
        p.at += 1;
        return true;
    }

    /// Null if it is not a value of the type.
    fn value(p: *Nested, t: Type) Allocator.Error!?Cell {
        const nested = t.kind == .varchar and (t.form == .list or t.form == .record or t.form == .map);
        p.space();
        if (!nested) {
            const word = try p.piece() orelse return null;
            if (!word.quoted and std.ascii.eqlIgnoreCase(word.text, "null")) return .null;
            if (t.kind == .varchar) return .{ .bytes = try parse(p.arena, word.text, t) orelse return null };
            return .{ .int = table.parseValue(word.text, t) orelse return null };
        }
        if (p.text.len - p.at >= 4 and std.ascii.eqlIgnoreCase(p.text[p.at..][0..4], "null")) {
            p.at += 4;
            return .null;
        }
        const parts = t.parts orelse return null;
        var out: std.ArrayList(u8) = .empty;
        const unnamed = t.form == .record and parts.names.len == 0;
        const close: u8 = if (t.form == .list) ']' else if (unnamed) ')' else '}';
        if (!p.accept(if (t.form == .list) '[' else if (unnamed) '(' else '{')) return null;
        if (t.form == .record) {
            const cells = try p.arena.alloc(Cell, parts.types.len);
            @memset(cells, .null);
            var i: usize = 0;
            if (!p.accept(close)) while (true) : (i += 1) {
                var k = i;
                if (!unnamed) {
                    const name = try p.piece() orelse return null;
                    if (!p.accept(':')) return null;
                    k = for (parts.names, 0..) |n, x| {
                        if (std.ascii.eqlIgnoreCase(n, name.text)) break x;
                    } else return null;
                }
                if (k >= cells.len) return null;
                cells[k] = try p.value(parts.types[k]) orelse return null;
                if (p.accept(close)) break;
                if (!p.accept(',')) return null;
            };
            for (cells, parts.types) |cell, own| try append(p.arena, &out, own, cell);
            return .{ .bytes = out.items };
        }
        var n: usize = 0;
        if (!p.accept(close)) while (true) {
            n += 1;
            if (t.form == .map) {
                const own = parts.types[0].parts.?.types;
                var pair: std.ArrayList(u8) = .empty;
                try append(p.arena, &pair, own[0], try p.value(own[0]) orelse return null);
                if (!p.accept('=')) return null;
                try append(p.arena, &pair, own[1], try p.value(own[1]) orelse return null);
                try append(p.arena, &out, parts.types[0], .{ .bytes = pair.items });
            } else try append(p.arena, &out, parts.types[0], try p.value(parts.types[0]) orelse return null);
            if (p.accept(close)) break;
            if (!p.accept(',')) return null;
        };
        if (parts.size > 0 and n != parts.size) return null;
        try finish(p.arena, &out);
        return .{ .bytes = out.items };
    }

    const Piece = struct { text: []const u8, quoted: bool = false };

    /// A text in quotes, or what comes before the next sign.
    fn piece(p: *Nested) Allocator.Error!?Piece {
        p.space();
        if (p.at >= p.text.len) return null;
        const quote = p.text[p.at];
        if (quote == '\'' or quote == '"') {
            var out: std.ArrayList(u8) = .empty;
            p.at += 1;
            while (p.at < p.text.len) : (p.at += 1) {
                var c = p.text[p.at];
                if (c == quote) {
                    p.at += 1;
                    return .{ .text = out.items, .quoted = true };
                }
                if (c == '\\') {
                    p.at += 1;
                    if (p.at >= p.text.len) return null;
                    c = p.text[p.at];
                }
                try out.append(p.arena, c);
            }
            return null;
        }
        const from = p.at;
        while (p.at < p.text.len and std.mem.indexOfScalar(u8, ",]})=", p.text[p.at]) == null and !(p.text[p.at] == ':' and p.at + 1 < p.text.len and p.text[p.at + 1] == ' ')) p.at += 1;
        const found = std.mem.trimEnd(u8, p.text[from..p.at], " \t\r\n");
        return if (found.len == 0) null else .{ .text = found };
    }
};

const testing = std.testing;

fn expectText(arena: Allocator, t: Type, text: []const u8, expected: []const u8) !void {
    const bytes = (try parse(arena, text, t)).?;
    var out: Writer.Allocating = .init(arena);
    try print(arena, &out.writer, t, bytes);
    try testing.expectEqualStrings(expected, out.written());
}

test parse {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const huge: Type = .{ .kind = .varchar, .form = .wide, .precision = 39 };
    const money: Type = .{ .kind = .varchar, .form = .wide, .precision = 38, .scale = 2 };
    const span: Type = .{ .kind = .varchar, .form = .interval };
    const blob: Type = .{ .kind = .varchar, .form = .blob };
    const uuid: Type = .{ .kind = .varchar, .form = .uuid };
    const numbers: Type = .{ .kind = .varchar, .form = .list, .parts = &.{ .types = &.{.{ .kind = .bigint }} } };
    const texts: Type = .{ .kind = .varchar, .form = .list, .parts = &.{ .types = &.{.{ .kind = .varchar }} } };
    const record: Type = .{ .kind = .varchar, .form = .record, .parts = &.{ .names = &.{ "a", "b c" }, .types = &.{ numbers, .{ .kind = .varchar } } } };
    const all: Type = .{ .kind = .varchar, .form = .list, .parts = &.{ .types = &.{record} } };
    for ([_]struct { Type, []const u8, []const u8 }{
        .{ huge, "170141183460469231731687303715884105727", "170141183460469231731687303715884105727" },
        .{ huge, "-170141183460469231731687303715884105728", "-170141183460469231731687303715884105728" },
        .{ huge, "2.5", "3" },
        .{ money, "-1.555", "-1.56" },
        .{ money, "12345678901234567890.1", "12345678901234567890.10" },
        .{ span, "1 year 2 months 3 days 04:05:06.7", "1 year 2 months 3 days 04:05:06.7" },
        .{ span, "-90 minutes", "-01:30:00" },
        .{ span, "1.5 days", "1 day 12:00:00" },
        .{ blob, "a\\xFFb'", "a\\xFFb\\x27" },
        .{ uuid, "{A0EEBC999c0b4ef8bb6d6bb9bd380a11}", "a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11" },
        .{ numbers, " [1, null,-3 ] ", "[1, NULL, -3]" },
        .{ numbers, "[]", "[]" },
        .{ texts, "[a b, 'it\\'s', '', \"x,y\", 'null', NULL]", "[a b, 'it\\'s', '', 'x,y', 'null', NULL]" },
        .{ all, "[{'b c': x, a: [1]}, {}, null]", "[{'a': [1], 'b c': x}, {'a': NULL, 'b c': NULL}, NULL]" },
    }) |c| try expectText(arena, c[0], c[1], c[2]);
    for ([_]struct { Type, []const u8 }{
        .{ huge, "170141183460469231731687303715884105728" }, .{ huge, "" },                                    .{ huge, "-" },         .{ huge, "1x" },
        .{ money, "1e37" },                                   .{ span, "x" },                                   .{ span, "1" },         .{ span, "1 fortnight" },
        .{ span, "" },                                        .{ blob, "\\xF" },
        .{ blob, "ü" },
        .{ uuid, "x" },                                       .{ uuid, "a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a1" }, .{ numbers, "[1" },     .{ numbers, "[x]" },
        .{ numbers, "1" },                                    .{ numbers, "[1,]" },                             .{ all, "[{'z': 1}]" }, .{ texts, "['a" },
    }) |c| try testing.expectEqual(null, try parse(arena, c[1], c[0]));
}

test "bytes have the order of the values" {
    var random: std.Random.DefaultPrng = .init(2);
    const r = random.random();
    for (0..2000) |_| {
        const shift = r.uintLessThan(u7, 127);
        const a = r.int(i128) >> shift;
        const b = r.int(i128) >> shift;
        try testing.expectEqual(std.math.order(a, b), std.mem.order(u8, &putWide(a), &putWide(b)));
        try testing.expectEqual(a, wideOf(&putWide(a)));
    }
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const texts: Type = .{ .kind = .varchar, .form = .list, .parts = &.{ .types = &.{.{ .kind = .varchar }} } };
    const doubles: Type = .{ .kind = .varchar, .form = .list, .parts = &.{ .types = &.{.{ .kind = .double }} } };
    for ([_]struct { Type, []const []const u8 }{
        .{ texts, &.{ "[]", "['']", "['', a]", "[a]", "[a, a]", "[ab]", "[b]", "[null]" } },
        .{ doubles, &.{ "[-2]", "[-1.5]", "[-1.5, 0]", "[0]", "[1e-9]", "[3]", "[null]" } },
    }) |c| for (c[1][0 .. c[1].len - 1], c[1][1..]) |low, high|
        try testing.expectEqual(.lt, std.mem.order(u8, (try parse(arena, low, c[0])).?, (try parse(arena, high, c[0])).?));
}

test "damaged bytes and texts do not crash" {
    var random: std.Random.DefaultPrng = .init(3);
    const r = random.random();
    const pair: Type = .{ .kind = .varchar, .form = .record, .parts = &.{ .names = &.{ "key", "value" }, .types = &.{ .{ .kind = .varchar }, .{ .kind = .double } } } };
    const map: Type = .{ .kind = .varchar, .form = .map, .parts = &.{ .types = &.{pair} } };
    const list: Type = .{ .kind = .varchar, .form = .list, .parts = &.{ .types = &.{map} } };
    for (0..3000) |_| {
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const text = try arena.dupe(u8, "[{a=1.5, 'b\\'c'=null}, {}, null]");
        const good = (try parse(arena, text, list)).?;
        const bytes = try arena.dupe(u8, good);
        for (0..r.intRangeAtMost(usize, 1, 3)) |_| bytes[r.uintLessThan(usize, bytes.len)] = r.uintAtMost(u8, 3) *% r.int(u8);
        for ([_]Type{ list, map, pair, .{ .kind = .varchar, .form = .wide, .scale = 3 }, .{ .kind = .varchar, .form = .interval }, .{ .kind = .varchar, .form = .member }, .{ .kind = .varchar, .form = .blob } }) |t| {
            var out: Writer.Allocating = .init(arena);
            try print(arena, &out.writer, t, bytes[0..r.uintAtMost(usize, bytes.len)]);
            try printJson(arena, &out.writer, t, .{ .bytes = bytes });
        }
        text[r.uintLessThan(usize, text.len)] = r.int(u8);
        _ = try parse(arena, text, list);
    }
}
