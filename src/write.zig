//! Values as text, and results as CSV files.
const std = @import("std");
const Pool = @import("pool.zig").Pool;
const run = @import("run.zig");
const boxed = @import("boxed.zig");
const zones = @import("zone.zig");
const table = @import("table.zig");
const Write = @import("sql.zig").Write;
const parquet = @import("parquet_write.zig");
const arrow = @import("arrow.zig");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

pub const Style = struct {
    delimiter: u8 = ',',
    /// A line break if there are no quotes.
    quote: u8 = '"',
    /// In front of quotes, and of itself, inside of quotes.
    escape: u8 = '"',
    /// Whether text gets quotes in any case, for each column. None if there is no such column.
    forced: []const bool = &.{},
    always: bool = false,
    header: bool = true,
    null_text: []const u8 = "NULL",
    /// 2.0 instead of 2.
    point: bool = false,
    /// Text with this character gets quotes too.
    comment: u8 = '"',
    kind: Kind = .csv,
    /// Whether the text that stands for NULL gets quotes where it is just text.
    quote_null: bool = false,
    /// Whether empty text gets quotes, because NULL looks the same.
    quote_empty: bool = false,

    pub const Kind = enum { csv, json, json_array };

    /// What DuckDB writes into files.
    pub const file: Style = .{ .null_text = "", .point = true, .comment = '#', .quote_empty = true };
};

pub fn writeCell(w: *Writer, c: *const table.Column, row: usize, style: Style) Writer.Error!void {
    switch (run.cellOf(c, row)) {
        .null => try w.writeAll(style.null_text),
        .double => |v| if (style.point) try writeFloating(w, c.type, v) else if (c.type.bits == 32) try w.print("{d}", .{@as(f32, @floatCast(v))}) else try w.print("{d}", .{v}),
        .integer => |v| if (c.type.isBoxed())
            try writeBoxed(w, c, @intCast(v), style)
        else if (c.type.kind == .varchar)
            try writeText(w, c.strings.?.items[@intCast(v)], style)
        else
            try writeInteger(w, c.type, @intCast(v)),
    }
}

fn writeBoxed(w: *Writer, c: *const table.Column, code: usize, style: Style) Writer.Error!void {
    var memory = std.heap.stackFallback(1024, std.heap.page_allocator);
    var arena: std.heap.ArenaAllocator = .init(memory.get());
    defer arena.deinit();
    var out: Writer.Allocating = .init(arena.allocator());
    boxed.print(arena.allocator(), &out.writer, c.type, c.strings.?.items[code]) catch return error.WriteFailed;
    try writeText(w, out.written(), style);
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
            if (@abs(v) >= table.infinite_time) return w.writeAll(if (v < 0) "-infinity" else "infinity");
            const local = if (t.isZoned()) zones.of(t).toLocal(v) else v;
            const day = @divFloor(local, table.day_micros);
            try writeDate(w, day);
            try w.writeByte(' ');
            try writeClock(w, @intCast(local - day * table.day_micros));
            if (t.isZoned()) try zones.of(t).writeOffset(w, v);
        },
        .time => try writeClock(w, @abs(v)),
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

/// Microseconds as 01:02:03.5.
pub fn writeClock(w: *Writer, micros: u64) Writer.Error!void {
    const second = micros / 1_000_000;
    try w.print("{d:0>2}:{d:0>2}:{d:0>2}", .{ second / 3600, second / 60 % 60, second % 60 });
    var fraction = micros % 1_000_000;
    if (fraction == 0) return;
    var width: usize = 6;
    while (fraction % 10 == 0) : (width -= 1) fraction /= 10;
    try w.writeByte('.');
    try w.printInt(fraction, 10, .lower, .{ .width = width, .fill = '0' });
}

fn writeDate(w: *Writer, days: i64) Writer.Error!void {
    if (@abs(days) >= table.infinite_date) return w.writeAll(if (days < 0) "-infinity" else "infinity");
    const d = table.dateFromDays(days);
    if (d.year < 0) try w.writeByte('-');
    try w.print("{d:0>4}-{d:0>2}-{d:0>2}", .{ @abs(d.year), d.month, d.day });
}

/// Text for a date or timestamp by a pattern. Null if the pattern has something that is not known.
/// With a zone, the time is one in UTC.
pub fn formatTime(w: *Writer, pattern: []const u8, given: i64, zone: ?*const zones.Zone) Writer.Error!?void {
    if (@abs(given) >= table.infinite_time) return try w.writeAll(if (given < 0) "-infinity" else "infinity");
    const micros = if (zone) |z| z.toLocal(given) else given;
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
            // The weeks of the year before its first Sunday, or Monday, have the number 0.
            'U', 'W' => |first| {
                const of_year = table.changeTime(.doy, .day, 0, true, day) - 1;
                const since = @mod(day + @as(i64, if (first == 'U') 4 else 3), 7);
                try w.print("{d:0>2}", .{@as(u64, @intCast(@divFloor(of_year + 7 - since, 7)))});
            },
            'V' => try w.print("{d:0>2}", .{@as(u64, @intCast(table.changeTime(.part, .week, 0, true, day)))}),
            'G' => {
                const thursday = day - @mod(day + 3, 7) + 3;
                try w.print("{d:0>4}", .{@abs(table.dateFromDays(thursday).year)});
            },
            'h' => try w.writeAll(month[0..3]),
            'x' => try writeDate(w, day),
            'X', 'c' => |x| {
                if (x == 'c') {
                    try writeDate(w, day);
                    try w.writeByte(' ');
                }
                try writeClock(w, second * 1_000_000);
            },
            'z' => if (zone) |z| try z.writeOffset(w, given) else try w.writeAll("+00"),
            'Z' => if (zone) |z| try w.writeAll(z.name),
            else => return null,
        }
    }
    return {};
}

pub const weekdays = [_][]const u8{ "Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday" };
pub const months = [_][]const u8{ "January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December" };

/// The shortest text that gives the same number, written like in DuckDB: 2.0, 0.001, 1e+16.
pub fn writeDouble(w: *Writer, v: f64) Writer.Error!void {
    return writeShortest(w, v);
}

/// A DOUBLE, or a FLOAT with the digits that it needs.
pub fn writeFloating(w: *Writer, t: table.Type, v: f64) Writer.Error!void {
    return if (t.bits == 32) writeShortest(w, @as(f32, @floatCast(v))) else writeShortest(w, v);
}

fn writeShortest(w: *Writer, v: anytype) Writer.Error!void {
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
    for (text) |c| found |= @intFromBool(c == style.delimiter) | @intFromBool(c == style.quote) | @intFromBool(c == '\r') | @intFromBool(c == '\n') | @intFromBool(c == style.comment);
    const special = found != 0 or style.always or (if (text.len == 0) style.quote_empty else style.null_text.len > 0 and std.mem.eql(u8, text, style.null_text) and style.quote_null);
    if (!special or style.quote == '\n') return w.writeAll(text);
    try w.writeByte(style.quote);
    for (text) |c| {
        if (c == style.quote or c == style.escape) try w.writeByte(style.escape);
        try w.writeByte(c);
    }
    try w.writeByte(style.quote);
}

fn writeHeader(w: *Writer, t: *const table.Table, style: Style) Writer.Error!void {
    for (t.columns, 0..) |c, i| {
        if (i > 0) try w.writeByte(style.delimiter);
        var own = style;
        own.always = style.forced.len > 0 and style.forced[i];
        try writeText(w, c.name, own);
    }
    try w.writeByte('\n');
}

fn writeRows(w: *Writer, t: *const table.Table, from: usize, to: usize, style: Style) Writer.Error!void {
    if (style.kind != .csv) {
        for (from..to) |row| {
            if (style.kind == .json_array) try w.writeAll(if (row > 0) ",\n\t" else "\t");
            try writeObject(w, t, row);
            if (style.kind == .json) try w.writeByte('\n');
        }
        return;
    }
    for (from..to) |row| {
        for (t.columns, 0..) |*c, i| {
            if (i > 0) try w.writeByte(style.delimiter);
            if (style.forced.len > 0 and style.forced[i] and (c.valid == null or table.getBit(c.valid.?, row))) {
                var own = style;
                own.always = true;
                // Only text has quotes of its own.
                const bare = c.type.kind != .varchar and style.quote != '\n';
                if (bare) try w.writeByte(style.quote);
                try writeCell(w, c, row, own);
                if (bare) try w.writeByte(style.quote);
                continue;
            }
            try writeCell(w, c, row, style);
        }
        try w.writeByte('\n');
    }
}

fn writeObject(w: *Writer, t: *const table.Table, row: usize) Writer.Error!void {
    try w.writeByte('{');
    for (t.columns, 0..) |*c, i| {
        if (i > 0) try w.writeByte(',');
        try writeJsonText(w, c.name);
        try w.writeByte(':');
        try writeJson(w, c, row);
    }
    try w.writeByte('}');
}

/// A value as JSON has it.
fn writeJson(w: *Writer, c: *const table.Column, row: usize) Writer.Error!void {
    switch (run.cellOf(c, row)) {
        .null => try w.writeAll("null"),
        // Not in the standard, but many programs read these.
        .double => |v| try writeJsonNumber(w, c.type, @bitCast(v)),
        .integer => |v| {
            if (!c.type.isBoxed()) return if (c.type.kind == .varchar) writeJsonText(w, c.strings.?.items[@intCast(v)]) else writeJsonNumber(w, c.type, @intCast(v));
            var memory = std.heap.stackFallback(1024, std.heap.page_allocator);
            var arena: std.heap.ArenaAllocator = .init(memory.get());
            defer arena.deinit();
            boxed.printJson(arena.allocator(), w, c.type, .{ .bytes = c.strings.?.items[@intCast(v)] }) catch return error.WriteFailed;
        },
    }
}

/// A value that has no text.
pub fn writeJsonNumber(w: *Writer, t: table.Type, v: i64) Writer.Error!void {
    switch (t.kind) {
        .double => {
            const x: f64 = @bitCast(v);
            if (std.math.isNan(x)) try w.writeAll("NaN") else if (std.math.isInf(x)) try w.writeAll(if (x < 0) "-Infinity" else "Infinity") else try writeFloating(w, t, x);
        },
        .date, .timestamp, .time => {
            try w.writeByte('"');
            try writeInteger(w, t, v);
            try w.writeByte('"');
        },
        .decimal => {
            var buffer: [32]u8 = undefined;
            var fixed: Writer = .fixed(&buffer);
            writeInteger(&fixed, t, v) catch unreachable;
            var text = fixed.buffered();
            if (t.scale > 0) while (text[text.len - 1] == '0' and text[text.len - 2] != '.') {
                text.len -= 1;
            };
            try w.writeAll(text);
        },
        else => try writeInteger(w, t, v),
    }
}

pub fn writeJsonText(w: *Writer, text: []const u8) Writer.Error!void {
    try w.writeByte('"');
    for (text) |c| switch (c) {
        '"' => try w.writeAll("\\\""),
        '\\' => try w.writeAll("\\\\"),
        '\n' => try w.writeAll("\\n"),
        '\r' => try w.writeAll("\\r"),
        '\t' => try w.writeAll("\\t"),
        8 => try w.writeAll("\\b"),
        12 => try w.writeAll("\\f"),
        else => if (c < 32) try w.print("\\u{x:0>4}", .{c}) else try w.writeByte(c),
    };
    try w.writeByte('"');
}

/// The text of a value, without quotes. NULL is nothing.
pub fn writePlain(w: *Writer, c: *const table.Column, row: usize) Writer.Error!void {
    switch (run.cellOf(c, row)) {
        .integer => |v| if (c.type.isText()) return w.writeAll(c.strings.?.items[@intCast(v)]),
        else => {},
    }
    return writeCell(w, c, row, .{ .null_text = "", .point = true });
}

/// All rows as one JSON array, a row on each line.
pub fn json(w: *Writer, t: *const table.Table) Writer.Error!void {
    try w.writeByte('[');
    for (0..t.rows) |row| {
        if (row > 0) try w.writeAll(",\n");
        try writeObject(w, t, row);
    }
    try w.writeAll("]\n");
}

pub fn markdown(w: *Writer, t: *const table.Table) Writer.Error!void {
    for (t.columns) |c| {
        try w.writeAll("| ");
        try writeInTable(w, c.name);
        try w.writeByte(' ');
    }
    try w.writeAll("|\n");
    for (t.columns) |_| try w.writeAll("|---");
    try w.writeAll("|\n");
    for (0..t.rows) |row| {
        for (t.columns) |*c| {
            try w.writeAll("| ");
            if (c.type.kind == .varchar and (c.valid == null or table.getBit(c.valid.?, row))) {
                try writeInTable(w, c.strings.?.items[@intCast(run.cellOf(c, row).integer)]);
            } else try writeCell(w, c, row, .{});
            try w.writeByte(' ');
        }
        try w.writeAll("|\n");
    }
}

fn writeInTable(w: *Writer, text: []const u8) Writer.Error!void {
    for (text) |c| switch (c) {
        '|' => try w.writeAll("\\|"),
        '\n' => try w.writeAll("<br>"),
        '\r' => {},
        else => try w.writeByte(c),
    };
}

/// Columns below each other, for people. Only the first rows.
pub fn aligned(gpa: Allocator, w: *Writer, t: *const table.Table, most: usize) (Allocator.Error || Writer.Error)!void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const rows = @min(t.rows, most);
    const widest = 60;
    const widths = try arena.alloc(usize, t.columns.len);
    const cells = try arena.alloc([]const u8, t.columns.len * (rows + 1));
    for (t.columns, widths, 0..) |*c, *width, i| {
        width.* = 0;
        for (0..rows + 1) |row| {
            var text: Writer.Allocating = .init(arena);
            if (row == 0) try text.writer.writeAll(c.name) else if (c.valid != null and !table.getBit(c.valid.?, row - 1)) try text.writer.writeAll("NULL") else try writePlain(&text.writer, c, row - 1);
            for (text.written()) |*x| if (x.* < 32) {
                x.* = ' ';
            };
            var cell: []const u8 = text.written();
            if (letters(cell) > widest) cell = try std.fmt.allocPrint(arena, "{s}...", .{firstLetters(cell, widest - 3)});
            cells[row * t.columns.len + i] = cell;
            width.* = @max(width.*, letters(cell));
        }
    }
    for (0..rows + 1) |row| {
        for (t.columns, widths, 0..) |c, width, i| {
            const cell = cells[row * t.columns.len + i];
            const right = c.type.kind == .bigint or c.type.kind == .decimal or c.type.kind == .double;
            if (i > 0) try w.writeAll("  ");
            if (right) try w.splatByteAll(' ', width - letters(cell));
            try w.writeAll(cell);
            if (!right and i + 1 < t.columns.len) try w.splatByteAll(' ', width - letters(cell));
        }
        try w.writeByte('\n');
        if (row > 0) continue;
        for (widths, 0..) |width, i| {
            if (i > 0) try w.writeAll("  ");
            try w.splatByteAll('-', width);
        }
        try w.writeByte('\n');
    }
    if (t.rows > rows) try w.print("({d} rows, the first {d} are shown)\n", .{ t.rows, rows }) else try w.print("({d} row{s})\n", .{ t.rows, if (t.rows == 1) "" else "s" });
}

fn letters(text: []const u8) usize {
    var n: usize = 0;
    for (text) |c| n += @intFromBool(c & 0xc0 != 0x80);
    return n;
}

fn firstLetters(text: []const u8, n: usize) []const u8 {
    var count: usize = 0;
    for (text, 0..) |c, i| if (c & 0xc0 != 0x80) {
        if (count == n) return text[0..i];
        count += 1;
    };
    return text;
}

pub fn csv(w: *Writer, t: *const table.Table, style: Style) Writer.Error!void {
    if (style.header) try writeHeader(w, t, style);
    try writeRows(w, t, 0, t.rows, style);
}

/// Writes a file on all threads. It appears once it is complete.
pub fn file(gpa: Allocator, io: std.Io, pool: *Pool, t: *const table.Table, how: *const Write, path: []const u8) !void {
    var out = try std.Io.Dir.cwd().createFileAtomic(io, path, .{ .replace = true });
    defer out.deinit(io);
    var to: Target = .{ .io = io, .file = out.file, .packed_ = .init(gpa) };
    defer to.packed_.deinit();
    const gzip = how.compression == .gzip and how.format != .parquet and how.format != .arrow;
    const window = try gpa.alloc(u8, if (gzip) std.compress.flate.max_window_len * 2 else 0);
    defer gpa.free(window);
    var compress: std.compress.flate.Compress = undefined;
    if (gzip) {
        try to.packed_.ensureUnusedCapacity(64);
        compress = std.compress.flate.Compress.init(&to.packed_.writer, window, .gzip, .default) catch return error.OutOfMemory;
        to.compress = &compress;
    }
    switch (how.format) {
        .parquet => try parquet.write(gpa, pool, t, how, &to),
        .arrow => try arrow.write(gpa, pool, t, how, &to),
        .csv, .json => try writeAll(gpa, pool, t, how, &to),
    }
    if (gzip) {
        compress.finish() catch return error.OutOfMemory;
        try to.flush();
    }
    try out.replace(io);
}

/// Where the text of a file goes, perhaps through gzip.
const Target = struct {
    io: std.Io,
    file: std.Io.File,
    offset: u64 = 0,
    compress: ?*std.compress.flate.Compress = null,
    packed_: std.Io.Writer.Allocating,

    pub fn put(to: *Target, text: []const u8) !void {
        const c = to.compress orelse {
            try to.file.writePositionalAll(to.io, text, to.offset);
            to.offset += text.len;
            return;
        };
        c.writer.writeAll(text) catch return error.OutOfMemory;
        if (to.packed_.written().len > 1 << 20) try to.flush();
    }

    fn flush(to: *Target) !void {
        const text = to.packed_.written();
        try to.file.writePositionalAll(to.io, text, to.offset);
        to.offset += text.len;
        to.packed_.clearRetainingCapacity();
    }
};

fn writeAll(gpa: Allocator, pool: *Pool, t: *const table.Table, how: *const Write, to: *Target) !void {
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
    var style: Style = .file;
    style.delimiter = how.delimiter;
    style.quote = how.quote;
    style.escape = how.escape;
    const forced = try gpa.alloc(bool, if (how.force_quote.len > 0) t.columns.len else 0);
    defer gpa.free(forced);
    for (forced, t.columns[0..forced.len]) |*to_, c| to_.* = for (how.force_quote) |name| {
        if (std.mem.eql(u8, name, "*") or std.ascii.eqlIgnoreCase(name, c.name)) break true;
    } else false;
    style.forced = forced;
    style.null_text = how.null_text;
    style.quote_empty = how.null_text.len == 0;
    style.quote_null = true;
    style.kind = if (how.format == .csv) .csv else if (how.array) .json_array else .json;
    if (how.format == .csv and how.header) {
        var header: std.Io.Writer.Allocating = .init(gpa);
        defer header.deinit();
        writeHeader(&header.writer, t, style) catch return error.OutOfMemory;
        try to.put(header.written());
    }
    if (how.array) try to.put("[\n");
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
            try to.put(p.out.written());
        }
    }
    if (how.array) try to.put(if (t.rows > 0) "\n]\n" else "]\n");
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
