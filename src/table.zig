//! Columns in memory, and CSV into columns.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Kind = enum { bigint, decimal, date, varchar, boolean, double };
pub const Type = struct {
    kind: Kind,
    /// Digits after the point. Only decimals have any.
    scale: u8 = 0,
    precision: u8 = 18,
};

/// Every type is stored as i64: decimals as scaled integers, dates as days since
/// 1970-01-01, and strings as positions in `dictionary`.
pub const Column = struct {
    name: []const u8,
    type: Type,
    values: std.ArrayList(i64) = .empty,
    dictionary: std.StringArrayHashMapUnmanaged(void) = .empty,

    fn deinit(c: *Column, gpa: Allocator) void {
        for (c.dictionary.keys()) |key| gpa.free(key);
        c.dictionary.deinit(gpa);
        c.values.deinit(gpa);
        gpa.free(c.name);
    }

    fn append(c: *Column, gpa: Allocator, field: []const u8) !void {
        const value: i64 = switch (c.type.kind) {
            .bigint => std.fmt.parseInt(i64, field, 10) catch return error.BadValue,
            .date => parseDate(field) orelse return error.BadValue,
            .decimal => value: {
                const d = parseDecimal(field) orelse return error.BadValue;
                if (d.scale > c.type.scale) return error.BadValue;
                const scaled = std.math.mul(i64, d.value, pow10(c.type.scale - d.scale)) catch return error.BadValue;
                if (@abs(scaled) >= @abs(pow10(c.type.precision))) return error.BadValue;
                break :value scaled;
            },
            .varchar => code: {
                if (field.len > 0 and field[0] == '"') return error.BadValue;
                if (c.dictionary.getIndex(field)) |code| break :code @intCast(code);
                const owned = try gpa.dupe(u8, field);
                errdefer gpa.free(owned);
                try c.dictionary.putNoClobber(gpa, owned, {});
                break :code @intCast(c.dictionary.count() - 1);
            },
            .boolean, .double => unreachable, // not types of a table
        };
        try c.values.append(gpa, value);
    }
};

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

    pub const BadRow = struct { line: usize = 0, column: []const u8 = "" };

    /// Appends all rows of `text`, or none of them when one is damaged.
    pub fn appendCsv(t: *Table, gpa: Allocator, text: []const u8, header: bool, delimiter: u8, bad: *BadRow) !void {
        errdefer for (t.columns) |*c| c.values.shrinkRetainingCapacity(t.rows);
        var lines = std.mem.splitScalar(u8, text, '\n');
        var line_number: usize = 0;
        var rows = t.rows;
        while (lines.next()) |raw| {
            line_number += 1;
            if (header and line_number == 1) continue;
            if (raw.len == 0 and lines.peek() == null) break;
            const line = if (std.mem.endsWith(u8, raw, "\r")) raw[0 .. raw.len - 1] else raw;
            var fields = std.mem.splitScalar(u8, line, delimiter);
            for (t.columns) |*c| {
                bad.* = .{ .line = line_number, .column = c.name };
                try c.append(gpa, fields.next() orelse return error.BadValue);
            }
            if (fields.next() != null) return error.BadValue;
            rows += 1;
        }
        t.rows = rows;
    }
};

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
