//! Values as text, and results as CSV files.
const std = @import("std");
const Pool = @import("pool.zig").Pool;
const run = @import("run.zig");
const table = @import("table.zig");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

pub const Style = struct {
    delimiter: u8 = ',',
    header: bool = true,
    null_text: []const u8 = "NULL",
    /// 2.0 instead of 2.
    point: bool = false,
    /// Text with this character gets quotes too.
    comment: u8 = '"',

    /// What DuckDB writes into files.
    pub const file: Style = .{ .null_text = "", .point = true, .comment = '#' };
};

pub fn writeCell(w: *Writer, c: *const table.Column, row: usize, style: Style) Writer.Error!void {
    switch (run.cellOf(c, row)) {
        .null => try w.writeAll(style.null_text),
        .double => |v| if (style.point) try writeDouble(w, v) else try w.print("{d}", .{v}),
        .integer => |v| if (c.type.kind == .varchar)
            try writeText(w, c.strings.?.items[@intCast(v)], style)
        else
            try writeInteger(w, c.type, @intCast(v)),
    }
}

/// Writes a whole number, and returns how many bytes it took.
pub fn printInteger(to: []u8, v: i64) usize {
    const pairs = comptime pairs: {
        var text: [200]u8 = undefined;
        for (0..100) |i| {
            text[i * 2] = '0' + i / 10;
            text[i * 2 + 1] = '0' + i % 10;
        }
        break :pairs text;
    };
    to[0] = '-';
    const sign: usize = @intFromBool(v < 0);
    var rest: u64 = @abs(v);
    // The number of digits, at first maybe one too few.
    const bits: usize = 64 - @as(usize, @clz(rest | 1));
    var digits = bits * 1233 >> 12;
    digits += @intFromBool(rest >= powers[digits]);
    digits = @max(digits, 1);
    const end = sign + digits;
    var at = end;
    while (at >= sign + 2) {
        at -= 2;
        to[at..][0..2].* = pairs[@intCast(rest % 100 * 2)..][0..2].*;
        rest /= 100;
    }
    if (at > sign) to[sign] = '0' + @as(u8, @intCast(rest));
    return end;
}

const powers = powers: {
    var list: [20]u64 = undefined;
    for (&list, 0..) |*p, i| p.* = std.math.pow(u64, 10, i);
    break :powers list;
};

test printInteger {
    var buffer: [24]u8 = undefined;
    var expected: [24]u8 = undefined;
    for ([_]i64{ 0, 1, 9, 10, 11, 99, 100, 1023, 1024, 9999, 10000, 123456789, 999999999999999999, 1000000000000000000, std.math.maxInt(i64) }) |x| for ([_]i64{ x, -x, x -| 1 }) |v|
        try std.testing.expectEqualStrings(try std.fmt.bufPrint(&expected, "{d}", .{v}), buffer[0..printInteger(&buffer, v)]);
    try std.testing.expectEqualStrings("-9223372036854775808", buffer[0..printInteger(&buffer, std.math.minInt(i64))]);
}

/// A value that is stored as an integer, but not a string.
pub fn writeInteger(w: *Writer, t: table.Type, v: i64) Writer.Error!void {
    switch (t.kind) {
        .varchar, .double => unreachable, // their integers do not say enough
        .boolean => try w.writeAll(if (v != 0) "true" else "false"),
        .date => try writeDate(w, v),
        .timestamp => {
            const day = @divFloor(v, table.day_micros);
            const micros: u64 = @intCast(v - day * table.day_micros);
            try writeDate(w, day);
            const second = micros / 1_000_000;
            try w.print(" {d:0>2}:{d:0>2}:{d:0>2}", .{ second / 3600, second / 60 % 60, second % 60 });
            var fraction = micros % 1_000_000;
            if (fraction == 0) return;
            var width: usize = 6;
            while (fraction % 10 == 0) : (width -= 1) fraction /= 10;
            try w.writeByte('.');
            try w.printInt(fraction, 10, .lower, .{ .width = width, .fill = '0' });
        },
        .bigint, .decimal => {
            if (t.scale == 0) {
                var buffer: [24]u8 = undefined;
                return w.writeAll(buffer[0..printInteger(&buffer, v)]);
            }
            const unit: u64 = @intCast(table.pow10(t.scale));
            if (v < 0) try w.writeByte('-');
            try w.printInt(@abs(v) / unit, 10, .lower, .{});
            try w.writeByte('.');
            try w.printInt(@abs(v) % unit, 10, .lower, .{ .width = t.scale, .fill = '0' });
        },
    }
}

fn writeDate(w: *Writer, days: i64) Writer.Error!void {
    const d = table.dateFromDays(days);
    if (d.year < 0) try w.writeByte('-');
    try w.print("{d:0>4}-{d:0>2}-{d:0>2}", .{ @abs(d.year), d.month, d.day });
}

/// Text for a date or timestamp by a pattern: %Y %y %m %d %H %M %S %f %j %a %A %b %B %%.
/// Null if the pattern has something else.
pub fn formatTime(w: *Writer, pattern: []const u8, micros: i64) Writer.Error!?void {
    const day = @divFloor(micros, table.day_micros);
    const second: u64 = @intCast(@divFloor(micros - day * table.day_micros, 1_000_000));
    const d = table.dateFromDays(day);
    var i: usize = 0;
    while (i < pattern.len) : (i += 1) {
        if (pattern[i] != '%') {
            try w.writeByte(pattern[i]);
            continue;
        }
        i += 1;
        // Without zeros in front.
        const short = i < pattern.len and pattern[i] == '-';
        if (short) i += 1;
        if (i == pattern.len) return null;
        if (short) {
            const v: u64 = switch (pattern[i]) {
                'd' => d.day,
                'm' => d.month,
                'H' => second / 3600,
                'I' => (second / 3600 + 11) % 12 + 1,
                'M' => second / 60 % 60,
                'S' => second % 60,
                'j' => @intCast(table.changeTime(.doy, .day, 0, true, day)),
                'y' => @intCast(@mod(d.year, 100)),
                else => return null,
            };
            try w.print("{d}", .{v});
            continue;
        }
        const weekday = weekdays[@intCast(@mod(day + 4, 7))];
        const month = months[d.month - 1];
        switch (pattern[i]) {
            'Y' => try w.print("{d:0>4}", .{@abs(d.year)}),
            'y' => try w.print("{d:0>2}", .{@as(u64, @intCast(@mod(d.year, 100)))}),
            'm' => try w.print("{d:0>2}", .{d.month}),
            'd' => try w.print("{d:0>2}", .{d.day}),
            'H' => try w.print("{d:0>2}", .{second / 3600}),
            'I' => try w.print("{d:0>2}", .{(second / 3600 + 11) % 12 + 1}),
            'p' => try w.writeAll(if (second < 12 * 3600) "AM" else "PM"),
            'u' => try w.print("{d}", .{@as(u64, @intCast(@mod(day + 3, 7) + 1))}),
            'w' => try w.print("{d}", .{@as(u64, @intCast(@mod(day + 4, 7)))}),
            'g' => try w.print("{d:0>3}", .{@as(u64, @intCast(@divFloor(@mod(micros, 1_000_000), 1000)))}),
            'n' => try w.print("{d:0>9}", .{@as(u64, @intCast(@mod(micros, 1_000_000))) * 1000}),
            'M' => try w.print("{d:0>2}", .{second / 60 % 60}),
            'S' => try w.print("{d:0>2}", .{second % 60}),
            'f' => try w.print("{d:0>6}", .{@as(u64, @intCast(@mod(micros, 1_000_000)))}),
            'j' => try w.print("{d:0>3}", .{@as(u64, @intCast(table.changeTime(.doy, .day, 0, true, day)))}),
            'a' => try w.writeAll(weekday[0..3]),
            'A' => try w.writeAll(weekday),
            'b' => try w.writeAll(month[0..3]),
            'B' => try w.writeAll(month),
            '%' => try w.writeByte('%'),
            else => return null,
        }
    }
    return {};
}

pub const weekdays = [_][]const u8{ "Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday" };
pub const months = [_][]const u8{ "January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December" };

/// The shortest text that gives the same number, written like in DuckDB: 2.0, 0.001, 1e+16.
pub fn writeDouble(w: *Writer, v: f64) Writer.Error!void {
    if (std.math.isNan(v)) return w.writeAll("nan");
    if (std.math.isInf(v)) return w.writeAll(if (v < 0) "-inf" else "inf");
    if (v == 0) return w.writeAll(if (std.math.signbit(v)) "-0.0" else "0.0");
    var buffer: [64]u8 = undefined;
    const text = std.fmt.bufPrint(&buffer, "{e}", .{@abs(v)}) catch unreachable;
    const e = std.mem.indexOfScalar(u8, text, 'e').?;
    const exponent = std.fmt.parseInt(i32, text[e + 1 ..], 10) catch unreachable;
    var digits: [32]u8 = undefined;
    var n: usize = 0;
    for (text[0..e]) |c| if (c != '.') {
        digits[n] = c;
        n += 1;
    };
    if (v < 0) try w.writeByte('-');
    if (exponent < -4 or exponent >= 16) {
        try w.writeByte(digits[0]);
        if (n > 1 and !(n == 2 and digits[1] == '0')) {
            try w.writeByte('.');
            try w.writeAll(digits[1..n]);
        }
        return w.print("e{c}{d:0>2}", .{ @as(u8, if (exponent < 0) '-' else '+'), @abs(exponent) });
    }
    if (exponent < 0) {
        try w.writeAll("0.");
        try w.splatByteAll('0', @intCast(-exponent - 1));
        return w.writeAll(digits[0..n]);
    }
    const whole: usize = @intCast(exponent + 1);
    if (n <= whole) {
        try w.writeAll(digits[0..n]);
        try w.splatByteAll('0', whole - n);
        return w.writeAll(".0");
    }
    try w.writeAll(digits[0..whole]);
    try w.writeByte('.');
    try w.writeAll(digits[whole..n]);
}

fn writeText(w: *Writer, text: []const u8, style: Style) Writer.Error!void {
    var found: u8 = 0; // no way out of the loop, so that it can run on many characters at once
    for (text) |c| found |= @intFromBool(c == style.delimiter) | @intFromBool(c == '"') | @intFromBool(c == '\r') | @intFromBool(c == '\n') | @intFromBool(c == style.comment);
    const special = found != 0 or (style.null_text.len == 0 and text.len == 0);
    if (!special) return w.writeAll(text);
    try w.writeByte('"');
    for (text) |c| {
        if (c == '"') try w.writeByte('"');
        try w.writeByte(c);
    }
    try w.writeByte('"');
}

fn writeHeader(w: *Writer, t: *const table.Table, style: Style) Writer.Error!void {
    for (t.columns, 0..) |c, i| {
        if (i > 0) try w.writeByte(style.delimiter);
        try writeText(w, c.name, style);
    }
    try w.writeByte('\n');
}

fn writeRows(w: *Writer, t: *const table.Table, from: usize, to: usize, style: Style) Writer.Error!void {
    for (from..to) |row| {
        for (t.columns, 0..) |*c, i| {
            if (i > 0) try w.writeByte(style.delimiter);
            try writeCell(w, c, row, style);
        }
        try w.writeByte('\n');
    }
}

pub fn csv(w: *Writer, t: *const table.Table, style: Style) Writer.Error!void {
    if (style.header) try writeHeader(w, t, style);
    try writeRows(w, t, 0, t.rows, style);
}

/// Writes a CSV file on all threads. The file appears once it is complete.
pub fn csvFile(gpa: Allocator, io: std.Io, pool: *Pool, t: *const table.Table, path: []const u8, style: Style) !void {
    const Part = struct {
        t: *const table.Table,
        style: Style,
        from: usize = 0,
        to: usize = 0,
        out: std.Io.Writer.Allocating,
        failed: bool = false,

        fn work(p: *@This()) void {
            p.out.clearRetainingCapacity();
            writeRows(&p.out.writer, p.t, p.from, p.to, p.style) catch {
                p.failed = true;
            };
        }
    };
    var file = try std.Io.Dir.cwd().createFileAtomic(io, path, .{ .replace = true });
    defer file.deinit(io);
    var offset: u64 = 0;
    if (style.header) {
        var header: std.Io.Writer.Allocating = .init(gpa);
        defer header.deinit();
        writeHeader(&header.writer, t, style) catch return error.OutOfMemory;
        try file.file.writePositionalAll(io, header.written(), 0);
        offset = header.written().len;
    }
    const part_rows = 8192;
    const parts = try gpa.alloc(Part, @min(pool.size() * 4, t.rows / part_rows + 1));
    for (parts) |*p| p.* = .{ .t = t, .style = style, .out = .init(gpa) };
    defer {
        for (parts) |*p| p.out.deinit();
        gpa.free(parts);
    }
    var row: usize = 0;
    while (row < t.rows) {
        var used: usize = 0;
        while (used < parts.len and row < t.rows) : (used += 1) {
            parts[used].from = row;
            row = @min(row + part_rows, t.rows);
            parts[used].to = row;
        }
        pool.parallel(Part, parts[0..used], Part.work);
        for (parts[0..used]) |*p| {
            if (p.failed) return error.OutOfMemory;
            try file.file.writePositionalAll(io, p.out.written(), offset);
            offset += p.out.written().len;
        }
    }
    try file.replace(io);
}

test writeDouble {
    for ([_]struct { f64, []const u8 }{
        .{ 2, "2.0" },                   .{ -1.25, "-1.25" }, .{ 0.001, "0.001" },      .{ 0.00001, "1e-05" },         .{ 1e10, "10000000000.0" },
        .{ 1e15, "1000000000000000.0" }, .{ 1e16, "1e+16" },  .{ 1.5e300, "1.5e+300" }, .{ 123456.789, "123456.789" }, .{ 0, "0.0" },
    }) |case| {
        var buffer: [64]u8 = undefined;
        var w: Writer = .fixed(&buffer);
        try writeDouble(&w, case[0]);
        try std.testing.expectEqualStrings(case[1], w.buffered());
    }
}
