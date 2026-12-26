//! Columns in memory, and CSV into columns.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Kind = enum { bigint, decimal, date, varchar, boolean, double };
pub const Type = struct {
    kind: Kind,
    /// Digits after the point. Only decimals have any.
    scale: u8 = 0,
    precision: u8 = 18,
    /// How large an integer in a table may get. Expressions always compute with 64 bits.
    bits: u8 = 64,
};

/// Integers in the narrowest width that holds all of them.
pub const Values = union(enum) {
    w8: []i8,
    w16: []i16,
    w32: []i32,
    w64: []i64,

    pub const empty: Values = .{ .w8 = &.{} };

    /// Memory for `n` integers between `min` and `max`.
    pub fn alloc(gpa: Allocator, n: usize, min: i64, max: i64) Allocator.Error!Values {
        inline for (.{ .{ "w8", i8 }, .{ "w16", i16 }, .{ "w32", i32 } }) |w| {
            if (min >= std.math.minInt(w[1]) and max <= std.math.maxInt(w[1]))
                return @unionInit(Values, w[0], try gpa.alloc(w[1], n));
        }
        return .{ .w64 = try gpa.alloc(i64, n) };
    }

    pub fn free(v: Values, gpa: Allocator) void {
        switch (v) {
            inline else => |items| gpa.free(items),
        }
    }

    /// Copies all of `from` to position `at`. The values must fit.
    pub fn copyFrom(v: Values, at: usize, from: Values) void {
        switch (v) {
            inline else => |to| switch (from) {
                inline else => |items| for (to[at..][0..items.len], items) |*t, x| {
                    t.* = @intCast(x);
                },
            },
        }
    }
};

/// Every type is stored as integers: decimals scaled, dates as days since 1970-01-01, doubles by
/// their bits, and strings as positions in `dictionary`.
pub const Column = struct {
    name: []const u8,
    type: Type,
    not_null: bool = false,
    values: Values = .empty,
    /// One bit per row, 0 for NULL. Not there while no row is NULL. The value of a NULL lies
    /// between `min` and `max`, and means nothing.
    valid: ?[]u64 = null,
    /// No value lies outside. Meaningless while the table has no rows.
    min: i64 = 0,
    max: i64 = 0,
    dictionary: Dictionary = .empty,
    /// What the values of a string column stand for, in results of queries.
    strings: ?*const Strings = null,

    fn deinit(c: *Column, gpa: Allocator) void {
        if (c.valid) |bits| gpa.free(bits);
        freeDictionary(&c.dictionary, gpa);
        c.values.free(gpa);
        gpa.free(c.name);
    }
};

/// Different strings, whose positions stand for them.
pub const Strings = struct {
    items: []const []const u8,
    lookup: ?*const Dictionary = null,

    pub fn find(s: *const Strings, text: []const u8) ?usize {
        if (s.lookup) |d| return d.getIndex(text);
        for (s.items, 0..) |item, i| if (std.mem.eql(u8, item, text)) return i;
        return null;
    }
};

/// The keys own their text.
pub const Dictionary = std.StringArrayHashMapUnmanaged(void);

pub fn freeDictionary(d: *Dictionary, gpa: Allocator) void {
    for (d.keys()) |key| gpa.free(key);
    d.deinit(gpa);
}

pub fn intern(d: *Dictionary, gpa: Allocator, text: []const u8) Allocator.Error!i64 {
    if (d.getIndex(text)) |code| return @intCast(code);
    const owned = try gpa.dupe(u8, text);
    errdefer gpa.free(owned);
    try d.putNoClobber(gpa, owned, {});
    return @intCast(d.count() - 1);
}

pub const Table = struct {
    name: []const u8,
    columns: []Column,
    rows: usize = 0,

    pub fn deinit(t: *Table, gpa: Allocator) void {
        for (t.columns) |*c| c.deinit(gpa);
        gpa.free(t.columns);
        gpa.free(t.name);
    }

    pub fn find(t: *const Table, name: []const u8) ?usize {
        for (t.columns, 0..) |c, i| if (std.ascii.eqlIgnoreCase(c.name, name)) return i;
        return null;
    }
};

/// Runs `work` on every item, each on a thread of its own as far as threads can be had.
pub fn parallel(comptime T: type, items: []T, comptime work: fn (*T) void) void {
    var threads: [256]?std.Thread = @splat(null);
    const extra = @min(items.len, threads.len + 1) -| 1;
    for (threads[0..extra], items[items.len - extra ..]) |*thread, *item|
        thread.* = std.Thread.spawn(.{}, work, .{item}) catch null;
    for (items[0 .. items.len - extra]) |*item| work(item);
    for (threads[0..extra], items[items.len - extra ..]) |thread, *item| {
        if (thread) |t| t.join() else work(item);
    }
}

pub fn bitWords(n: usize) usize {
    return (n + 63) / 64;
}

pub fn getBit(bits: []const u64, i: usize) bool {
    return bits[i / 64] >> @intCast(i % 64) & 1 != 0;
}

pub fn clearBit(bits: []u64, i: usize) void {
    bits[i / 64] &= ~(@as(u64, 1) << @intCast(i % 64));
}

pub fn pow10(n: u8) i64 {
    var result: i64 = 1;
    for (0..n) |_| result *= 10;
    return result;
}

pub fn parseDecimal(text: []const u8) ?struct { value: i64, scale: u8 } {
    const negative = text.len > 0 and text[0] == '-';
    const digits = if (negative) text[1..] else text;
    var value: i64 = 0;
    var scale: u8 = 0;
    var point = false;
    var count: usize = 0;
    for (digits) |c| {
        if (c == '.' and !point) {
            point = true;
            continue;
        }
        if (!std.ascii.isDigit(c)) return null;
        value = std.math.mul(i64, value, 10) catch return null;
        value = std.math.add(i64, value, c - '0') catch return null;
        count += 1;
        if (point) scale += 1;
    }
    if (count == 0 or scale > 18) return null;
    return .{ .value = if (negative) -value else value, .scale = scale };
}

/// Days since 1970-01-01 of a date written as YYYY-MM-DD.
pub fn parseDate(text: []const u8) ?i64 {
    if (text.len != 10 or text[4] != '-' or text[7] != '-') return null;
    for (text, 0..) |c, i| if (i != 4 and i != 7 and !std.ascii.isDigit(c)) return null;
    const y = std.fmt.parseInt(i64, text[0..4], 10) catch return null;
    const m = std.fmt.parseInt(i64, text[5..7], 10) catch return null;
    const d = std.fmt.parseInt(i64, text[8..10], 10) catch return null;
    if (y < 1 or m < 1 or m > 12 or d < 1) return null;
    const leap = @mod(y, 4) == 0 and (@mod(y, 100) != 0 or @mod(y, 400) == 0);
    const lengths = [_]i64{ 31, if (leap) 29 else 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };
    if (d > lengths[@intCast(m - 1)]) return null;
    // Counts years from March, so that the leap day is the last day of a year.
    const year = if (m <= 2) y - 1 else y;
    const era = @divFloor(year, 400);
    const year_of_era = year - era * 400;
    const day_of_year = @divFloor(153 * @mod(m + 9, 12) + 2, 5) + d - 1;
    return era * 146097 + year_of_era * 365 + @divFloor(year_of_era, 4) - @divFloor(year_of_era, 100) + day_of_year - 719468;
}

pub const Date = struct { year: i64, month: u8, day: u8 };

pub fn dateFromDays(days: i64) Date {
    const z = days + 719468;
    const era = @divFloor(z, 146097);
    const doe = z - era * 146097;
    const yoe = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36524) - @divFloor(doe, 146096), 365);
    const doy = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100));
    const mp = @divFloor(5 * doy + 2, 153);
    const month = if (mp < 10) mp + 3 else mp - 9;
    return .{
        .year = yoe + era * 400 + @intFromBool(month <= 2),
        .month = @intCast(month),
        .day = @intCast(doy - @divFloor(153 * mp + 2, 5) + 1),
    };
}

test "dates survive the round trip" {
    try std.testing.expectEqual(0, parseDate("1970-01-01").?);
    try std.testing.expectEqual(10471, parseDate("1998-09-02").?);
    try std.testing.expectEqual(null, parseDate("1999-02-29"));
    try std.testing.expectEqual(null, parseDate("1999-13-01"));
    var day = parseDate("1896-01-01").?;
    while (day < 60000) : (day += 1) {
        const d = dateFromDays(day);
        var buffer: [16]u8 = undefined;
        const text = try std.fmt.bufPrint(&buffer, "{d:0>4}-{d:0>2}-{d:0>2}", .{ @as(u64, @intCast(d.year)), d.month, d.day });
        try std.testing.expectEqual(day, parseDate(text).?);
    }
}

test "decimals" {
    try std.testing.expectEqual(-1234, parseDecimal("-12.34").?.value);
    try std.testing.expectEqual(2, parseDecimal("-12.34").?.scale);
    for ([_][]const u8{ "", "-", ".", "1.2.3", "1e5", "99999999999999999999" }) |text|
        try std.testing.expect(parseDecimal(text) == null);
}
