//! JSON as text: checking it, finding parts of it, and making tables of it.
//!
//! There is no tree. A value is the part of the text where it stands, and is looked at again when
//! something needs it. Like DuckDB, this takes NaN, Infinity, and a comma after the last element.
const std = @import("std");
const csv = @import("csv.zig");
const table = @import("table.zig");
const write = @import("write.zig");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

pub const Error = error{Damaged};
pub const Kind = enum { object, array, text, int, double, boolean, null };

/// Values inside of others go no deeper than this.
pub const max_depth = 1000;

fn space(text: []const u8, from: usize) usize {
    var at = from;
    while (at < text.len) : (at += 1) switch (text[at]) {
        ' ', '\t', '\n', '\r' => {},
        else => break,
    };
    return at;
}

/// Where the value that starts at `from`, or behind spaces there, has its end.
pub fn skip(text: []const u8, from: usize) Error!usize {
    // Which of the open ones are objects.
    var objects: std.StaticBitSet(max_depth) = .initEmpty();
    var depth: usize = 0;
    var at = space(text, from);
    while (true) {
        if (at >= text.len) return error.Damaged;
        const c = text[at];
        if (c == '{' or c == '[') {
            if (depth == max_depth) return error.Damaged;
            objects.setValue(depth, c == '{');
            depth += 1;
            at = space(text, at + 1);
            if (at >= text.len) return error.Damaged;
            if (text[at] != @as(u8, if (c == '{') '}' else ']')) {
                if (c == '{') at = try skipKey(text, at);
                continue;
            }
        } else at = if (c == '"') try skipText(text, at) else try skipWord(text, at);
        // Behind a value, or at the end of an object or array.
        while (true) {
            if (depth == 0) return at;
            at = space(text, at);
            if (at >= text.len) return error.Damaged;
            const object = objects.isSet(depth - 1);
            const end: u8 = if (object) '}' else ']';
            if (text[at] == ',') {
                at = space(text, at + 1);
                if (at >= text.len) return error.Damaged;
                if (text[at] != end) {
                    if (object) at = try skipKey(text, at);
                    break;
                }
            } else if (text[at] != end) return error.Damaged;
            at += 1;
            depth -= 1;
        }
    }
}

fn skipKey(text: []const u8, from: usize) Error!usize {
    if (text[from] != '"') return error.Damaged;
    const at = space(text, try skipText(text, from));
    if (at >= text.len or text[at] != ':') return error.Damaged;
    return space(text, at + 1);
}

fn skipText(text: []const u8, from: usize) Error!usize {
    var at = from + 1;
    while (at < text.len) : (at += 1) switch (text[at]) {
        '"' => return at + 1,
        '\\' => {
            at += 1;
            if (at >= text.len) return error.Damaged;
            switch (text[at]) {
                '"', '\\', '/', 'b', 'f', 'n', 'r', 't' => {},
                'u' => {
                    const first = try unit(text, at);
                    at += 4;
                    if (first >= 0xDC00 and first < 0xE000) return error.Damaged;
                    if (first < 0xD800 or first >= 0xE000) continue;
                    // The other half has to follow.
                    if (text.len - at < 7 or text[at + 1] != '\\' or text[at + 2] != 'u') return error.Damaged;
                    const second = try unit(text, at + 2);
                    if (second < 0xDC00 or second >= 0xE000) return error.Damaged;
                    at += 6;
                },
                else => return error.Damaged,
            }
        },
        0...31 => return error.Damaged,
        else => {},
    };
    return error.Damaged;
}

/// The four digits behind the u at `at`.
fn unit(text: []const u8, at: usize) Error!u21 {
    if (text.len - at < 5) return error.Damaged;
    var v: u21 = 0;
    for (text[at + 1 ..][0..4]) |c| v = v * 16 + (std.fmt.charToDigit(c, 16) catch return error.Damaged);
    return v;
}

fn skipWord(text: []const u8, from: usize) Error!usize {
    for ([_][]const u8{ "true", "false", "null" }) |word| if (std.mem.startsWith(u8, text[from..], word)) return from + word.len;
    var at = from + @intFromBool(text[from] == '-');
    for ([_][]const u8{ "nan", "infinity", "inf" }) |word| if (std.ascii.startsWithIgnoreCase(text[at..], word)) return at + word.len;
    const whole = digits(text, at);
    if (whole == at or (text[at] == '0' and whole > at + 1)) return error.Damaged;
    at = whole;
    if (at < text.len and text[at] == '.') {
        const end = digits(text, at + 1);
        if (end == at + 1) return error.Damaged;
        at = end;
    }
    if (at < text.len and (text[at] == 'e' or text[at] == 'E')) {
        at += 1;
        if (at < text.len and (text[at] == '-' or text[at] == '+')) at += 1;
        const end = digits(text, at);
        if (end == at) return error.Damaged;
        at = end;
    }
    return at;
}

fn digits(text: []const u8, from: usize) usize {
    var at = from;
    while (at < text.len and std.ascii.isDigit(text[at])) at += 1;
    return at;
}

/// The one value of a text, without the spaces around it.
pub fn only(text: []const u8) Error![]const u8 {
    const from = space(text, 0);
    const to = try skip(text, from);
    if (space(text, to) != text.len) return error.Damaged;
    return text[from..to];
}

/// All below want a value that `skip` has checked.
pub fn kindOf(value: []const u8) Kind {
    return switch (value[0]) {
        '{' => .object,
        '[' => .array,
        '"' => .text,
        't', 'f' => .boolean,
        'n' => if (value.len == 4) .null else .double,
        else => if (std.mem.indexOfNone(u8, value, "-0123456789") == null) .int else .double,
    };
}

/// The elements of an object or an array. Others have none.
pub const Members = struct {
    text: []const u8,
    at: usize = 1,
    object: bool,

    /// The key has its quotes.
    pub const Member = struct { key: []const u8 = "", value: []const u8 };

    pub fn init(value: []const u8) Members {
        const kind = kindOf(value);
        return .{ .text = if (kind == .object or kind == .array) value else "", .object = kind == .object };
    }

    pub fn next(m: *Members) ?Member {
        if (m.text.len == 0) return null;
        m.at = space(m.text, m.at);
        if (m.at < m.text.len and m.text[m.at] == ',') m.at = space(m.text, m.at + 1);
        if (m.at + 1 >= m.text.len) return null;
        var result: Member = .{ .value = "" };
        if (m.object) {
            const from = m.at;
            const end = skipText(m.text, from) catch return null;
            result.key = m.text[from..end];
            m.at = skipKey(m.text, from) catch return null;
        }
        const end = skip(m.text, m.at) catch return null;
        result.value = m.text[m.at..end];
        m.at = end;
        return result;
    }
};

/// What a text in quotes says. It is a part of `value` if nothing in it is escaped.
pub fn unescape(arena: Allocator, value: []const u8) Allocator.Error![]const u8 {
    const inner = value[1 .. value.len - 1];
    if (std.mem.indexOfScalar(u8, inner, '\\') == null) return inner;
    var out: std.ArrayList(u8) = try .initCapacity(arena, inner.len);
    var at: usize = 0;
    while (at < inner.len) : (at += 1) {
        if (inner[at] != '\\') {
            out.appendAssumeCapacity(inner[at]);
            continue;
        }
        at += 1;
        out.appendAssumeCapacity(switch (inner[at]) {
            'b' => 8,
            'f' => 12,
            'n' => '\n',
            'r' => '\r',
            't' => '\t',
            'u' => {
                var code = unit(inner, at) catch unreachable;
                at += 4;
                if (code >= 0xD800 and code < 0xE000) {
                    code = 0x10000 + ((code - 0xD800) << 10) + ((unit(inner, at + 2) catch unreachable) - 0xDC00);
                    at += 6;
                }
                var bytes: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(code, &bytes) catch unreachable;
                out.appendSliceAssumeCapacity(bytes[0..n]);
                continue;
            },
            else => |c| c,
        });
    }
    return out.items;
}

/// A value without spaces, and with one way to write each number and text.
pub fn print(arena: Allocator, w: *Writer, value: []const u8) (Allocator.Error || Writer.Error)!void {
    var at: usize = 0;
    while (at < value.len) switch (value[at]) {
        ' ', '\t', '\n', '\r' => at += 1,
        '{', '}', '[', ']', ':' => |c| {
            try w.writeByte(c);
            at += 1;
        },
        ',' => {
            at = space(value, at + 1);
            if (value[at] != '}' and value[at] != ']') try w.writeByte(',');
        },
        '"' => {
            const end = skipText(value, at) catch unreachable;
            try write.writeJsonText(w, try unescape(arena, value[at..end]));
            at = end;
        },
        else => {
            const end = skipWord(value, at) catch unreachable;
            const word = value[at..end];
            at = end;
            const number = if (kindOf(word) == .double) std.fmt.parseFloat(f64, word) catch null else null;
            if (number) |v| {
                if (std.math.isFinite(v)) try write.writeDouble(w, v) else try w.writeAll(if (std.math.isNan(v)) "NaN" else if (v < 0) "-Infinity" else "Infinity");
            } else try w.writeAll(if (std.mem.eql(u8, word, "-0")) "0" else word);
        },
    };
}

/// The text of a value: without quotes if it is a text. NULL for null.
pub fn plain(arena: Allocator, value: []const u8) Allocator.Error!?[]const u8 {
    return switch (kindOf(value)) {
        .null => null,
        .text => try unescape(arena, value),
        else => try compact(arena, value),
    };
}

pub fn compact(arena: Allocator, value: []const u8) Allocator.Error![]const u8 {
    var out: Writer.Allocating = .init(arena);
    print(arena, &out.writer, value) catch return error.OutOfMemory;
    return out.written();
}

pub const PathError = error{ OutOfMemory, BadPath, Several };

/// The part of a value that a path means: $.a.b[1], /a/b/1, or just a name.
pub fn find(arena: Allocator, value: []const u8, path: []const u8) PathError!?[]const u8 {
    if (path.len > 0 and path[0] == '/') {
        var found = value;
        var parts = std.mem.splitScalar(u8, path[1..], '/');
        while (parts.next()) |part| {
            const half = try std.mem.replaceOwned(u8, arena, part, "~1", "/");
            const name = try std.mem.replaceOwned(u8, arena, half, "~0", "~");
            found = if (kindOf(found) == .array)
                element(found, std.fmt.parseInt(i64, name, 10) catch return null) orelse return null
            else
                try member(arena, found, name) orelse return null;
        }
        return found;
    }
    if (path.len == 0 or path[0] != '$') return member(arena, value, path);
    var found: ?[]const u8 = value;
    var at: usize = 1;
    // The path is read to its end in any case, so that an error in it is always one.
    while (at < path.len) {
        const c = path[at];
        at += 1;
        if (c == '.') {
            var name: []const u8 = undefined;
            if (at < path.len and path[at] == '"') {
                const end = std.mem.indexOfScalarPos(u8, path, at + 1, '"') orelse return error.BadPath;
                name = path[at + 1 .. end];
                at = end + 1;
            } else {
                const end = std.mem.indexOfAnyPos(u8, path, at, ".[") orelse path.len;
                name = path[at..end];
                at = end;
                if (std.mem.indexOfScalar(u8, name, '*') != null) return error.Several;
            }
            if (name.len == 0) return error.BadPath;
            if (found) |f| found = try member(arena, f, name);
        } else if (c == '[') {
            const end = std.mem.indexOfScalarPos(u8, path, at, ']') orelse return error.BadPath;
            var index = path[at..end];
            at = end + 1;
            if (std.mem.eql(u8, index, "*")) return error.Several;
            const back = index.len > 0 and index[0] == '#';
            if (back) index = index[1..];
            const i = std.fmt.parseInt(i64, index, 10) catch return error.BadPath;
            if (back and i >= 0) return error.BadPath;
            if (found) |f| found = element(f, i);
        } else return error.BadPath;
    }
    return found;
}

/// The first member with this name.
pub fn member(arena: Allocator, value: []const u8, name: []const u8) Allocator.Error!?[]const u8 {
    if (kindOf(value) != .object) return null;
    var members: Members = .init(value);
    while (members.next()) |m| if (std.mem.eql(u8, try unescape(arena, m.key), name)) return m.value;
    return null;
}

/// Negative numbers count from the end.
pub fn element(value: []const u8, index: i64) ?[]const u8 {
    if (kindOf(value) != .array) return null;
    const n = std.math.cast(i64, count(value)) orelse return null;
    const at = if (index < 0) std.math.add(i64, index, n) catch return null else index;
    if (at < 0 or at >= n) return null;
    var members: Members = .init(value);
    var i: i64 = 0;
    while (members.next()) |m| : (i += 1) if (i == at) return m.value;
    return null;
}

/// How many elements an array has. Others have none.
pub fn count(value: []const u8) usize {
    if (kindOf(value) != .array) return 0;
    var members: Members = .init(value);
    var n: usize = 0;
    while (members.next()) |_| n += 1;
    return n;
}

/// Collects the rows of files, column by column.
pub const Collector = struct {
    arena: Allocator,
    names: std.ArrayList([]const u8) = .empty,
    /// For each column its values, as they are in the file. Shorter ones end with NULLs.
    cells: std.ArrayList(std.ArrayList(?[]const u8)) = .empty,
    /// Every row as a whole.
    records: std.ArrayList([]const u8) = .empty,
    by_name: std.StringHashMapUnmanaged(usize) = .empty,
    /// Whether some rows are no objects.
    others: bool = false,
    problem: []const u8 = "",
    /// Where in the text the problem is.
    at: usize = 0,

    /// The text has to stay. Any mistake in it is described by `problem` and `at`.
    pub fn add(c: *Collector, text: []const u8) (Allocator.Error || Error)!void {
        c.problem = "";
        if (!std.unicode.utf8ValidateSlice(text)) {
            c.at = 0;
            c.problem = "it is not UTF-8";
            return error.Damaged;
        }
        var at = space(text, if (std.mem.startsWith(u8, text, "\xEF\xBB\xBF")) 3 else 0);
        // One array with all rows, or one value after the other.
        if (at < text.len and text[at] == '[') {
            const end = try c.endOf(text, at);
            if (space(text, end) == text.len) {
                var members: Members = .init(text[at..end]);
                while (members.next()) |m| {
                    c.at = at + members.at - m.value.len;
                    try c.addRow(m.value);
                }
                return;
            }
        }
        while (at < text.len) {
            const to = try c.endOf(text, at);
            c.at = at;
            try c.addRow(text[at..to]);
            at = space(text, to);
        }
    }

    fn endOf(c: *Collector, text: []const u8, at: usize) Error!usize {
        return skip(text, at) catch |e| {
            c.at = at;
            c.problem = "a value has a mistake, has no end, or is nested too deeply";
            return e;
        };
    }

    fn addRow(c: *Collector, value: []const u8) (Allocator.Error || Error)!void {
        const row = c.records.items.len;
        try c.records.append(c.arena, value);
        switch (kindOf(value)) {
            .object => {},
            .null => return,
            else => c.others = true,
        }
        if (c.others) return;
        var members: Members = .init(value);
        var i: usize = 0;
        while (members.next()) |m| : (i += 1) {
            const name = try unescape(c.arena, m.key);
            // Rows usually have the same members in the same order.
            const column = if (i < c.names.items.len and std.mem.eql(u8, c.names.items[i], name)) i else known: {
                const found = try c.by_name.getOrPut(c.arena, name);
                if (!found.found_existing) {
                    found.value_ptr.* = c.names.items.len;
                    try c.names.append(c.arena, name);
                    try c.cells.append(c.arena, .empty);
                }
                break :known found.value_ptr.*;
            };
            const cells = &c.cells.items[column];
            if (cells.items.len > row) {
                c.problem = "an object has the same name twice";
                return error.Damaged;
            }
            try cells.appendNTimes(c.arena, null, row - cells.items.len);
            try cells.append(c.arena, m.value);
        }
    }

    /// What there is in the end. Without objects, the rows themselves are the only column.
    pub fn finish(c: *Collector) Allocator.Error!void {
        const rows = c.records.items.len;
        if (c.others or c.names.items.len == 0) {
            c.names.clearRetainingCapacity();
            c.cells.clearRetainingCapacity();
            try c.names.append(c.arena, "json");
            var cells: std.ArrayList(?[]const u8) = try .initCapacity(c.arena, rows);
            for (c.records.items) |r| cells.appendAssumeCapacity(r);
            try c.cells.append(c.arena, cells);
        }
        for (c.cells.items) |*cells| {
            try cells.appendNTimes(c.arena, null, rows - cells.items.len);
            for (cells.items) |*cell| if (cell.*) |v| if (kindOf(v) == .null) {
                cell.* = null;
            };
        }
        // Names that differ only in case would be the same column.
        for (c.names.items, 0..) |*name, i| {
            const base = name.*;
            var again: usize = 0;
            while (for (c.names.items, 0..) |other, k| {
                if (k != i and (k < i or again > 0) and std.ascii.eqlIgnoreCase(other, name.*)) break true;
            } else false) {
                again += 1;
                name.* = try std.fmt.allocPrint(c.arena, "{s}_{d}", .{ base, again });
            }
        }
    }

    pub const Guess = struct {
        type: table.Type,
        /// The values are not of one kind, so that the text has to say which one each has.
        mixed: bool = false,
    };

    pub fn guess(cells: []const ?[]const u8, arena: Allocator) Allocator.Error!Guess {
        var kinds: std.EnumSet(Kind) = .empty;
        var texts: csv.Kinds = .{};
        var large = false;
        for (cells) |cell| if (cell) |v| {
            const kind = kindOf(v);
            kinds.insert(kind);
            if (kind == .int and (std.fmt.parseInt(i64, v, 10) catch null) == null) large = true;
            if (kind == .text and (texts.empty or texts.kind() != .varchar)) texts.add(try unescape(arena, v));
        };
        if (kinds.count() == 0) return .{ .type = .{ .kind = .varchar } };
        if (kinds.subsetOf(.initMany(&.{ .int, .double }))) return .{ .type = .{ .kind = if (kinds.contains(.double)) .double else if (large) .varchar else .bigint } };
        if (kinds.count() > 1) return .{ .type = .{ .kind = .varchar }, .mixed = true };
        if (kinds.contains(.boolean)) return .{ .type = .{ .kind = .boolean } };
        const kind = texts.kind();
        return .{ .type = .{ .kind = if (kinds.contains(.text) and (kind == .date or kind == .timestamp)) kind else .varchar } };
    }
};

const testing = std.testing;

test only {
    for ([_][]const u8{ "1", " [1] ", "{\"a\":[1,{}],\"b\":-0.5e+3}", "\"\\u00e9\\ud83d\\ude00\"", "[1,]", "-Infinity", "nan", "[]", "[[],[]]" }) |t| _ = try only(t);
    for ([_][]const u8{ "", "[1,", "{\"a\":01}", "[,]", "{a:1}", "1 2", "+1", ".5", "5.", "1e", "\"\\x\"", "\"\t\"", "\"\\ud83d\"", "\"\\udd00\"", "tru", "{\"a\"}", "{\"a\":}", "[1}", "-", "\"\\u12", "[" ** 2000 }) |t|
        try testing.expectError(error.Damaged, only(t));
    _ = try only("[" ** max_depth ++ "]" ** max_depth);
}

test find {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = " { \"a\" : { \"b.c\" : [ 1 , 2.50, \"x\\n\\u00e9\" , ] }, \"\\u0061\":0 } ";
    const v = try only(text);
    try testing.expectEqualStrings("{\"a\":{\"b.c\":[1,2.5,\"x\\né\"]},\"a\":0}", try compact(arena, v));
    for ([_][2][]const u8{ .{ "$.a.\"b.c\"[1]", "2.5" }, .{ "/a/b.c/0", "1" }, .{ "$.a.\"b.c\"[-1]", "x\né" }, .{ "$.a.\"b.c\"[#-3]", "1" } }) |c|
        try testing.expectEqualStrings(c[1], (try plain(arena, (try find(arena, v, c[0])).?)).?);
    for ([_][]const u8{ "$.b", "b", "$.a.\"b.c\"[3]", "$.a[0]", "/a/b.c/x", "$.a.\"b.c\"[-4]", "$.a.x.y[1]" }) |p| try testing.expectEqual(null, try find(arena, v, p));
    for ([_][]const u8{ "$.", "$[", "$x", "$.a..b", "$[x]", "$.\"a", "$[#1]", "$[]" }) |p| try testing.expectError(error.BadPath, find(arena, v, p));
    try testing.expectError(error.Several, find(arena, v, "$.a[*]"));
}

test "damaged JSON does not crash" {
    const good = "{\"a\": [1, 2.5e3, \"x\\u00e9\\ud83d\\ude00\"], \"b\": null}\n{\"b\": {\"c\": true}, \"d\": \"2024-01-01\"}\n[1, {\"a\": -0}]";
    var random: std.Random.DefaultPrng = .init(6);
    const r = random.random();
    for (0..3000) |i| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const bad = try a.dupe(u8, good);
        for (0..r.intRangeAtMost(usize, 1, 3)) |_| bad[r.uintLessThan(usize, bad.len)] = if (r.boolean()) "{}[]\",:\\u0"[r.uintLessThan(usize, 10)] else r.int(u8);
        var c: Collector = .{ .arena = a };
        c.add(bad[0 .. bad.len - i % 7]) catch continue;
        for (c.records.items) |v| {
            const again = try compact(a, v);
            _ = try only(again);
            _ = find(a, v, "$.a[1]") catch {};
            _ = find(a, v, bad[0..20]) catch {};
        }
        try c.finish();
        for (c.cells.items) |cells| _ = try Collector.guess(cells.items, a);
    }
}
