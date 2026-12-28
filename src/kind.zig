//! Types that DuckDB has and few tables use: BIGNUM and UHUGEINT, BIT, UNION, JSON, TIMETZ and
//! TIMESTAMP_NS. Like those of `boxed.zig`, their bytes have the order of the values, and reading
//! them is safe whatever they are.
const std = @import("std");
const boxed = @import("boxed.zig");
const functions = @import("function.zig");
const json = @import("json.zig");
const table = @import("table.zig");
const write = @import("write.zig");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Big = std.math.big.int.Managed;
const Cell = boxed.Cell;
const Context = functions.Context;
const Error = functions.Error;
const Function = functions.Function;
const Type = table.Type;
const Value = functions.Value;

// --- Whole numbers of any size

/// More digits than DuckDB takes would only cost time.
const most_digits = 100_000;

/// A sign, the number of bytes, and the bytes, all of them inverted below zero.
pub fn putBig(arena: Allocator, v: *const Big) Allocator.Error![]const u8 {
    const c = v.toConst();
    const n = if (c.eqlZero()) 0 else (c.bitCountAbs() + 7) / 8;
    const out = try arena.alloc(u8, 5 + n);
    out[0] = 1;
    std.mem.writeInt(u32, out[1..5], @intCast(n), .big);
    c.abs().writeTwosComplement(out[5..], .big);
    if (!c.positive and n > 0) for (out) |*x| {
        x.* = ~x.*;
    };
    if (!c.positive and n > 0) out[0] = 0;
    return out;
}

pub fn bigOf(arena: Allocator, bytes: []const u8) Allocator.Error!Big {
    var v: Big = try .init(arena);
    if (bytes.len <= 5) return v;
    const negative = bytes[0] == 0;
    const own = try arena.dupe(u8, bytes[5..]);
    if (negative) for (own) |*x| {
        x.* = ~x.*;
    };
    try v.ensureCapacity(own.len / @sizeOf(std.math.big.Limb) + 1);
    var m = v.toMutable();
    m.readTwosComplement(own, own.len * 8, .big, .unsigned);
    v.setMetadata(m.positive, m.len);
    if (negative) v.negate();
    return v;
}

/// Null if a text is no whole number, or too long.
fn readBig(arena: Allocator, text: []const u8) Allocator.Error!?Big {
    var digits = text;
    if (digits.len > 0 and (digits[0] == '-' or digits[0] == '+')) digits = digits[1..];
    if (digits.len == 0 or digits.len > most_digits or std.mem.indexOfNone(u8, digits, "0123456789") != null) return null;
    var v: Big = try .init(arena);
    v.setString(10, digits) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else null;
    if (text[0] == '-') v.negate();
    return v;
}

fn fitsBig(v: *const Big, t: Type) bool {
    if (t.precision != table.Type.unsigned_huge.precision) return true;
    return v.isPositive() and v.toConst().bitCountAbs() <= 128 or v.eqlZero();
}

fn bigFrom(arena: Allocator, v: Big, t: Type) Allocator.Error!?[]const u8 {
    return if (fitsBig(&v, t)) try putBig(arena, &v) else null;
}

pub fn doubleOf(arena: Allocator, v: *const Big) Allocator.Error!f64 {
    const text = v.toString(arena, 10, .lower) catch return error.OutOfMemory;
    return std.fmt.parseFloat(f64, text) catch 0;
}

// --- Times of a day in a zone

/// The time in UTC, and then the offset, where the larger one is first.
pub fn putClock(micros: i64, offset: i32) [12]u8 {
    var out: [12]u8 = undefined;
    std.mem.writeInt(u64, out[0..8], @as(u64, @bitCast(micros - @as(i64, offset) * 1_000_000)) ^ (1 << 63), .big);
    std.mem.writeInt(u32, out[8..12], @as(u32, @bitCast(-offset)) ^ (1 << 31), .big);
    return out;
}

/// What the clock shows, and the seconds that it is before UTC.
pub fn clockOf(bytes: []const u8) struct { i64, i32 } {
    if (bytes.len != 12) return .{ 0, 0 };
    const utc: i64 = @bitCast(std.mem.readInt(u64, bytes[0..8], .big) ^ (1 << 63));
    const inverse: i32 = @bitCast(std.mem.readInt(u32, bytes[8..12], .big) ^ (1 << 31));
    const offset = std.math.clamp(-@as(i64, inverse), -86_400, 86_400);
    return .{ std.math.clamp(utc +| offset * 1_000_000, 0, table.day_micros), @intCast(offset) };
}

fn readClock(text: []const u8) ?[12]u8 {
    const at = std.mem.lastIndexOfAny(u8, text, "+-") orelse {
        const zulu = text.len > 0 and (text[text.len - 1] == 'Z' or text[text.len - 1] == 'z');
        return putClock(table.parseClock(text[0 .. text.len - @intFromBool(zulu)], false) orelse return null, 0);
    };
    const micros = table.parseClock(std.mem.trimEnd(u8, text[0..at], " "), false) orelse return null;
    var parts = std.mem.splitScalar(u8, text[at + 1 ..], ':');
    var seconds: i32 = 0;
    var unit: i32 = 3600;
    while (parts.next()) |part| : (unit = @divTrunc(unit, 60)) {
        if (unit == 0 or part.len == 0 or part.len > 2) return null;
        const n = std.fmt.parseInt(u8, part, 10) catch return null;
        if (n > 59) return null;
        seconds += n * unit;
    }
    if (seconds >= 16 * 3600) return null;
    return putClock(micros, if (text[at] == '-') -seconds else seconds);
}

fn printClock(w: *Writer, bytes: []const u8) Writer.Error!void {
    const micros, const offset = clockOf(bytes);
    try write.writeClock(w, @intCast(micros));
    const seconds = @abs(offset);
    try w.print("{c}{d:0>2}", .{ @as(u8, if (offset < 0) '-' else '+'), seconds / 3600 });
    if (seconds % 3600 > 0) try w.print(":{d:0>2}", .{seconds / 60 % 60});
    if (seconds % 60 > 0) try w.print(":{d:0>2}", .{seconds % 60});
}

// --- Nanoseconds

pub fn putNanos(v: i64) [8]u8 {
    var out: [8]u8 = undefined;
    std.mem.writeInt(u64, &out, @as(u64, @bitCast(v)) ^ (1 << 63), .big);
    return out;
}

pub fn nanosOf(bytes: []const u8) i64 {
    if (bytes.len != 8) return 0;
    return @bitCast(std.mem.readInt(u64, bytes[0..8], .big) ^ (1 << 63));
}

/// Half away from zero, as DuckDB does it.
fn microsOf(nanos: i64) i64 {
    const rest = @mod(nanos, 1000);
    return @divFloor(nanos, 1000) + @intFromBool(rest >= 500);
}

fn nanosFrom(micros: i64) ?i64 {
    return std.math.mul(i64, micros, 1000) catch null;
}

fn readNanos(text: []const u8) ?i64 {
    // Up to three digits behind those of a timestamp.
    var short = text;
    var more: i64 = 0;
    if (std.mem.lastIndexOfScalar(u8, text, '.')) |dot| {
        const digits = text[dot + 1 ..];
        if (digits.len > 6) {
            if (digits.len > 9 or std.mem.indexOfNone(u8, digits, "0123456789") != null) return null;
            more = std.fmt.parseInt(i64, digits[6..], 10) catch return null;
            for (digits.len..9) |_| more *= 10;
            short = text[0 .. dot + 7];
        }
    }
    const micros = table.readTimestamp(short) orelse return null;
    if (@abs(micros) >= table.infinite_time) return null;
    return std.math.add(i64, nanosFrom(micros) orelse return null, more) catch null;
}

fn printNanos(w: *Writer, v: i64) Writer.Error!void {
    const second = @divFloor(v, 1_000_000_000);
    const rest: u64 = @intCast(v - second * 1_000_000_000);
    try write.writeInteger(w, .{ .kind = .timestamp }, second * 1_000_000);
    if (rest == 0) return;
    var buffer: [9]u8 = undefined;
    const digits = std.fmt.bufPrint(&buffer, "{d:0>9}", .{rest}) catch unreachable;
    try w.print(".{s}", .{std.mem.trimEnd(u8, digits, "0")});
}

// --- Unions

/// The number of the member, and its value as a struct with one field has it.
fn putMember(arena: Allocator, t: Type, i: usize, cell: Cell) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(arena, @intCast(i));
    try boxed.append(arena, &out, t.parts.?.types[i], cell);
    return out.items;
}

/// Null if the bytes are not those of a union.
pub fn memberOf(arena: Allocator, t: Type, bytes: []const u8) Allocator.Error!?struct { usize, Cell } {
    const parts = t.parts orelse return null;
    if (bytes.len < 2 or bytes[0] >= parts.types.len) return null;
    const i = bytes[0];
    const inner: table.Parts = .{ .types = parts.types[i .. i + 1] };
    const cells = try boxed.elementsOf(arena, .{ .kind = .varchar, .form = .record, .parts = &inner }, bytes[1..]);
    return if (cells.len == 1) .{ i, cells[0] } else null;
}

/// The member that a value of a type becomes. Null if there is none, or if it is not clear.
pub fn memberFor(from: Type, to: Type) ?usize {
    const types = (to.parts orelse return null).types;
    for (types, 0..) |t, i| if (t.same(from)) return i;
    if (from.isUnknown()) return 0;
    var best: ?usize = null;
    var least: usize = std.math.maxInt(usize);
    for (types, 0..) |t, i| {
        const cost: usize = if (from.kind == .bigint and t.kind == .bigint) (if (t.bits >= from.bits) t.bits else 200 - t.bits) else if (from.kind == .bigint and t.is(.wide)) 300 else if (from.kind == .bigint and t.kind == .double) 400 else if (from.kind == .decimal and t.kind == .decimal) 500 else if (from.kind == .decimal and t.kind == .double) 600 else if (from.kind == .double and t.kind == .double) 700 else if (from.kind == .date and t.kind == .timestamp) 800 else continue;
        if (cost < least) {
            best = i;
            least = cost;
        }
    }
    return best;
}

// --- Casts

/// Whether `cast` knows these two types.
pub fn known(from: Type, to: Type) bool {
    for ([_]Type{ from, to }) |t| if (t.kind == .varchar) switch (t.form) {
        .big, .bits, .choice, .json, .clock, .nanos => return true,
        else => {},
    };
    return false;
}

/// Whether some values of a type are those of another, where one of them is from here.
pub fn castable(from: Type, to: Type) bool {
    if (from.isText() or to.isText() or from.is(.json) or to.is(.json)) return true;
    if (to.is(.choice)) return from.is(.choice) or memberFor(from, to) != null;
    if (to.is(.bits)) return from.kind == .bigint or from.kind == .double or from.kind == .boolean or from.is(.blob);
    if (from.is(.bits)) return to.kind == .bigint or to.kind == .double or to.kind == .boolean or to.is(.blob) or to.is(.wide);
    const from_big = from.is(.big);
    if (from_big or to.is(.big)) return boxed.isNumeric(if (from_big) to else from) and (from_big or from.scale == 0);
    if (to.is(.clock)) return from.kind == .time or from.isZoned();
    if (from.is(.clock)) return to.kind == .time;
    if (to.is(.nanos)) return from.kind == .timestamp or from.kind == .date;
    if (from.is(.nanos)) return to.kind == .timestamp or to.kind == .date or to.kind == .time;
    return false;
}

/// `boxed.cast` for types of which one is from here, and that are no text. Null if a value does not fit.
pub fn cast(arena: Allocator, from: Type, to: Type, cell: Cell) Allocator.Error!?Cell {
    if (to.is(.json)) {
        var out: Writer.Allocating = .init(arena);
        boxed.printJson(arena, &out.writer, from, cell) catch return error.OutOfMemory;
        return .{ .bytes = out.written() };
    }
    if (from.is(.json)) return fromJson(arena, to, cell.bytes, .exact);
    if (to.is(.choice)) {
        if (from.is(.choice)) {
            const i, const inner = try memberOf(arena, from, cell.bytes) orelse return null;
            for (to.parts.?.names, 0..) |name, k| if (std.ascii.eqlIgnoreCase(name, from.parts.?.names[i]))
                return .{ .bytes = try putMember(arena, to, k, try boxed.cast(arena, from.parts.?.types[i], to.parts.?.types[k], inner) orelse return null) };
            return null;
        }
        const i = memberFor(from, to) orelse return null;
        return .{ .bytes = try putMember(arena, to, i, try boxed.cast(arena, from, to.parts.?.types[i], cell) orelse return null) };
    }
    if (from.is(.choice)) return null;
    if (to.is(.bits)) return .{ .bytes = try bitsFrom(arena, from, cell) orelse return null };
    if (from.is(.bits)) return bitsTo(arena, to, cell.bytes);
    if (to.is(.big)) {
        if (from.is(.big)) return .{ .bytes = try bigFrom(arena, try bigOf(arena, cell.bytes), to) orelse return null };
        if (from.kind == .double) {
            const x: f64 = @bitCast(cell.int);
            if (!std.math.isFinite(x)) return null;
            var v: Big = try .init(arena);
            // The digits of a DOUBLE go up to 309.
            try v.ensureCapacity(1024 / @bitSizeOf(std.math.big.Limb) + 2);
            var m = v.toMutable();
            _ = m.setFloat(x, .nearest_even);
            v.setMetadata(m.positive, m.len);
            return .{ .bytes = try bigFrom(arena, v, to) orelse return null };
        }
        const wide = try boxed.cast(arena, from, .huge, cell) orelse return null;
        const v: Big = try .initSet(arena, boxed.wideOf(wide.bytes));
        return .{ .bytes = try bigFrom(arena, v, to) orelse return null };
    }
    if (from.is(.big)) {
        const v = try bigOf(arena, cell.bytes);
        if (to.kind == .double) return .{ .int = table.parseRounded(try doubleOf(arena, &v), to) };
        const small = v.toInt(i128) catch return null;
        return boxed.cast(arena, .huge, to, .{ .bytes = &boxed.putWide(small) });
    }
    if (to.is(.clock)) {
        if (from.kind == .time) return .{ .bytes = try arena.dupe(u8, &putClock(cell.int, 0)) };
        if (!from.isZoned() or @abs(cell.int) >= table.infinite_time) return null;
        const local = @import("zone.zig").of(from).toLocal(cell.int);
        return .{ .bytes = try arena.dupe(u8, &putClock(@mod(local, table.day_micros), @intCast(@divFloor(local - cell.int, 1_000_000)))) };
    }
    if (from.is(.clock)) return if (to.kind == .time) .{ .int = clockOf(cell.bytes)[0] } else null;
    if (to.is(.nanos)) {
        const moment = try boxed.cast(arena, from, .{ .kind = .timestamp }, cell) orelse return null;
        if (@abs(moment.int) >= table.infinite_time) return null;
        return .{ .bytes = try arena.dupe(u8, &putNanos(nanosFrom(moment.int) orelse return null)) };
    }
    if (from.is(.nanos)) {
        const v = nanosOf(cell.bytes);
        // A day has no digits that could be rounded up.
        const micros = if (to.kind == .timestamp) microsOf(v) else @divFloor(v, 1000);
        return boxed.cast(arena, .{ .kind = .timestamp }, to, .{ .int = micros });
    }
    return null;
}

pub fn print(arena: Allocator, w: *Writer, t: Type, bytes: []const u8) boxed.PrintError!void {
    switch (t.form) {
        .big => {
            const v = try bigOf(arena, bytes);
            try w.writeAll(v.toString(arena, 10, .lower) catch return error.OutOfMemory);
        },
        .bits, .json => try w.writeAll(bytes),
        .clock => try printClock(w, bytes),
        .nanos => try printNanos(w, nanosOf(bytes)),
        .choice => {
            const i, const cell = try memberOf(arena, t, bytes) orelse return;
            try boxed.printCell(arena, w, t.parts.?.types[i], cell);
        },
        else => unreachable, // is not from here
    }
}

pub fn parse(arena: Allocator, text: []const u8, t: Type) Allocator.Error!?[]const u8 {
    switch (t.form) {
        .big => return bigFrom(arena, try readBig(arena, text) orelse return null, t),
        .bits => {
            if (text.len == 0) return "0";
            return if (std.mem.indexOfNone(u8, text, "01") == null) text else null;
        },
        .json => return if (json.only(text)) |_| text else |_| null,
        .clock => return try arena.dupe(u8, &(readClock(text) orelse return null)),
        .nanos => return try arena.dupe(u8, &putNanos(readNanos(text) orelse return null)),
        .choice => {
            const types = (t.parts orelse return null).types;
            // A text is one, if there is such a member.
            for (types, 0..) |own, i| if (own.isText()) return try putMember(arena, t, i, .{ .bytes = text });
            for (types, 0..) |own, i| if (try boxed.cast(arena, .{ .kind = .varchar }, own, .{ .bytes = text })) |cell| return try putMember(arena, t, i, cell);
            return null;
        },
        else => unreachable, // is not from here
    }
}

// --- Bits

fn bitsFrom(arena: Allocator, from: Type, cell: Cell) Allocator.Error!?[]const u8 {
    var number: [8]u8 = undefined;
    const bytes: []const u8 = switch (from.kind) {
        .varchar => cell.bytes,
        .boolean => boolean: {
            number[0] = @intCast(cell.int);
            break :boolean number[0..1];
        },
        else => whole: {
            const size: usize = if (from.kind == .double) 8 else @max(1, @as(usize, from.bits) / 8);
            var v: [8]u8 = undefined;
            std.mem.writeInt(i64, &v, cell.int, .big);
            if (from.kind == .double and from.bits == 32) {
                std.mem.writeInt(u32, number[0..4], @bitCast(@as(f32, @floatCast(@as(f64, @bitCast(cell.int))))), .big);
                break :whole number[0..4];
            }
            @memcpy(number[0..size], v[8 - size ..]);
            break :whole number[0..size];
        },
    };
    if (bytes.len == 0) return null;
    const out = try arena.alloc(u8, bytes.len * 8);
    for (out, 0..) |*c, i| c.* = '0' + @as(u8, @intCast(bytes[i / 8] >> @intCast(7 - i % 8) & 1));
    return out;
}

fn bitsTo(arena: Allocator, to: Type, bits: []const u8) Allocator.Error!?Cell {
    if (to.is(.blob)) {
        const out = try arena.alloc(u8, (bits.len + 7) / 8);
        @memset(out, 0);
        const before = out.len * 8 - bits.len;
        for (bits, before..) |c, i| out[i / 8] |= (c & 1) << @intCast(7 - i % 8);
        return .{ .bytes = out };
    }
    var v: u128 = 0;
    for (bits) |c| {
        if (v >> 127 != 0) return null;
        v = v << 1 | (c & 1);
    }
    if (to.is(.wide)) return if (boxed.fitsWide(@bitCast(v), to)) .{ .bytes = try arena.dupe(u8, &boxed.putWide(@bitCast(v))) } else null;
    if (to.kind == .boolean) return .{ .int = @intFromBool(v != 0) };
    if (bits.len > 64) return null;
    const low: i64 = @bitCast(@as(u64, @truncate(v)));
    if (to.kind == .double) return if (to.bits == 64) .{ .int = low } else null;
    // As many bits as the type has can be a negative number.
    const width: usize = if (to.isUnsigned()) to.bits - 1 else to.bits;
    if (bits.len > width) return null;
    if (to.isUnsigned() or bits.len < width or width == 64) return .{ .int = low };
    return .{ .int = low << @intCast(64 - width) >> @intCast(64 - width) };
}

// --- JSON

pub const Fit = enum {
    /// What does not fit is NULL.
    loose,
    /// It is an error, also if a field is missing.
    strict,
    /// Also if there is a field that is not wanted, as in a cast.
    exact,
};

/// A JSON value as another type. Null if it does not fit and that is an error.
pub fn fromJson(arena: Allocator, to: Type, text: []const u8, how: Fit) Allocator.Error!?Cell {
    const value = json.only(text) catch return null;
    if (to.is(.json)) return .{ .bytes = value };
    const what = json.kindOf(value);
    if (what == .null) return .null;
    if (to.is(.list) or to.is(.record) or to.is(.map)) {
        const parts = to.parts orelse return null;
        if (if (to.is(.list)) what != .array else what != .object) return if (how == .loose) .null else null;
        var out: std.ArrayList(u8) = .empty;
        var members: json.Members = .init(value);
        if (to.is(.record)) {
            const cells = try arena.alloc(Cell, parts.types.len);
            @memset(cells, .null);
            const there = try arena.alloc(bool, parts.types.len);
            @memset(there, false);
            while (members.next()) |m| {
                const key = try json.unescape(arena, m.key);
                const i = for (parts.names, 0..) |name, i| {
                    if (std.mem.eql(u8, name, key)) break i;
                } else if (how == .exact) return null else continue;
                // The first of several with the same name counts.
                if (there[i]) continue;
                there[i] = true;
                cells[i] = try fromJson(arena, parts.types[i], m.value, how) orelse return null;
            }
            if (how != .loose and std.mem.indexOfScalar(bool, there, false) != null) return null;
            for (cells, parts.types) |cell, t| try boxed.append(arena, &out, t, cell);
            return .{ .bytes = out.items };
        }
        var n: usize = 0;
        while (members.next()) |m| : (n += 1) {
            if (to.is(.list)) {
                try boxed.append(arena, &out, parts.types[0], try fromJson(arena, parts.types[0], m.value, how) orelse return null);
                continue;
            }
            const own = parts.types[0].parts.?.types;
            var pair: std.ArrayList(u8) = .empty;
            const key = try boxed.cast(arena, .{ .kind = .varchar }, own[0], .{ .bytes = try json.unescape(arena, m.key) }) orelse return null;
            try boxed.append(arena, &pair, own[0], key);
            try boxed.append(arena, &pair, own[1], try fromJson(arena, own[1], m.value, how) orelse return null);
            try boxed.append(arena, &out, parts.types[0], .{ .bytes = pair.items });
        }
        if (parts.size > 0 and n != parts.size) return if (how == .loose) .null else null;
        try boxed.finish(arena, &out);
        return .{ .bytes = out.items };
    }
    const plain = try json.plain(arena, value) orelse return .null;
    if (try boxed.cast(arena, .{ .kind = .varchar }, to, .{ .bytes = plain })) |cell| return cell;
    if (what == .boolean and boxed.isNumeric(to)) return boxed.cast(arena, .{ .kind = .boolean }, to, .{ .int = @intFromBool(value[0] == 't') });
    return if (how == .loose) .null else null;
}

// --- Functions, which get their values as they are

const A = &.{.any};
const AA = &.{ .any, .any };
const AI = &.{ .any, .int };

fn arithmetic(comptime op: enum { add, sub, mul, div, mod }) Function {
    return .{ .name = "", .takes = AA, .gives = .any, .run = struct {
        fn f(c: *Context, a: []const Value) Error!Value {
            const x = try bigOf(c.arena, a[0].text);
            const y = try bigOf(c.arena, a[1].text);
            var r: Big = try .init(c.arena);
            var rest: Big = try .init(c.arena);
            switch (op) {
                .add => try r.add(&x, &y),
                .sub => try r.sub(&x, &y),
                .mul => try r.mul(&x, &y),
                .div, .mod => {
                    if (y.eqlZero()) return .null;
                    try r.divTrunc(&rest, &x, &y);
                    if (op == .mod) r = rest;
                },
            }
            return .{ .text = try bigFrom(c.arena, r, c.to) orelse return c.refuse("a number is out of range") };
        }
    }.f };
}

pub const big = struct {
    pub const add = arithmetic(.add);
    pub const sub = arithmetic(.sub);
    pub const mul = arithmetic(.mul);
    pub const div = arithmetic(.div);
    pub const mod = arithmetic(.mod);
};

/// Bits, and wide numbers without a sign, by the names that the parser gives to the operators.
pub const bit_functions = [_]Function{
    .{ .name = "bits_and", .takes = AA, .gives = .any, .run = both('&') },
    .{ .name = "bits_or", .takes = AA, .gives = .any, .run = both('|') },
    .{ .name = "xor", .takes = AA, .gives = .any, .run = both('^') },
    .{ .name = "bits_not", .takes = A, .gives = .any, .run = inverted },
    .{ .name = "bits_left", .takes = AI, .gives = .any, .run = shifted(true) },
    .{ .name = "bits_right", .takes = AI, .gives = .any, .run = shifted(false) },
};

fn both(comptime op: u8) *const fn (*Context, []const Value) Error!Value {
    return struct {
        fn f(c: *Context, a: []const Value) Error!Value {
            const x = a[0].text;
            const y = a[1].text;
            if (c.to.is(.wide)) {
                const m: u128 = @bitCast(boxed.wideOf(x));
                const n: u128 = @bitCast(boxed.wideOf(y));
                return .{ .text = try c.arena.dupe(u8, &boxed.putWide(@bitCast(combined(op, u128, m, n)))) };
            }
            if (x.len != y.len) return c.refuse("both sides must have as many bits");
            const out = try c.arena.alloc(u8, x.len);
            for (out, x, y) |*to, m, n| to.* = '0' + combined(op, u8, m & 1, n & 1);
            return .{ .text = out };
        }
    }.f;
}

fn combined(comptime op: u8, comptime T: type, x: T, y: T) T {
    return switch (op) {
        '&' => x & y,
        '|' => x | y,
        '^' => x ^ y,
        else => comptime unreachable,
    };
}

fn inverted(c: *Context, a: []const Value) Error!Value {
    if (c.to.is(.wide)) {
        const v: u128 = @bitCast(boxed.wideOf(a[0].text));
        const mask: u128 = if (c.to.precision == Type.unsigned.precision) std.math.maxInt(u64) else std.math.maxInt(u128);
        return .{ .text = try c.arena.dupe(u8, &boxed.putWide(@bitCast(~v & mask))) };
    }
    const out = try c.arena.alloc(u8, a[0].text.len);
    for (out, a[0].text) |*to, x| to.* = x ^ 1;
    return .{ .text = out };
}

fn shifted(comptime left: bool) *const fn (*Context, []const Value) Error!Value {
    return struct {
        fn f(c: *Context, a: []const Value) Error!Value {
            const x = a[0].text;
            if (a[1].int < 0) return c.refuse("a shift cannot be negative");
            if (c.to.is(.wide)) {
                const v = boxed.wideOf(x);
                const n: u7 = std.math.cast(u7, a[1].int) orelse return .{ .text = try c.arena.dupe(u8, &boxed.putWide(0)) };
                const r = if (left) std.math.shlExact(i128, v, n) catch return c.refuse("a number is out of range") else v >> n;
                return if (boxed.fitsWide(r, c.to)) .{ .text = try c.arena.dupe(u8, &boxed.putWide(r)) } else c.refuse("a number is out of range");
            }
            const n: usize = @min(@as(u64, @intCast(a[1].int)), x.len);
            const out = try c.arena.alloc(u8, x.len);
            @memset(out, '0');
            if (left) @memcpy(out[0 .. x.len - n], x[n..]) else @memcpy(out[n..], x[0 .. x.len - n]);
            return .{ .text = out };
        }
    }.f;
}

/// Others for BIT. Their first value is one.
pub const of_bits = [_]Function{
    .{ .name = "bit_count", .takes = A, .gives = .int, .run = ones },
    .{ .name = "get_bit", .takes = AI, .gives = .int, .run = getBit },
    .{ .name = "set_bit", .takes = &.{ .any, .int, .int }, .gives = .any, .run = setBit },
    .{ .name = "bit_length", .takes = A, .gives = .int, .run = bitLength },
    .{ .name = "length", .takes = A, .gives = .int, .run = bitLength },
    .{ .name = "len", .takes = A, .gives = .int, .run = bitLength },
    .{ .name = "octet_length", .takes = A, .gives = .int, .run = byteLength },
    .{ .name = "bit_position", .takes = AA, .gives = .int, .run = bitPosition },
    .{ .name = "bitstring", .takes = AI, .gives = .any, .run = padded },
};

fn ones(c: *Context, a: []const Value) Error!Value {
    if (c.types[0].is(.wide)) return .{ .int = @popCount(@as(u128, @bitCast(boxed.wideOf(a[0].text)))) };
    return .{ .int = @intCast(std.mem.count(u8, a[0].text, "1")) };
}

fn bitLength(_: *Context, a: []const Value) Error!Value {
    return .{ .int = @intCast(a[0].text.len) };
}

fn byteLength(_: *Context, a: []const Value) Error!Value {
    return .{ .int = @intCast((a[0].text.len + 7) / 8) };
}

fn getBit(c: *Context, a: []const Value) Error!Value {
    if (a[1].int < 0 or a[1].int >= a[0].text.len) return c.refuse("there is no bit at this place");
    return .{ .int = a[0].text[@intCast(a[1].int)] & 1 };
}

fn setBit(c: *Context, a: []const Value) Error!Value {
    if (a[1].int < 0 or a[1].int >= a[0].text.len) return c.refuse("there is no bit at this place");
    if (a[2].int != 0 and a[2].int != 1) return c.refuse("a bit is 0 or 1");
    const out = try c.arena.dupe(u8, a[0].text);
    out[@intCast(a[1].int)] = '0' + @as(u8, @intCast(a[2].int));
    return .{ .text = out };
}

/// Counted from 1, or 0 if it is not there.
fn bitPosition(_: *Context, a: []const Value) Error!Value {
    return .{ .int = if (std.mem.indexOf(u8, a[1].text, a[0].text)) |i| @intCast(i + 1) else 0 };
}

fn padded(c: *Context, a: []const Value) Error!Value {
    const n = a[1].int;
    if (n < a[0].text.len) return c.refuse("the length is less than that of the bits");
    if (n > 1 << 30) return c.refuse("this length is not supported");
    const out = try c.arena.alloc(u8, @intCast(n));
    @memset(out, '0');
    @memcpy(out[out.len - a[0].text.len ..], a[0].text);
    return .{ .text = out };
}

/// The value of one member. NULL if the union has another one.
pub const union_member: Function = .{ .name = "union_extract", .takes = AI, .gives = .any, .run = unionMember };
/// The place in the list of names, as an ENUM of them has it.
pub const union_tag: Function = .{ .name = "union_tag", .takes = A, .gives = .any, .run = unionTag };
/// The type of the result has one member.
pub const union_value: Function = .{ .name = "union_value", .takes = A, .gives = .any, .nulls = true, .run = unionValue };

fn unionMember(c: *Context, a: []const Value) Error!Value {
    const i, const cell = try memberOf(c.arena, c.types[0], a[0].text) orelse return .null;
    if (i != a[1].int) return .null;
    return functions.valueOf(c.to, cell);
}

fn unionTag(c: *Context, a: []const Value) Error!Value {
    const i, _ = try memberOf(c.arena, c.types[0], a[0].text) orelse return .null;
    return .{ .text = try boxed.member(c.arena, c.to, i) };
}

fn unionValue(c: *Context, a: []const Value) Error!Value {
    return .{ .text = try putMember(c.arena, c.to, 0, functions.cellOf(a[0])) };
}

/// TIMESTAMP_NS and TIMETZ with an interval, and the parts that only they have.
pub const nanos_epoch: Function = .{ .name = "epoch_ns", .takes = A, .gives = .int, .run = nanosEpoch };
pub const nanos_make: Function = .{ .name = "make_timestamp_ns", .takes = &.{.int}, .gives = .any, .run = nanosMake };
pub const move = struct {
    pub const add: Function = .{ .name = "", .takes = &.{ .any, .interval }, .gives = .any, .run = moved(false) };
    pub const sub: Function = .{ .name = "", .takes = &.{ .any, .interval }, .gives = .any, .run = moved(true) };
};
/// In UTC.
pub const date_and_clock: Function = .{ .name = "", .takes = &.{ .date, .any }, .gives = .timestamp, .run = dateAndClock };
/// The offset of a TIMETZ in seconds.
pub const clock_offset: Function = .{ .name = "", .takes = A, .gives = .int, .run = clockOffset };

fn nanosEpoch(_: *Context, a: []const Value) Error!Value {
    return .{ .int = nanosOf(a[0].text) };
}

fn nanosMake(c: *Context, a: []const Value) Error!Value {
    return .{ .text = try c.arena.dupe(u8, &putNanos(a[0].int)) };
}

fn dateAndClock(c: *Context, a: []const Value) Error!Value {
    if (@abs(a[0].int) >= table.infinite_date) return c.refuse("an infinite date has no time");
    const micros, const offset = clockOf(a[1].text);
    return .{ .int = a[0].int * table.day_micros + micros - @as(i64, offset) * 1_000_000 };
}

fn clockOffset(_: *Context, a: []const Value) Error!Value {
    return .{ .int = clockOf(a[0].text)[1] };
}

fn moved(comptime back: bool) *const fn (*Context, []const Value) Error!Value {
    return struct {
        fn f(c: *Context, a: []const Value) Error!Value {
            const by = boxed.intervalOf(a[1].text);
            const sign: i64 = if (back) -1 else 1;
            if (c.to.is(.clock)) {
                const micros, const offset = clockOf(a[0].text);
                return .{ .text = try c.arena.dupe(u8, &putClock(@mod(micros + @rem(by.micros, table.day_micros) * sign, table.day_micros), offset)) };
            }
            const v = nanosOf(a[0].text);
            const rest = @mod(v, 1000);
            const micros = (try functions.addSpan(c, .{ .int = @divFloor(v, 1000) }, by, sign)).int;
            const moment = std.math.add(i64, nanosFrom(micros) orelse return c.refuse("a timestamp is out of range"), rest) catch return c.refuse("a timestamp is out of range");
            return .{ .text = try c.arena.dupe(u8, &putNanos(moment)) };
        }
    }.f;
}

const testing = std.testing;

fn expectText(arena: Allocator, t: Type, text: []const u8, expected: ?[]const u8) !void {
    const bytes = try boxed.parse(arena, text, t) orelse return testing.expect(expected == null);
    var out: Writer.Allocating = .init(arena);
    try boxed.print(arena, &out.writer, t, bytes);
    try testing.expectEqualStrings(expected orelse return error.Unexpected, out.written());
}

fn formOf(form: table.Form) Type {
    return .{ .kind = .varchar, .form = form };
}

test "values come back as they were written" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{ "0", "-1", "255", "256", "-123456789012345678901234567890123456789012345678901234567890" }) |x| try expectText(arena, formOf(.big), x, x);
    try expectText(arena, .unsigned_huge, "340282366920938463463374607431768211455", "340282366920938463463374607431768211455");
    try expectText(arena, .unsigned_huge, "340282366920938463463374607431768211456", null);
    try expectText(arena, .unsigned_huge, "-1", null);
    try expectText(arena, .unsigned, "18446744073709551615", "18446744073709551615");
    try expectText(arena, .unsigned, "18446744073709551616", null);
    try expectText(arena, .unsigned, "-1", null);
    try expectText(arena, formOf(.bits), "0101", "0101");
    try expectText(arena, formOf(.bits), "12", null);
    try expectText(arena, formOf(.json), "{\"a\": 1}", "{\"a\": 1}");
    try expectText(arena, formOf(.json), "{", null);
    try expectText(arena, formOf(.clock), "12:00:00.5-05:30", "12:00:00.5-05:30");
    try expectText(arena, formOf(.clock), "12:00:00+01:30:15", "12:00:00+01:30:15");
    try expectText(arena, formOf(.clock), "12:00:00+99", null);
    try expectText(arena, formOf(.nanos), "2024-01-01 00:00:01.123456789", "2024-01-01 00:00:01.123456789");
    try expectText(arena, formOf(.nanos), "1969-12-31 23:59:59.9", "1969-12-31 23:59:59.9");
}

test "bytes have the order of the values" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const lists = [_]struct { Type, []const []const u8 }{
        .{ formOf(.big), &.{ "-1000000", "-65536", "-256", "-255", "-1", "0", "1", "255", "256", "65536", "1000000000000000000000000000000000000000000" } },
        .{ formOf(.bits), &.{ "0", "00000000000", "0101", "1", "101", "11", "111111111" } },
        .{ formOf(.clock), &.{ "12:00:00+02", "12:00:00+01", "11:00:00+00", "12:00:00+00", "12:00:00-01" } },
        .{ formOf(.nanos), &.{ "1960-01-01", "1970-01-01", "1970-01-01 00:00:00.000000001", "2024-01-01" } },
    };
    for (lists) |list| for (list[1][0 .. list[1].len - 1], list[1][1..]) |x, y| {
        try testing.expect(std.mem.lessThan(u8, (try boxed.parse(arena, x, list[0])).?, (try boxed.parse(arena, y, list[0])).?));
    };
}

test "any bytes are read as some value" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const whole: Type = .{ .kind = .bigint };
    const text: Type = .{ .kind = .varchar };
    const choice: Type = .{ .kind = .varchar, .form = .choice, .parts = &.{ .names = &.{ "a", "b" }, .types = &.{ whole, text } } };
    const forms = [_]Type{ formOf(.big), .unsigned_huge, .unsigned, formOf(.clock), formOf(.nanos), choice };
    var random: std.Random.DefaultPrng = .init(3);
    const r = random.random();
    var buffer: [24]u8 = undefined;
    for (0..5000) |_| {
        _ = arena_state.reset(.retain_capacity);
        r.bytes(&buffer);
        for (&buffer) |*c| if (r.boolean()) {
            c.* = r.uintAtMost(u8, 2);
        };
        const bytes = buffer[0..r.uintAtMost(usize, buffer.len)];
        for (forms) |t| {
            var out: Writer.Allocating = .init(arena);
            try boxed.print(arena, &out.writer, t, bytes);
            for ([_]Type{ whole, .{ .kind = .double }, .{ .kind = .timestamp }, .{ .kind = .time }, .huge, formOf(.big) }) |to| _ = try boxed.cast(arena, t, to, .{ .bytes = bytes });
        }
    }
}
