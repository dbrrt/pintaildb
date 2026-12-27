//! CSV into the columns of a table, on several threads.
//!
//! The text is cut into blocks. A block owns the lines that start inside it, so threads need no
//! agreement about where lines begin. Quoted fields may hold line breaks. Once one appears, the
//! load starts again, and first counts quotes to know which blocks begin inside of them.
//! An empty field is NULL, with quotes or without, as in DuckDB.
const std = @import("std");
const Pool = @import("pool.zig").Pool;
const table = @import("table.zig");
const Read = @import("sql.zig").Read;
const Allocator = std.mem.Allocator;
const Table = table.Table;
const Values = table.Values;

pub const Source = union(enum) {
    text: []const u8,
    file: struct { io: std.Io, file: std.Io.File, size: usize, start: usize = 0 },

    pub fn size(s: Source) usize {
        return switch (s) {
            .text => |t| t.len,
            .file => |f| f.size,
        };
    }

    pub fn read(s: Source, offset: usize, buffer: []u8) error{ReadFailed}!void {
        switch (s) {
            .text => |t| @memcpy(buffer, t[offset..][0..buffer.len]),
            .file => |f| {
                const n = f.file.readPositionalAll(f.io, buffer, f.start + offset) catch return error.ReadFailed;
                if (n != buffer.len) return error.ReadFailed; // the file got shorter
            },
        }
    }
};

pub const Options = struct {
    header: bool,
    delimiter: u8,
    /// Texts that stand for NULL, and whether they do so in quotes too.
    nulls: []const []const u8 = &.{""},
    quoted_nulls: bool = true,
    pool: *Pool,

    /// From this many different strings on, a column can do without a dictionary.
    plain_from: usize = 1 << 13,
    block_size: usize = 1 << 20,

    fn isNull(o: *const Options, text: []const u8) bool {
        for (o.nulls) |x| if (std.mem.eql(u8, x, text)) return true;
        return false;
    }
};

pub const BadRow = struct { line: usize = 0, column: []const u8 = "" };
pub const Error = error{ BadValue, ReadFailed, Quoted } || Allocator.Error;

/// One column of one block. Blocks count rows from 0.
const Piece = struct { values: Values = .empty, nulls: []const u32 = &.{}, min: i64 = 0, max: i64 = 0 };
const Block = struct { rows: usize = 0, first_row: usize = 0, worker: usize = 0, pieces: []Piece = &.{} };

const Load = struct {
    gpa: Allocator,
    table: *Table,
    source: Source,
    options: Options,
    blocks: []Block,
    /// Whether each block, and the end, lies inside of quotes. Empty until a quoted field appears.
    inside: []bool = &.{},
    next: std.atomic.Value(usize) = .init(0),
    failed: std.atomic.Value(bool) = .init(false),
};

const Worker = struct {
    load: *Load,
    index: usize,
    dictionaries: []table.Dictionary,
    /// Strings that were not looked up in the dictionary, since most were new anyway. Their codes
    /// follow those of the dictionary.
    texts: []Texts,
    columns: []std.ArrayList(i64),
    /// Rows of the block that are NULL.
    nulls: []std.ArrayList(u32),
    unquoted: std.ArrayList(u8) = .empty,
    /// The last string of each column and its code: values often repeat.
    last: []Last,
    buffer: std.ArrayList(u8) = .empty,
    err: ?Error = null,
    /// Where the damaged line starts.
    bad_offset: usize = 0,
    bad_column: usize = 0,

    const Texts = struct {
        plain: bool = false,
        rows: usize = 0,
        items: std.ArrayList([]const u8) = .empty,
        heap: table.Heap = .{},
    };

    /// The code of a string.
    fn code(w: *Worker, k: usize, string: []const u8) Error!i64 {
        const gpa = w.load.gpa;
        const d = &w.dictionaries[k];
        const t = &w.texts[k];
        if (!t.plain) return table.intern(d, gpa, string);
        try t.items.append(gpa, try t.heap.add(gpa, string));
        return @intCast(d.count() + t.items.items.len - 1);
    }

    fn textOf(w: *const Worker, k: usize, c: i64) []const u8 {
        const i: usize = @intCast(c);
        const d = &w.dictionaries[k];
        return if (i < d.count()) d.keys()[i] else w.texts[k].items.items[i - d.count()];
    }

    const Last = struct { text: []const u8 = "", code: i64 = -1 };

    fn run(w: *Worker) void {
        const load = w.load;
        while (!load.failed.load(.monotonic)) {
            // Blocks are handed out in order, so every block before a damaged one is read too.
            const i = load.next.fetchAdd(1, .monotonic);
            if (i >= load.blocks.len) return;
            w.block(i) catch |e| {
                w.err = e;
                load.failed.store(true, .monotonic);
                return;
            };
        }
    }

    fn block(w: *Worker, i: usize) Error!void {
        const load = w.load;
        const gpa = load.gpa;
        const size = load.source.size();
        const start = i * load.options.block_size;
        const end = @min(start + load.options.block_size, size);
        // One byte more in front tells whether a line starts exactly here.
        const from = start -| 1;
        try w.fill(from, end - from);
        const quotes = load.inside.len > 0;
        var position: usize = 0;
        if (i > 0) {
            const inside = quotes and load.inside[i];
            position = if (!inside and w.buffer.items[0] == '\n') 1 else lineEnd(w.buffer.items, 1, inside) orelse return;
        } else if (load.options.header) position = lineEnd(w.buffer.items, 0, false) orelse return;
        if (from + position >= end) return;
        // The last line may go on in the next blocks.
        var inside = quotes and load.inside[i + 1];
        while (inside or w.buffer.items[w.buffer.items.len - 1] != '\n') {
            const known = w.buffer.items.len;
            const at = from + known;
            if (at == size) {
                if (inside) {
                    w.bad_offset = from + position;
                    return error.BadValue; // a quote that never ends
                }
                try w.buffer.append(gpa, '\n');
                break;
            }
            const into = try w.buffer.addManyAsSlice(gpa, @min(size - at, 4096));
            try load.source.read(at, into);
            if (quotes) {
                if (lineEnd(into, 0, inside)) |n| {
                    w.buffer.shrinkRetainingCapacity(known + n);
                    break;
                }
                if (std.mem.count(u8, into, "\"") % 2 == 1) inside = !inside;
            } else if (std.mem.indexOfScalar(u8, into, '\n')) |n| {
                w.buffer.shrinkRetainingCapacity(known + n + 1);
                break;
            }
        }

        for (w.nulls) |*n| n.clearRetainingCapacity();
        for (w.columns) |*c| c.clearRetainingCapacity();
        const text = w.buffer.items;
        var rows: usize = 0;
        while (position < text.len) : (rows += 1) {
            const line = position;
            for (load.table.columns, 0..) |c, k| {
                const is_last = k + 1 == load.table.columns.len;
                position = w.field(c, k, text, position, is_last) catch |e| {
                    w.bad_offset = from + line;
                    w.bad_column = k;
                    return e;
                };
            }
        }

        const pieces = try gpa.alloc(Piece, w.columns.len);
        @memset(pieces, .{});
        load.blocks[i] = .{ .rows = rows, .worker = w.index, .pieces = pieces };
        if (rows == 0) return;
        for (w.texts, w.dictionaries) |*t, d| {
            t.rows += rows;
            t.plain = t.plain or (d.count() > 2 * load.options.plain_from and d.count() > t.rows / 2);
        }
        for (pieces, w.columns, w.nulls) |*piece, c, nulls| {
            piece.nulls = try gpa.dupe(u32, nulls.items);
            if (nulls.items.len > 0) {
                // NULLs take the place of some other value, so that they do not widen the column.
                var at: usize = 0;
                const other = for (c.items, 0..) |v, row| {
                    if (at < nulls.items.len and nulls.items[at] == row) at += 1 else break v;
                } else 0;
                for (nulls.items) |row| c.items[row] = other;
            }
            piece.min, piece.max = std.mem.minMax(i64, c.items);
            piece.values = try .alloc(gpa, rows, piece.min, piece.max);
            switch (piece.values) {
                inline else => |to| for (to, c.items) |*t, x| {
                    t.* = @intCast(x);
                },
            }
        }
    }

    /// The position after the next newline that is not inside of quotes.
    fn lineEnd(text: []const u8, start: usize, starts_inside: bool) ?usize {
        var inside = starts_inside;
        for (text[start..], start..) |c, i| {
            if (c == '"') inside = !inside;
            if (c == '\n' and !inside) return i + 1;
        }
        return null;
    }

    fn putNull(w: *Worker, c: table.Column, k: usize) Error!void {
        if (c.not_null) return error.BadValue;
        try w.nulls[k].append(w.load.gpa, @intCast(w.columns[k].items.len));
        try w.columns[k].append(w.load.gpa, 0);
    }

    fn fill(w: *Worker, offset: usize, n: usize) Error!void {
        w.buffer.clearRetainingCapacity();
        try w.load.source.read(offset, try w.buffer.addManyAsSlice(w.load.gpa, n));
    }

    fn quotedField(w: *Worker, c: table.Column, k: usize, text: []const u8, start: usize, is_last: bool) Error!usize {
        const gpa = w.load.gpa;
        w.unquoted.clearRetainingCapacity();
        var i = start + 1;
        while (true) {
            const end = std.mem.indexOfScalarPos(u8, text, i, '"') orelse return error.BadValue;
            try w.unquoted.appendSlice(gpa, text[i..end]);
            i = end + 1;
            if (text[i] != '"') break;
            try w.unquoted.append(gpa, '"');
            i += 1;
        }
        if (is_last and text[i] == '\r') i += 1;
        if (text[i] != if (is_last) '\n' else w.load.options.delimiter) return error.BadValue;
        if (w.load.options.quoted_nulls and w.load.options.isNull(w.unquoted.items)) {
            try w.putNull(c, k);
            return i + 1;
        }
        if (c.type.kind == .varchar) {
            try w.columns[k].append(gpa, try w.code(k, w.unquoted.items));
            return i + 1;
        }
        // Other types mean the same with quotes as without.
        if (w.unquoted.items.len == 0 or w.unquoted.items[0] == '"') return error.BadValue;
        const end = w.unquoted.items.len;
        try w.unquoted.append(gpa, '\n');
        if (try w.field(c, k, w.unquoted.items, 0, true) != end + 1) return error.BadValue;
        return i + 1;
    }

    /// Reads one field and returns where the next one starts. `text` ends with a newline.
    fn field(w: *Worker, c: table.Column, k: usize, text: []const u8, start: usize, is_last: bool) Error!usize {
        const gpa = w.load.gpa;
        const t = c.type;
        const delimiter = w.load.options.delimiter;
        if (text[start] == delimiter or text[start] == '\n' or (is_last and text[start] == '\r' and text[start + 1] == '\n')) {
            if ((text[start] == delimiter) == is_last) return error.BadValue;
            if (w.load.options.nulls[0].len == 0 or w.load.options.isNull("")) {
                try w.putNull(c, k);
            } else if (c.type.kind == .varchar) {
                try w.columns[k].append(gpa, try w.code(k, ""));
            } else return error.BadValue;
            return start + 1 + @as(usize, @intFromBool(text[start] == '\r'));
        }
        if (text[start] == '"') {
            if (w.load.inside.len == 0) return error.Quoted;
            return w.quotedField(c, k, text, start, is_last);
        }
        // Only files with a text of their own for NULL need a look at every field.
        if (w.load.options.nulls.len > 1 or w.load.options.nulls[0].len > 0) {
            var end = start;
            while (text[end] != '\n' and text[end] != delimiter) end += 1;
            const back = @intFromBool(is_last and text[end - 1] == '\r');
            if (w.load.options.isNull(text[start .. end - back])) {
                if ((text[end] == delimiter) == is_last) return error.BadValue;
                try w.putNull(c, k);
                return end + 1;
            }
        }
        var i = start;
        var value: i64 = undefined;
        switch (t.kind) {
            .bigint, .decimal => {
                const negative = text[i] == '-';
                i += @intFromBool(negative);
                const first = i;
                var magnitude: u64 = 0;
                while (text[i] -% '0' < 10) : (i += 1) magnitude = magnitude *% 10 +% (text[i] - '0');
                var digits = i - first;
                var fraction: usize = 0;
                if (text[i] == '.' and t.kind == .decimal) {
                    const point = i + 1;
                    i = point;
                    while (text[i] -% '0' < 10) : (i += 1) magnitude = magnitude *% 10 +% (text[i] - '0');
                    fraction = i - point;
                    digits += fraction;
                }
                if (digits == 0 or fraction > t.scale) return error.BadValue;
                if (digits + (t.scale - fraction) <= 18) {
                    magnitude *= @intCast(table.pow10(@intCast(t.scale - fraction)));
                    value = @intCast(magnitude);
                    if (negative) value = -value;
                } else {
                    // Too long for the quick way, which would wrap around.
                    var wide: i128 = 0;
                    for (text[first..i]) |digit| if (digit != '.') {
                        wide = wide * 10 + (digit - '0');
                        if (wide > std.math.maxInt(i64) + 1) return error.BadValue;
                    };
                    for (fraction..t.scale) |_| wide *= 10;
                    value = std.math.cast(i64, if (negative) -wide else wide) orelse return error.BadValue;
                }
                if (t.kind == .bigint and t.bits < 64 and (value < t.range()[0] or value > t.range()[1]))
                    return error.BadValue;
                if (t.kind == .decimal and @abs(value) >= @abs(table.pow10(t.precision))) return error.BadValue;
            },
            .date => {
                if (text.len - i < 11) return error.BadValue;
                value = table.parseDate(text[i..][0..10]) orelse return error.BadValue;
                i += 10;
            },
            .varchar => {
                while (text[i] != '\n' and text[i] != delimiter) i += 1;
                var string = text[start..i];
                if (is_last and std.mem.endsWith(u8, string, "\r")) {
                    string.len -= 1;
                    i -= 1;
                }
                const last = &w.last[k];
                if (last.code < 0 or !std.mem.eql(u8, last.text, string)) {
                    last.code = try w.code(k, string);
                    last.text = w.textOf(k, last.code);
                }
                value = last.code;
            },
            .boolean, .double, .timestamp, .time => {
                while (text[i] != '\n' and text[i] != delimiter and text[i] != '\r') i += 1;
                value = if (t.kind == .timestamp)
                    table.parseTimestamp(text[start..i]) orelse return error.BadValue
                else if (t.kind == .boolean)
                    parseBoolean(text[start..i]) orelse return error.BadValue
                else if (t.kind == .time)
                    table.parseClock(text[start..i], false) orelse return error.BadValue
                else
                    table.parseRounded(std.fmt.parseFloat(f64, text[start..i]) catch return error.BadValue, t);
            },
        }
        if (is_last) {
            if (text[i] == '\r') i += 1;
            if (text[i] != '\n') return error.BadValue;
        } else if (text[i] != delimiter) return error.BadValue;
        try w.columns[k].append(gpa, value);
        return i + 1;
    }
};

/// `empty` tells which columns had no value that could say what their type is.
pub const Format = struct { header: bool, delimiter: u8, names: []const []const u8, types: []const table.Type, empty: []bool };

/// Guesses the format of a file from its start. `whole` tells whether `sample` is all of it.
/// Null if no delimiter gives all lines the same number of fields.
pub fn detect(arena: Allocator, sample: []const u8, whole: bool, wanted: *const Read) Allocator.Error!?Format {
    var text = sample;
    // The last line of a part may not be complete.
    if (!whole) text = text[0 .. (std.mem.lastIndexOfScalar(u8, text, '\n') orelse return null) + 1];
    var rows: []const []const []const u8 = &.{};
    var delimiter: u8 = wanted.delimiter orelse ',';
    if (wanted.delimiter) |d| {
        rows = try split(arena, text, d, 20_480) orelse return null;
    } else {
        var several = false;
        for ([_]u8{ ',', '|', ';', '\t' }) |d| {
            const found = try split(arena, text, d, 20_480) orelse {
                several = true;
                continue;
            };
            if (found.len == 0 or (rows.len > 0 and found[0].len <= rows[0].len)) continue;
            rows = found;
            delimiter = d;
        }
        if (several and (rows.len == 0 or rows[0].len == 1)) return null;
    }
    if (rows.len == 0) return .{ .header = false, .delimiter = delimiter, .names = try arena.dupe([]const u8, &.{"column0"}), .types = try arena.dupe(table.Type, &.{.{ .kind = .varchar }}), .empty = try arena.dupe(bool, &.{true}) };

    const n = rows[0].len;
    const first = try arena.alloc(Kinds, n);
    const rest = try arena.alloc(Kinds, n);
    for (first, rest, 0..) |*a, *b, k| {
        a.* = .{};
        if (!isNull(wanted.nulls, rows[0][k])) a.add(rows[0][k]);
        b.* = .{};
        for (rows[1..]) |row| if (!isNull(wanted.nulls, row[k])) b.add(row[k]);
    }
    const header = wanted.header orelse header: {
        // Names look different from what is below them. Text over text is taken for names.
        var all_text = true;
        for (first, if (rows.len == 1) first else rest) |a, b| {
            if (b.kind() == .varchar) continue;
            all_text = false;
            var both = a;
            both.fits = both.fits.intersectWith(b.fits);
            if (both.kind() == .varchar and !a.empty) break :header true;
        }
        break :header all_text;
    };
    const names = try arena.alloc([]const u8, n);
    const types = try arena.alloc(table.Type, n);
    const empty = try arena.alloc(bool, n);
    const width = std.fmt.count("{d}", .{n - 1});
    for (names, types, empty, first, rest, 0..) |*name, *t, *none, a, b, k| {
        var all = b;
        if (!header and !a.empty) {
            all.fits = all.fits.intersectWith(a.fits);
            all.empty = false;
        }
        none.* = all.empty and !wanted.all_varchar;
        t.* = .{ .kind = if (wanted.all_varchar) .varchar else all.kind() };
        const given = if (header) std.mem.trim(u8, rows[0][k], " ") else "";
        name.* = if (given.len > 0) try arena.dupe(u8, given) else try std.fmt.allocPrint(arena, "column{d:0>[1]}", .{ k, @as(usize, @intCast(width)) });
        var again: usize = 0;
        const base = name.*;
        while (for (names[0..k]) |other| {
            if (std.ascii.eqlIgnoreCase(other, name.*)) break true;
        } else false) {
            again += 1;
            name.* = try std.fmt.allocPrint(arena, "{s}_{d}", .{ base, again });
        }
    }
    return .{ .header = header, .delimiter = delimiter, .names = names, .types = types, .empty = empty };
}

fn isNull(nulls: []const []const u8, text: []const u8) bool {
    for (nulls) |x| if (std.mem.eql(u8, x, text)) return true;
    return false;
}

/// The kinds that all values of a column can have.
pub const Kinds = struct {
    fits: std.EnumSet(table.Kind) = .initFull(),
    empty: bool = true,

    pub fn add(k: *Kinds, text: []const u8) void {
        k.empty = false;
        var fits: std.EnumSet(table.Kind) = .empty;
        const digits = if (text.len > 0 and text[0] == '-') text[1..] else text;
        const plain = for (digits) |c| {
            if (!std.ascii.isDigit(c)) break false;
        } else digits.len > 0;
        // Codes such as 007 stay text.
        const code = digits.len > 1 and digits[0] == '0' and std.ascii.isDigit(digits[1]);
        if (plain and !code and (std.fmt.parseInt(i64, text, 10) catch null) != null) fits.insert(.bigint);
        const number = !code and digits.len > 0 and (std.ascii.isDigit(digits[0]) or digits[0] == '.') and
            std.mem.indexOfNone(u8, digits, "0123456789.eE+-") == null and (std.fmt.parseFloat(f64, text) catch null) != null;
        // What needs more than 64 bits would lose digits.
        if ((number and (!plain or fits.contains(.bigint))) or std.ascii.eqlIgnoreCase(text, "nan")) fits.insert(.double);
        if (table.parseDate(text) != null) fits.insert(.date);
        if (text.len > 10 and !std.mem.endsWith(u8, text, "Z") and table.parseTimestamp(text) != null) fits.insert(.timestamp);
        if (text.len >= 8 and text[2] == ':' and table.parseClock(text, false) != null) fits.insert(.time);
        for ([_][]const u8{ "true", "false", "t", "f" }) |word| if (std.ascii.eqlIgnoreCase(word, text)) fits.insert(.boolean);
        k.fits = k.fits.intersectWith(fits);
    }

    pub fn kind(k: Kinds) table.Kind {
        if (k.empty) return .varchar;
        for ([_]table.Kind{ .bigint, .double, .date, .time, .timestamp, .boolean }) |one| if (k.fits.contains(one)) return one;
        return .varchar;
    }
};

/// What the first line says about a file for a table whose columns are known. Values that do not
/// fit, or text only, make it a line of names.
pub fn formatFor(arena: Allocator, sample: []const u8, types: []const table.Type, wanted: *Read) Allocator.Error!void {
    var row: []const []const u8 = &.{};
    for ([_]u8{ wanted.delimiter orelse ',', ';', '|', '\t' }, 0..) |d, i| {
        if (i > 0 and wanted.delimiter != null) break;
        const rows = try split(arena, sample, d, 1) orelse continue;
        if (rows.len == 0 or rows[0].len != types.len) continue;
        row = rows[0];
        wanted.delimiter = d;
        break;
    }
    if (wanted.delimiter == null) wanted.delimiter = ',';
    if (wanted.header != null) return;
    if (row.len == 0) {
        wanted.header = false; // what is wrong is said where it is read
        return;
    }
    var all_text = true;
    wanted.header = for (row, types) |text, t| {
        if (t.kind == .varchar) continue;
        all_text = false;
        if (isNull(wanted.nulls, text)) continue;
        const given = std.mem.trim(u8, text, " ");
        const fits = switch (t.kind) {
            .varchar => unreachable,
            .bigint, .decimal, .double => (std.fmt.parseFloat(f64, given) catch null) != null,
            .date => table.parseDate(given) != null,
            .timestamp => table.parseTimestamp(given) != null or table.parseDate(given) != null,
            .time => table.parseClock(given, false) != null,
            .boolean => for ([_][]const u8{ "true", "false", "t", "f", "1", "0", "yes", "no", "y", "n" }) |word| {
                if (std.ascii.eqlIgnoreCase(word, given)) break true;
            } else false,
        };
        if (!fits) break true;
    } else all_text;
}

/// The fields of the first lines. Null if they do not all have the same number.
fn split(arena: Allocator, text: []const u8, delimiter: u8, most: usize) Allocator.Error!?[]const []const []const u8 {
    var rows: std.ArrayList([]const []const u8) = .empty;
    var fields: std.ArrayList([]const u8) = .empty;
    var at: usize = 0;
    while (at < text.len and rows.items.len < most) {
        // One field after the other, until the end of the line.
        var field: []const u8 = undefined;
        if (text[at] == '"') {
            var out: std.ArrayList(u8) = .empty;
            at += 1;
            while (true) {
                const end = std.mem.indexOfScalarPos(u8, text, at, '"') orelse return null;
                try out.appendSlice(arena, text[at..end]);
                at = end + 1;
                if (at == text.len or text[at] != '"') break;
                try out.append(arena, '"');
                at += 1;
            }
            field = out.items;
            if (at < text.len and text[at] == '\r') at += 1;
            if (at < text.len and text[at] != delimiter and text[at] != '\n') return null;
        } else {
            const start = at;
            while (at < text.len and text[at] != delimiter and text[at] != '\n') at += 1;
            field = text[start..at];
            if ((at == text.len or text[at] == '\n') and std.mem.endsWith(u8, field, "\r")) field.len -= 1;
        }
        try fields.append(arena, field);
        const more = at < text.len and text[at] == delimiter;
        at += 1;
        if (more and at < text.len) continue;
        if (more) try fields.append(arena, "");
        if (rows.items.len > 0 and rows.items[0].len != fields.items.len) return null;
        try rows.append(arena, try arena.dupe([]const u8, fields.items));
        fields.clearRetainingCapacity();
    }
    return rows.items;
}

test "guessing the format" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const V = table.Kind.varchar;
    for ([_]struct { []const u8, bool, u8, []const []const u8, []const table.Kind }{
        .{ "a,b\n1,2\n3,4\n", true, ',', &.{ "a", "b" }, &.{ .bigint, .bigint } },
        .{ "1;2\r\n3;4.5", false, ';', &.{ "column0", "column1" }, &.{ .bigint, .double } },
        .{ "x,5\ny,6\n", false, ',', &.{ "column0", "column1" }, &.{ V, .bigint } },
        .{ "a\tA\t\n007\ttrue\t2024-01-05\n", true, '\t', &.{ "a", "A_1", "column2" }, &.{ V, .boolean, .date } },
        .{ "a,b\n\"x,\"\"y\",2024-01-05 10:11\n", true, ',', &.{ "a", "b" }, &.{ V, .timestamp } },
        .{ "a\n9223372036854775808\n", true, ',', &.{"a"}, &.{V} },
        .{ "", false, ',', &.{"column0"}, &.{V} },
    }) |case| {
        const f = (try detect(arena.allocator(), case[0], true, &.{})).?;
        try std.testing.expectEqual(case[1], f.header);
        try std.testing.expectEqual(case[2], f.delimiter);
        for (case[3], f.names) |name, found| try std.testing.expectEqualStrings(name, found);
        for (case[4], f.types) |kind, found| try std.testing.expectEqual(kind, found.kind);
        try std.testing.expectEqual(case[3].len, f.names.len);
    }
    try std.testing.expectEqual(null, try detect(arena.allocator(), "a,b\n1,2\n3\n", true, &.{}));
}

fn parseBoolean(text: []const u8) ?i64 {
    for ([_][]const u8{ "true", "t", "1" }) |word| if (std.ascii.eqlIgnoreCase(word, text)) return 1;
    for ([_][]const u8{ "false", "f", "0" }) |word| if (std.ascii.eqlIgnoreCase(word, text)) return 0;
    return null;
}

/// Finds out for every block whether it starts inside of quotes.
const QuoteCounter = struct {
    load: *const Load,
    odd: []bool,
    next: *std.atomic.Value(usize),
    buffer: std.ArrayList(u8) = .empty,
    err: ?Error = null,

    fn run(q: *QuoteCounter) void {
        q.work() catch |e| {
            q.err = e;
        };
    }

    fn work(q: *QuoteCounter) Error!void {
        while (true) {
            const i = q.next.fetchAdd(1, .monotonic);
            if (i >= q.odd.len) return;
            const start = i * q.load.options.block_size;
            q.buffer.clearRetainingCapacity();
            const part = try q.buffer.addManyAsSlice(q.load.gpa, @min(q.load.options.block_size, q.load.source.size() - start));
            try q.load.source.read(start, part);
            q.odd[i] = std.mem.count(u8, part, "\"") % 2 == 1;
        }
    }
};

fn findQuotes(arena: Allocator, load: *const Load, pool: *Pool) Error![]bool {
    const odd = try arena.alloc(bool, load.blocks.len);
    const counters = try arena.alloc(QuoteCounter, pool.size());
    var next: std.atomic.Value(usize) = .init(0);
    for (counters) |*q| q.* = .{ .load = load, .odd = odd, .next = &next };
    defer for (counters) |*q| q.buffer.deinit(load.gpa);
    pool.parallel(QuoteCounter, counters, QuoteCounter.run);
    for (counters) |q| if (q.err) |e| return e;
    const inside = try arena.alloc(bool, odd.len + 1);
    inside[0] = false;
    for (inside[1..], inside[0..odd.len], odd) |*to, before, o| to.* = before != o;
    return inside;
}

/// Appends all rows of the source, or none of them when one is damaged.
pub fn append(gpa: Allocator, t: *Table, source: Source, options: Options, bad: *BadRow) Error!void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const blocks = try arena.alloc(Block, std.math.divCeil(usize, source.size(), options.block_size) catch unreachable);
    @memset(blocks, .{});
    defer for (blocks) |b| {
        for (b.pieces) |piece| {
            piece.values.free(gpa);
            gpa.free(piece.nulls);
        }
        gpa.free(b.pieces);
    };
    var load: Load = .{ .gpa = gpa, .table = t, .source = source, .options = options, .blocks = blocks };
    const workers = try arena.alloc(Worker, std.math.clamp(blocks.len, 1, options.pool.size()));
    for (workers, 0..) |*w, i| {
        w.* = .{
            .load = &load,
            .index = i,
            .dictionaries = try arena.alloc(table.Dictionary, t.columns.len),
            .texts = try arena.alloc(Worker.Texts, t.columns.len),
            .columns = try arena.alloc(std.ArrayList(i64), t.columns.len),
            .nulls = try arena.alloc(std.ArrayList(u32), t.columns.len),
            .last = try arena.alloc(Worker.Last, t.columns.len),
        };
        @memset(w.dictionaries, .empty);
        @memset(w.texts, .{});
        @memset(w.columns, .empty);
        @memset(w.nulls, .empty);
        @memset(w.last, .{});
    }
    defer for (workers) |*w| {
        for (w.dictionaries) |*d| table.freeDictionary(d, gpa);
        for (w.texts) |*x| {
            x.items.deinit(gpa);
            x.heap.deinit(gpa);
        }
        for (w.columns) |*c| c.deinit(gpa);
        for (w.nulls) |*n| n.deinit(gpa);
        w.unquoted.deinit(gpa);
        w.buffer.deinit(gpa);
    };
    options.pool.parallel(Worker, workers, Worker.run);
    for (workers) |w| if (w.err != null and w.err.? == error.Quoted) {
        load.inside = try findQuotes(arena, &load, options.pool);
        load.next.store(0, .monotonic);
        load.failed.store(false, .monotonic);
        for (blocks) |*b| {
            for (b.pieces) |piece| {
                piece.values.free(gpa);
                gpa.free(piece.nulls);
            }
            gpa.free(b.pieces);
            b.* = .{};
        }
        for (workers) |*again| again.err = null;
        options.pool.parallel(Worker, workers, Worker.run);
        break;
    };

    var first_bad: ?*Worker = null;
    for (workers) |*w| if (w.err) |e| {
        if (e == error.Quoted) return error.BadValue;
        if (e != error.BadValue) return e;
        if (first_bad == null or w.bad_offset < first_bad.?.bad_offset) first_bad = w;
    };
    if (first_bad) |w| {
        bad.* = .{ .line = 1 + try countLines(source, w.bad_offset, &workers[0].buffer, gpa), .column = t.columns[w.bad_column].name };
        return error.BadValue;
    }
    for (workers) |*w| for (w.columns) |*c| c.clearAndFree(gpa);

    var rows = t.rows;
    for (blocks) |*b| {
        b.first_row = rows;
        rows += b.rows;
    }
    if (rows == t.rows) return;

    // Codes of the workers become codes of the table. Strings that hardly repeat are only put
    // behind each other.
    const maps = try arena.alloc([]Merge.Map, workers.len);
    for (maps) |*of_worker| of_worker.* = try arena.alloc(Merge.Map, t.columns.len);
    for (t.columns, 0..) |*c, k| {
        if (c.type.kind != .varchar) continue;
        c.forget(gpa);
        var plain = c.texts != null;
        var count: usize = 0;
        for (workers) |*w| {
            plain = plain or w.texts[k].plain;
            count += w.dictionaries[k].count() + w.texts[k].items.items.len;
        }
        plain = plain or (count > options.plain_from and count > (rows - t.rows) / 2);
        if (!plain) {
            for (maps, workers) |of_worker, *w| {
                const codes = try arena.alloc(i64, w.dictionaries[k].count());
                for (codes, w.dictionaries[k].keys()) |*code, key| code.* = try table.intern(&c.dictionary, gpa, key);
                of_worker[k] = .{ .codes = codes };
            }
            continue;
        }
        const old = c.allTexts();
        const all = try gpa.alloc([]const u8, old.len + count);
        errdefer gpa.free(all);
        var at = old.len;
        const jobs = try arena.alloc(Gather, workers.len);
        for (jobs, maps, workers) |*job, of_worker, *w| {
            const n = w.dictionaries[k].count() + w.texts[k].items.items.len;
            of_worker[k] = .{ .first = if (n == 0) 0 else at };
            job.* = .{ .gpa = gpa, .to = all[at..][0..n], .dictionary = &w.dictionaries[k], .texts = &w.texts[k] };
            at += n;
        }
        options.pool.parallel(Gather, jobs, Gather.run);
        for (jobs) |j| if (j.failed) return error.OutOfMemory;
        for (workers) |*w| try c.heap.take(gpa, &w.texts[k].heap);
        @memcpy(all[0..old.len], old);
        if (c.texts) |before| gpa.free(before);
        c.texts = all;
    }

    const merged = try arena.alloc(Piece, t.columns.len);
    var done: usize = 0;
    errdefer for (merged[0..done]) |m| m.values.free(gpa);
    for (merged, t.columns, 0..) |*m, c, k| {
        m.min = if (t.rows > 0) c.min else std.math.maxInt(i64);
        m.max = if (t.rows > 0) c.max else std.math.minInt(i64);
        if (c.type.kind == .varchar) {
            m.min = 0;
            m.max = @intCast(c.allTexts().len -| 1);
        } else for (blocks) |b| if (b.rows > 0) {
            m.min = @min(m.min, b.pieces[k].min);
            m.max = @max(m.max, b.pieces[k].max);
        };
        m.values = try .alloc(gpa, rows, m.min, m.max);
        done += 1;
    }

    const valid = try arena.alloc(?[]u64, t.columns.len);
    @memset(valid, null);
    errdefer for (valid) |v| if (v) |bits| gpa.free(bits);
    for (valid, t.columns, 0..) |*v, c, k| {
        const any = c.valid != null or for (blocks) |b| {
            if (b.rows > 0 and b.pieces[k].nulls.len > 0) break true;
        } else false;
        if (!any) continue;
        const bits = try gpa.alloc(u64, table.bitWords(rows));
        v.* = bits;
        @memset(bits, std.math.maxInt(u64));
        if (c.valid) |old| {
            @memcpy(bits[0..old.len], old);
            if (t.rows % 64 != 0) bits[old.len - 1] |= ~@as(u64, 0) << @intCast(t.rows % 64);
        }
        for (blocks) |b| if (b.rows > 0) for (b.pieces[k].nulls) |row| table.clearBit(bits, b.first_row + row);
    }

    var merge: Merge = .{ .blocks = blocks, .maps = maps, .table = t, .merged = merged };
    const mergers = try arena.alloc(*Merge, workers.len);
    @memset(mergers, &merge);
    for (merged, t.columns) |m, c| if (t.rows > 0) m.values.copyFrom(0, c.values);
    options.pool.parallel(*Merge, mergers, Merge.run);
    for (merged, t.columns, valid) |m, *c, v| {
        if (c.valid) |old| gpa.free(old);
        c.valid = v;
        c.values.free(gpa);
        c.values = m.values;
        c.min = m.min;
        c.max = m.max;
    }
    t.rows = rows;
}

/// Collects the strings of one worker.
const Gather = struct {
    gpa: Allocator,
    to: [][]const u8,
    dictionary: *const table.Dictionary,
    texts: *Worker.Texts,
    failed: bool = false,

    fn run(g: *Gather) void {
        const keys = g.dictionary.keys();
        for (g.to[0..keys.len], keys) |*to, key| to.* = g.texts.heap.add(g.gpa, key) catch {
            g.failed = true;
            return;
        };
        @memcpy(g.to[keys.len..], g.texts.items.items);
    }
};

const Merge = struct {
    const Map = union(enum) { codes: []const i64, first: usize };

    blocks: []const Block,
    maps: []const []const Map,
    table: *const Table,
    merged: []const Piece,
    next: std.atomic.Value(usize) = .init(0),

    fn run(shared: **Merge) void {
        const m = shared.*;
        while (true) {
            const i = m.next.fetchAdd(1, .monotonic);
            if (i >= m.blocks.len) return;
            const b = m.blocks[i];
            if (b.rows == 0) continue;
            for (m.merged, m.table.columns, b.pieces, m.maps[b.worker]) |to, c, piece, map| {
                if (c.type.kind != .varchar) {
                    to.values.copyFrom(b.first_row, piece.values);
                } else switch (to.values) {
                    inline else => |out| switch (piece.values) {
                        inline else => |codes| switch (map) {
                            .first => |first| for (out[b.first_row..][0..b.rows], codes) |*o, code| {
                                o.* = @intCast(@as(i64, code) + @as(i64, @intCast(first)));
                            },
                            // A column of nothing but NULLs has no strings.
                            .codes => |new| for (out[b.first_row..][0..b.rows], codes) |*o, code| {
                                o.* = if (new.len == 0) 0 else @intCast(new[@intCast(code)]);
                            },
                        },
                    },
                }
            }
        }
    }
};

fn countLines(source: Source, end: usize, buffer: *std.ArrayList(u8), gpa: Allocator) Error!usize {
    var lines: usize = 0;
    var at: usize = 0;
    while (at < end) {
        buffer.clearRetainingCapacity();
        const part = try buffer.addManyAsSlice(gpa, @min(end - at, 1 << 16));
        try source.read(at, part);
        lines += std.mem.count(u8, part, "\n");
        at += part.len;
    }
    return lines;
}
