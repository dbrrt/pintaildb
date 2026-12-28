//! What the values of JSON files look like, and which types they get.
//!
//! A shape collects all values that stand at one place of the rows: a column, the elements of its
//! lists, a field of its objects. A form is what a shape turns into, and says how to read a value.
//! The rules are those of DuckDB.
const std = @import("std");
const json = @import("json.zig");
const list = @import("list.zig");
const table = @import("table.zig");
const boxed = @import("boxed.zig");
const functions = @import("function.zig");
const Allocator = std.mem.Allocator;
const Cell = boxed.Cell;
const Type = table.Type;

/// What a query says about JSON files.
pub const Options = struct {
    layout: Layout = .auto,
    /// Whether the members of objects are columns. Null if that depends on the rows.
    records: ?bool = null,
    /// Values that are this deep inside of others stay JSON.
    max_depth: usize = std.math.maxInt(usize),
    /// How many rows of each file say what the types are, and of how many files.
    sample: usize = 20_480,
    sample_files: usize = 32,
    /// Whether values that do not fit are NULL.
    lenient: bool = false,
    date_format: ?[]const u8 = null,
    time_format: ?[]const u8 = null,
    /// Objects are maps if their names are in less than this part of them,
    rare: f64 = 0.1,
    /// or if they have at least this many names, whose values are alike.
    many: usize = 200,
    /// Whether texts such as "5" are numbers.
    integers: bool = false,
    /// Whether the rows say what the columns are, if the query does not.
    detects: bool = true,

    /// One array with all rows, a row in each line, or values behind each other.
    pub const Layout = enum { auto, array, lines, values };

    /// Null if there is no such option. `Bad` if it cannot have this value.
    pub fn set(o: *Options, arena: Allocator, name: []const u8, value: anytype) error{ Bad, OutOfMemory }!?void {
        const is = std.ascii.eqlIgnoreCase;
        const names = enum { format, records, maximum_depth, sample_size, maximum_sample_files, ignore_errors, dateformat, date_format, timestampformat, timestamp_format, compression, maximum_object_size, field_appearance_threshold, map_inference_threshold, convert_strings_to_integers, auto_detect };
        switch (std.meta.stringToEnum(names, try std.ascii.allocLowerString(arena, name)) orelse return null) {
            .format => {
                const text = try textOf(value);
                o.layout = for ([_]struct { []const u8, Layout }{ .{ "auto", .auto }, .{ "array", .array }, .{ "newline_delimited", .lines }, .{ "nd", .lines }, .{ "unstructured", .values } }) |x| {
                    if (is(x[0], text)) break x[1];
                } else return error.Bad;
            },
            .records => o.records = if (value == .text and is(value.text, "auto")) null else if (value == .text and (is(value.text, "true") or is(value.text, "false"))) is(value.text, "true") else try truthOf(value),
            // A negative depth has no end.
            .maximum_depth => o.max_depth = std.math.cast(usize, try numberOf(value)) orelse std.math.maxInt(usize),
            .sample_size => o.sample = try countOf(value),
            .maximum_sample_files => o.sample_files = try countOf(value),
            .ignore_errors => o.lenient = try truthOf(value),
            .dateformat, .date_format => o.date_format = try formatOf(value),
            .timestampformat, .timestamp_format => o.time_format = try formatOf(value),
            // The file shows it.
            .compression => for ([_][]const u8{ "auto", "auto_detect", "infer", "gzip", "zstd", "none", "uncompressed" }) |x| {
                if (is(x, try textOf(value))) break;
            } else return error.Bad,
            // There is no buffer that a row has to fit into.
            .maximum_object_size => if (try numberOf(value) < 0) return error.Bad,
            .field_appearance_threshold => {
                o.rare = if (value == .fraction) value.fraction else @floatFromInt(try numberOf(value));
                if (!(o.rare >= 0 and o.rare <= 1)) return error.Bad;
            },
            .map_inference_threshold => o.many = std.math.cast(usize, try numberOf(value)) orelse std.math.maxInt(usize),
            .convert_strings_to_integers => o.integers = try truthOf(value),
            .auto_detect => o.detects = try truthOf(value),
        }
        return {};
    }

    fn textOf(value: anytype) error{Bad}![]const u8 {
        return if (value == .text) value.text else error.Bad;
    }

    fn truthOf(value: anytype) error{Bad}!bool {
        return switch (value) {
            .truth => |v| v,
            .number => |n| n != 0,
            else => error.Bad,
        };
    }

    fn numberOf(value: anytype) error{Bad}!i64 {
        return switch (value) {
            .number => |n| std.math.cast(i64, n) orelse error.Bad,
            .negative => |n| -(std.math.cast(i64, n) orelse return error.Bad),
            else => error.Bad,
        };
    }

    /// A number above 0, or -1 for all.
    fn countOf(value: anytype) error{Bad}!usize {
        const n = try numberOf(value);
        return if (n == -1) std.math.maxInt(usize) else if (n > 0) @intCast(n) else error.Bad;
    }

    /// Only what `parseTime` knows, so that it never finds a mistake later.
    fn formatOf(value: anytype) error{Bad}![]const u8 {
        const text = try textOf(value);
        var i: usize = 0;
        while (i < text.len) : (i += 1) {
            if (text[i] != '%') continue;
            i += 1;
            if (i < text.len and text[i] == '-') i += 1;
            if (i >= text.len or std.mem.indexOfScalar(u8, "YymdHIMSjfgbBaAp%", text[i]) == null) return error.Bad;
        }
        return text;
    }
};

// --- Texts that are times and others

/// In the order in which they are tried.
const date_formats = [_][]const u8{ "%y-%m-%d", "%Y-%m-%d", "%d-%m-%y", "%d-%m-%Y", "%m-%d-%y", "%m-%d-%Y" };
const time_formats = [_][]const u8{
    "%y-%m-%d %H:%M:%S",    "%Y-%m-%d %H:%M:%S",    "%d-%m-%y %H:%M:%S",    "%d-%m-%Y %H:%M:%S",
    "%m-%d-%y %I:%M:%S %p", "%m-%d-%Y %I:%M:%S %p", "%Y-%m-%d %H:%M:%S.%f", "%Y-%m-%dT%H:%M:%S",
};

fn formatsOf(given: *const ?[]const u8, usual: []const []const u8) []const []const u8 {
    return if (given.*) |*one| one[0..1] else usual;
}

fn momentOf(arena: Allocator, text: []const u8, format: []const u8) Allocator.Error!?i64 {
    var c: functions.Context = .{ .arena = arena, .keep = arena };
    return functions.parseTime(&c, text, format, null) catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.Refused => null, // the formats were looked at before
    };
}

/// The types that all texts of a shape can have.
const Fits = packed struct {
    clock: bool = true,
    dates: u8 = 0xff,
    times: u8 = 0xff,
    zoned: bool = true,
    uuid: bool = true,
    integer: bool = true,

    const none: Fits = .{ .clock = false, .dates = 0, .times = 0, .zoned = false, .uuid = false, .integer = false };

    fn any(f: Fits) bool {
        return !std.meta.eql(f, none);
    }

    fn both(a: Fits, b: Fits) Fits {
        const Bits = @typeInfo(Fits).@"struct".backing_integer.?;
        return @bitCast(@as(Bits, @bitCast(a)) & @as(Bits, @bitCast(b)));
    }

    fn of(arena: Allocator, given: []const u8, o: *const Options, before: Fits) Allocator.Error!Fits {
        var f: Fits = .none;
        const text = std.mem.trim(u8, given, " \t\r\n");
        if (text.len == 0) return f;
        f.uuid = before.uuid and isUuid(text);
        if (o.integers and before.integer) f.integer = isInteger(text) and (std.fmt.parseInt(i64, text, 10) catch null) != null;
        if (before.dates != 0 and o.date_format == null and std.ascii.eqlIgnoreCase(text, "epoch")) f.dates = 0xff;
        if (!std.ascii.isDigit(text[0]) and o.date_format == null and o.time_format == null) return f;
        // 1:2 is no time.
        if (before.clock) f.clock = table.parseClock(text, false) != null and (text.len == 5 or std.mem.count(u8, text, ":") == 2);
        for (formatsOf(&o.date_format, &date_formats), 0..) |format, i| {
            if (before.dates >> @intCast(i) & 1 != 0 and try momentOf(arena, text, format) != null) f.dates |= @as(u8, 1) << @intCast(i);
        }
        for (formatsOf(&o.time_format, &time_formats), 0..) |format, i| {
            if (before.times >> @intCast(i) & 1 != 0 and try momentOf(arena, text, format) != null) f.times |= @as(u8, 1) << @intCast(i);
        }
        if (before.zoned and text.len > 11) {
            const offset = text[text.len - 1] == 'Z' or std.mem.indexOfAny(u8, text[11..], "+-") != null;
            f.zoned = offset and table.parseValue(text, @import("zone.zig").utc.typeOf()) != null;
        }
        return f;
    }

    fn typeOf(f: Fits, zone: Type) Type {
        if (f.clock) return .{ .kind = .time };
        if (f.dates != 0) return .{ .kind = .date };
        if (f.times != 0) return .{ .kind = .timestamp };
        if (f.zoned) return zone;
        if (f.integer) return .{ .kind = .bigint };
        return .{ .kind = .varchar, .form = if (f.uuid) .uuid else .text };
    }
};

fn isUuid(text: []const u8) bool {
    if (text.len != 36) return false;
    for (text, 0..) |c, i| if (i == 8 or i == 13 or i == 18 or i == 23) {
        if (c != '-') return false;
    } else if (!std.ascii.isHex(c)) return false;
    return true;
}

fn isInteger(text: []const u8) bool {
    const digits = text[@intFromBool(text.len > 0 and (text[0] == '-' or text[0] == '+'))..];
    for (digits) |c| if (!std.ascii.isDigit(c)) return false;
    return digits.len > 0;
}

// --- Shapes

pub const Shape = struct {
    /// How many values there are, and how many of them are null.
    count: usize = 0,
    nulls: usize = 0,
    objects: usize = 0,
    truths: bool = false,
    integers: bool = false,
    /// Integers that need all of 64 bits without a sign.
    large: bool = false,
    doubles: bool = false,
    texts: bool = false,
    fits: Fits = .{},
    /// What is in the arrays.
    elements: ?*Shape = null,
    /// In the order in which they appear.
    fields: std.StringArrayHashMapUnmanaged(Shape) = .empty,

    /// Looks at the value at `at`, which `json.skip` has checked, and moves behind it.
    pub fn add(s: *Shape, arena: Allocator, o: *const Options, text: []const u8, at: *usize, depth: usize) Allocator.Error!void {
        s.count += 1;
        const from = at.*;
        // What is so deep is JSON anyway.
        if (depth >= o.max_depth) {
            at.* = json.skip(text, from) catch text.len;
            return;
        }
        switch (text[from]) {
            '{' => {
                s.objects += 1;
                var members: json.Walk = .{ .text = text, .at = at };
                var i: usize = 0;
                while (members.next()) : (i += 1) {
                    const name = try json.unescape(arena, members.key);
                    // Objects usually have the same members in the same order.
                    const known = s.fields.keys();
                    const field = if (i < known.len and std.mem.eql(u8, known[i], name)) &s.fields.values()[i] else field: {
                        const found = try s.fields.getOrPut(arena, name);
                        if (!found.found_existing) found.value_ptr.* = .{};
                        break :field found.value_ptr;
                    };
                    try field.add(arena, o, text, at, depth + 1);
                }
            },
            '[' => {
                const elements = s.elements orelse new: {
                    const new = try arena.create(Shape);
                    new.* = .{};
                    s.elements = new;
                    break :new new;
                };
                var members: json.Walk = .{ .text = text, .at = at };
                while (members.next()) try elements.add(arena, o, text, at, depth + 1);
            },
            else => {
                at.* = json.skip(text, from) catch text.len;
                const word = text[from..at.*];
                switch (json.kindOf(word)) {
                    .null => s.nulls += 1,
                    .boolean => s.truths = true,
                    .double => s.doubles = true,
                    .int => if ((std.fmt.parseInt(i64, word, 10) catch null) != null) {
                        s.integers = true;
                    } else if ((std.fmt.parseInt(u64, word, 10) catch null) != null) {
                        s.large = true;
                    } else {
                        s.doubles = true;
                    },
                    .text => {
                        s.texts = true;
                        if (s.fits.any()) s.fits = s.fits.both(try .of(arena, try json.unescape(arena, word), o, s.fits));
                    },
                    .object, .array => unreachable,
                }
            },
        }
    }

    /// Adds all values of another one. `left` is how much work may still be done.
    fn merge(s: *Shape, arena: Allocator, other: *const Shape, left: *usize) Allocator.Error!void {
        left.* -|= 1;
        s.count += other.count;
        s.nulls += other.nulls;
        s.objects += other.objects;
        inline for (.{ "truths", "integers", "large", "doubles", "texts" }) |name| @field(s, name) = @field(s, name) or @field(other, name);
        s.fits = s.fits.both(other.fits);
        if (other.elements) |elements| {
            if (s.elements == null) {
                s.elements = try arena.create(Shape);
                s.elements.?.* = .{};
            }
            try s.elements.?.merge(arena, elements, left);
        }
        for (other.fields.keys(), other.fields.values()) |name, *field| {
            const found = try s.fields.getOrPut(arena, name);
            if (!found.found_existing) found.value_ptr.* = .{};
            try found.value_ptr.merge(arena, field, left);
        }
    }

    fn merged(s: *const Shape, arena: Allocator, left: *usize) Allocator.Error!Shape {
        var all: Shape = .{};
        for (s.fields.values()) |*field| try all.merge(arena, field, left);
        return all;
    }
};

// --- Forms

/// Said about a file, with `problem` for what is wrong.
pub const Error = error{ OutOfMemory, Misfit };

/// How the values at one place are read.
pub const Form = struct {
    type: Type,
    /// Whether the value stays as it is in the file.
    whole: bool = false,
    /// Of the elements of a list, the fields of a struct, or the values of a map.
    inner: []const Form = &.{},

    const any: Form = .{ .type = .{ .kind = .varchar, .form = .json }, .whole = true };

    pub fn of(arena: Allocator, t: Type) Allocator.Error!Form {
        if (t.kind != .varchar) return .{ .type = t };
        const parts = t.parts orelse return .{ .type = t };
        const types: []const Type = switch (t.form) {
            .list, .record => parts.types,
            .map => parts.types[0].parts.?.types[1..],
            else => return .{ .type = t },
        };
        const inner = try arena.alloc(Form, types.len);
        for (inner, types) |*to, x| to.* = try .of(arena, x);
        return .{ .type = t, .inner = inner };
    }

    fn same(a: *const Form, b: *const Form) bool {
        if (a.whole != b.whole or !a.type.same(b.type)) return false;
        for (a.inner, b.inner) |*x, *y| if (!x.same(y)) return false;
        return true;
    }
};

pub const Maker = struct {
    arena: Allocator,
    options: *const Options,
    /// The type of times that have a zone.
    zone: Type,
    problem: []const u8 = "",
    /// Maps are looked for until this is used up. Only strange files have that many names.
    left: usize = 1 << 22,

    pub fn formOf(m: *Maker, s: *const Shape, depth: usize) Error!Form {
        if (depth >= m.options.max_depth) return .any;
        const numbers = s.integers or s.large or s.doubles;
        const kinds = @as(usize, @intFromBool(numbers)) + @intFromBool(s.truths) + @intFromBool(s.texts) + @intFromBool(s.elements != null) + @intFromBool(s.objects > 0);
        if (kinds == 0) return if (s.nulls > 0) .{ .type = .unknown } else .any;
        if (kinds > 1) return .any;
        if (numbers) return .{ .type = if (s.doubles) .{ .kind = .double } else if (s.large) .huge else .{ .kind = .bigint } };
        if (s.truths) return .{ .type = .{ .kind = .boolean } };
        if (s.texts) {
            var fits = s.fits;
            if (!m.options.integers) fits.integer = false;
            return .{ .type = fits.typeOf(m.zone) };
        }
        if (s.elements) |elements| {
            const inner = try m.formOf(elements, depth + 1);
            return .{ .type = try list.listOf(m.arena, inner.type), .inner = try m.arena.dupe(Form, &.{inner}) };
        }
        return m.objectOf(s, depth);
    }

    /// What the members of objects are: always the same ones, or the entries of maps.
    pub const Members = union(enum) { fields: []const Form, map: Form };

    pub fn membersOf(m: *Maker, s: *const Shape, depth: usize) Error!Members {
        const names = s.fields.keys();
        if (names.len == 0) return .{ .map = .any };
        var all: f64 = 0;
        for (s.fields.values()) |*field| all += @as(f64, @floatFromInt(field.count)) / @as(f64, @floatFromInt(s.objects));
        // A field without a name cannot be used.
        const unnamed = for (names) |name| {
            if (name.len == 0) break true;
        } else false;
        if (unnamed or all / @as(f64, @floatFromInt(names.len)) < m.options.rare) {
            const together = try s.merged(m.arena, &m.left);
            return .{ .map = try m.formOf(&together, depth + 1) };
        }
        const fields = try m.arena.alloc(Form, names.len);
        for (fields, s.fields.values()) |*to, *field| to.* = try m.formOf(field, depth + 1);
        if (names.len >= m.options.many and m.left > 0) {
            const together = try s.merged(m.arena, &m.left);
            const value = try m.formOf(&together, depth + 1);
            var alike: f64 = 0;
            for (fields) |*field| {
                const one = likeness(&value, field, m.options.max_depth, depth + 1);
                if (one < 0) {
                    alike = -1;
                    break;
                }
                alike += one;
            }
            if (alike / @as(f64, @floatFromInt(fields.len)) >= 0.8) return .{ .map = value };
        }
        return .{ .fields = fields };
    }

    fn objectOf(m: *Maker, s: *const Shape, depth: usize) Error!Form {
        const fields = switch (try m.membersOf(s, depth)) {
            .map => |value| return .{ .type = try list.mapOf(m.arena, .{ .kind = .varchar }, value.type), .inner = try m.arena.dupe(Form, &.{value}) },
            .fields => |fields| fields,
        };
        const names = s.fields.keys();
        var known: std.StringHashMapUnmanaged([]const u8) = .empty;
        for (names) |name| {
            const other = try known.getOrPut(m.arena, try std.ascii.allocLowerString(m.arena, name));
            if (other.found_existing) {
                m.problem = try std.fmt.allocPrint(m.arena, "an object has the names {s} and {s}, which are the same for SQL. maximum_depth leaves it as text", .{ other.value_ptr.*, name });
                return error.Misfit;
            }
            other.value_ptr.* = name;
        }
        const types = try m.arena.alloc(Type, fields.len);
        for (types, fields) |*t, f| t.* = f.type;
        return .{ .type = try list.recordOf(m.arena, names, types), .inner = fields };
    }
};

/// How much of the common form of some values one of them has, from 0 to 1. Negative if they have
/// nothing to do with each other.
fn likeness(all: *const Form, one: *const Form, max_depth: usize, depth: usize) f64 {
    if (depth >= max_depth or all.type.isUnknown() or one.type.isUnknown()) return 1;
    if (all.whole and !one.whole) return -1;
    if (one.whole or all.same(one)) return 1;
    if (all.type.is(.list) and one.type.is(.list)) return likeness(&all.inner[0], &one.inner[0], max_depth, depth + 1);
    const maps = [2]bool{ all.type.is(.map), one.type.is(.map) };
    if (maps[0] and maps[1]) return likeness(&all.inner[0], &one.inner[0], max_depth, depth + 1);
    var sum: f64 = 0;
    if (maps[0] or maps[1]) {
        const record = if (maps[0]) one else all;
        for (record.inner) |*field| {
            const v = if (maps[0]) likeness(&all.inner[0], field, max_depth, depth + 1) else likeness(field, &one.inner[0], max_depth, depth + 1);
            if (v < 0) return v;
            sum += v;
        }
        return sum / @as(f64, @floatFromInt(record.inner.len));
    }
    if (!all.type.is(.record) or !one.type.is(.record)) return 1;
    const names = all.type.parts.?.names;
    for (one.type.parts.?.names, one.inner) |name, *field| {
        const at = for (names, 0..) |n, i| {
            if (std.mem.eql(u8, n, name)) break i;
        } else return -1;
        const v = likeness(&all.inner[at], field, max_depth, depth + 1);
        if (v < 0) return v;
        sum += v;
    }
    return sum / @as(f64, @floatFromInt(names.len));
}

// --- Values

pub const Reader = struct {
    /// For values, until the caller has copied them.
    arena: Allocator,
    options: *const Options,
    /// Whether members that a struct does not have are a mistake.
    strict: bool,
    /// Why a value does not fit. It is on `arena` too.
    problem: []const u8 = "",

    pub fn refuse(r: *Reader, text: []const u8, what: []const u8) Error {
        // The start of a long value is enough, up to the end of a letter.
        var n = @min(text.len, 60);
        while (n > 0 and n < text.len and text[n] & 0xc0 == 0x80) n -= 1;
        r.problem = try std.fmt.allocPrint(r.arena, "{s}{s} {s}", .{ text[0..n], if (n < text.len) "..." else "", what });
        return error.Misfit;
    }

    /// The value at `at`, which `json.skip` has checked. Moves behind it.
    pub fn value(r: *Reader, f: *const Form, text: []const u8, at: *usize) Error!Cell {
        const from = at.*;
        return r.inner(f, text, at) catch |e| {
            if (e != error.Misfit or !r.options.lenient) return e;
            at.* = json.skip(text, from) catch text.len;
            return .null;
        };
    }

    fn inner(r: *Reader, f: *const Form, text: []const u8, at: *usize) Error!Cell {
        const from = at.*;
        const nested = f.type.is(.list) or f.type.is(.record) or f.type.is(.map);
        if (!nested) {
            at.* = json.skip(text, from) catch text.len;
            return r.scalar(f, text[from..at.*]);
        }
        const open: u8 = if (f.type.is(.list)) '[' else '{';
        if (text[from] != open) {
            at.* = json.skip(text, from) catch text.len;
            const word = text[from..at.*];
            return if (json.kindOf(word) == .null) .null else r.refuse(word, if (open == '[') "is no array" else "is no object");
        }
        var members: json.Walk = .{ .text = text, .at = at };
        var out: std.ArrayList(u8) = .empty;
        const parts = f.type.parts.?;
        if (f.type.is(.list)) {
            while (members.next()) try boxed.append(r.arena, &out, parts.types[0], try r.value(&f.inner[0], text, at));
            try boxed.finish(r.arena, &out);
            return .{ .bytes = out.items };
        }
        if (f.type.is(.map)) {
            const pair_type = parts.types[0];
            const key_type = pair_type.parts.?.types[0];
            var known: std.StringHashMapUnmanaged(void) = .empty;
            while (members.next()) {
                const name = try json.unescape(r.arena, members.key);
                const key = try boxed.cast(r.arena, .{ .kind = .varchar }, key_type, .{ .bytes = name }) orelse return r.refuse(name, try std.fmt.allocPrint(r.arena, "is no {s}", .{try key_type.name(r.arena)}));
                if ((try known.getOrPut(r.arena, name)).found_existing) {
                    if (!r.options.lenient) return r.refuse(name, "is twice in an object that is a map");
                    at.* = json.skip(text, at.*) catch text.len;
                    continue;
                }
                var pair: std.ArrayList(u8) = .empty;
                try boxed.append(r.arena, &pair, key_type, key);
                try boxed.append(r.arena, &pair, pair_type.parts.?.types[1], try r.value(&f.inner[0], text, at));
                try boxed.append(r.arena, &out, pair_type, .{ .bytes = pair.items });
            }
            try boxed.finish(r.arena, &out);
            return .{ .bytes = out.items };
        }
        const cells = try r.arena.alloc(?Cell, f.inner.len);
        @memset(cells, null);
        var hint: usize = 0;
        while (members.next()) {
            const k = try r.place(parts.names, &hint, members.key) orelse {
                at.* = json.skip(text, at.*) catch text.len;
                continue;
            };
            if (cells[k] != null) {
                if (!r.options.lenient) return r.refuse(members.key, "is twice in an object");
                at.* = json.skip(text, at.*) catch text.len;
                continue;
            }
            cells[k] = try r.value(&f.inner[k], text, at);
        }
        for (cells, parts.types) |cell, t| try boxed.append(r.arena, &out, t, cell orelse .null);
        return .{ .bytes = out.items };
    }

    /// Which of the names a key in quotes is. Objects usually have them in the same order, so the
    /// search starts at `next`.
    pub fn place(r: *Reader, names: []const []const u8, next: *usize, key: []const u8) Error!?usize {
        const name = try json.unescape(r.arena, key);
        for (0..names.len) |i| {
            const k = if (next.* + i < names.len) next.* + i else next.* + i - names.len;
            if (!std.mem.eql(u8, names[k], name)) continue;
            next.* = if (k + 1 < names.len) k + 1 else 0;
            return k;
        }
        if (r.strict and !r.options.lenient) return r.refuse(key, "is a name that the rows before did not have");
        return null;
    }

    fn scalar(r: *Reader, f: *const Form, word: []const u8) Error!Cell {
        const t = f.type;
        const kind = json.kindOf(word);
        if (kind == .null) return .null;
        if (f.whole) return .{ .bytes = try json.compact(r.arena, word) };
        if (t.isText()) return .{ .bytes = (try json.plain(r.arena, word)).? };
        const found: ?Cell = switch (kind) {
            .null => unreachable,
            .object, .array => null,
            .text => try r.string(t, try json.unescape(r.arena, word)),
            .boolean => switch (t.kind) {
                .boolean => .{ .int = @intFromBool(word[0] == 't') },
                .bigint, .decimal, .double => if (t.isUnknown()) null else try boxed.cast(r.arena, .{ .kind = .boolean }, t, .{ .int = @intFromBool(word[0] == 't') }),
                .varchar => if (t.form == .wide) try boxed.cast(r.arena, .{ .kind = .boolean }, t, .{ .int = @intFromBool(word[0] == 't') }) else null,
                else => null,
            },
            .int, .double => try r.number(t, word, kind == .int),
        };
        return found orelse r.refuse(word, if (t.isUnknown()) "comes after rows that had only null there" else try std.fmt.allocPrint(r.arena, "is no {s}", .{try t.name(r.arena)}));
    }

    fn number(r: *Reader, t: Type, word: []const u8, whole: bool) Allocator.Error!?Cell {
        const varchar: Type = .{ .kind = .varchar };
        switch (t.kind) {
            .bigint => {
                if (t.isUnknown()) return null;
                if (whole) {
                    const v = std.fmt.parseInt(i64, word, 10) catch return null;
                    return if (v >= t.range()[0] and v <= t.range()[1]) .{ .int = v } else null;
                }
            },
            .double => return .{ .int = table.parseRounded(std.fmt.parseFloat(f64, word) catch return null, t) },
            .decimal => return boxed.cast(r.arena, varchar, t, .{ .bytes = word }),
            .boolean => {},
            .varchar => if (t.form == .blob) return .{ .bytes = word } else if (t.form != .wide) return null else if (whole or t.scale > 0) return boxed.cast(r.arena, varchar, t, .{ .bytes = word }),
            else => return null,
        }
        return boxed.cast(r.arena, .{ .kind = .double }, t, .{ .int = @bitCast(std.fmt.parseFloat(f64, word) catch return null) });
    }

    fn string(r: *Reader, t: Type, given: []const u8) Allocator.Error!?Cell {
        const o = r.options;
        const usual = given.len == 10 or given.len == 19;
        switch (t.kind) {
            .bigint => if (t.isUnknown() or !isInteger(std.mem.trim(u8, given, " \t\r\n"))) return null,
            .date => {
                if (o.date_format == null and usual) if (table.parseDate(given)) |day| return .{ .int = day };
                for (formatsOf(&o.date_format, &date_formats)) |format| if (try momentOf(r.arena, given, format)) |v| return .{ .int = @divFloor(v, table.day_micros) };
                if (o.date_format != null) return null;
            },
            .timestamp => if (!t.isZoned()) {
                if (o.time_format == null and usual) if (table.parseTimestamp(given)) |v| return .{ .int = v };
                for (formatsOf(&o.time_format, &time_formats)) |format| if (try momentOf(r.arena, given, format)) |v| return .{ .int = v };
                if (o.time_format != null) return null;
            },
            else => {},
        }
        return boxed.cast(r.arena, .{ .kind = .varchar }, t, .{ .bytes = given });
    }
};

const testing = std.testing;

/// The type of some rows, and the rows as text.
fn expectForm(rows: []const []const u8, o: Options, name: []const u8, values: []const []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var s: Shape = .{};
    for (rows) |row| {
        var at: usize = 0;
        try s.add(arena, &o, row, &at, 0);
        try testing.expectEqual(row.len, at);
    }
    var m: Maker = .{ .arena = arena, .options = &o, .zone = @import("zone.zig").utc.typeOf() };
    const f = try m.formOf(&s, 0);
    try testing.expectEqualStrings(name, if (f.whole) "JSON" else try f.type.name(arena));
    var r: Reader = .{ .arena = arena, .options = &o, .strict = true };
    for (rows, values) |row, expected| {
        var at: usize = 0;
        const cell = try r.value(&f, row, &at);
        try testing.expectEqual(row.len, at);
        var out: std.Io.Writer.Allocating = .init(arena);
        try boxed.printCell(arena, &out.writer, f.type, cell);
        try testing.expectEqualStrings(expected, out.written());
    }
}

test Shape {
    try expectForm(&.{ "{\"b\":1}", "{\"c\":\"x\",\"b\":2.5}", "null" }, .{}, "STRUCT(b DOUBLE, c VARCHAR)", &.{ "{'b': 1.0, 'c': NULL}", "{'b': 2.5, 'c': x}", "NULL" });
    try expectForm(&.{ "[1,null]", "[]", "[18446744073709551615]" }, .{}, "HUGEINT[]", &.{ "[1, NULL]", "[]", "[18446744073709551615]" });
    try expectForm(&.{ "[{\"x\":[1]}]", "[{\"y\":true}, null]" }, .{}, "STRUCT(x BIGINT[], y BOOLEAN)[]", &.{ "[{'x': [1], 'y': NULL}]", "[{'x': NULL, 'y': true}, NULL]" });
    try expectForm(&.{ "[1]", "{\"a\": 1.50}" }, .{}, "JSON", &.{ "[1]", "{\"a\":1.5}" });
    try expectForm(&.{ "{\"b\":1}", "{\"b\":\"x\"}" }, .{}, "STRUCT(b JSON)", &.{ "{'b': 1}", "{'b': '\"x\"'}" });
    try expectForm(&.{ "\"12:30\"", "\"1:02:03.5\"" }, .{}, "TIME", &.{ "12:30:00", "01:02:03.5" });
    try expectForm(&.{ "\"01-02-2024\"", "\"25-01-2024\"" }, .{}, "DATE", &.{ "2024-02-01", "2024-01-25" });
    try expectForm(&.{ "\"2024-01-01\"", "\"2024-01-01 10:00:00\"" }, .{}, "VARCHAR", &.{ "2024-01-01", "2024-01-01 10:00:00" });
    try expectForm(&.{"\"2024-01-01T10:00:00+02:00\""}, .{}, "TIMESTAMP WITH TIME ZONE", &.{"2024-01-01 08:00:00+00"});
    try expectForm(&.{"\"A0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11\""}, .{}, "UUID", &.{"a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11"});
    try expectForm(&.{ "{}", "{\"a\":{\"b\":1}}" }, .{ .max_depth = 2 }, "STRUCT(a STRUCT(b JSON))", &.{ "{'a': NULL}", "{'a': {'b': 1}}" });
    try expectForm(&.{ "{\"a\":1}", "{\"b\":2}" }, .{ .rare = 0.6 }, "MAP(VARCHAR, BIGINT)", &.{ "{a=1}", "{b=2}" });
    try expectForm(&.{"{\"a\":{\"x\":1,\"y\":1},\"b\":{\"x\":1,\"y\":2}}"}, .{ .many = 2 }, "MAP(VARCHAR, MAP(VARCHAR, BIGINT))", &.{"{a={x=1, y=1}, b={x=1, y=2}}"});
    try expectForm(&.{"{\"a\":1,\"b\":\"x\"}"}, .{ .many = 2 }, "STRUCT(a BIGINT, b VARCHAR)", &.{"{'a': 1, 'b': x}"});
    try expectForm(&.{ "\" 5\"", "\"-7\"" }, .{ .integers = true }, "BIGINT", &.{ "5", "-7" });
}

test "values that do not fit" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const small = try list.recordOf(arena, &.{ "a", "b" }, &.{ .{ .kind = .bigint, .bits = 8 }, try list.listOf(arena, .{ .kind = .date }) });
    const f: Form = try .of(arena, small);
    for ([_][2][]const u8{
        .{ "{\"a\":300,\"b\":[\"2024-01-01\",\"x\"]}", "{'a': NULL, 'b': [2024-01-01, NULL]}" },
        .{ "{\"a\":1,\"a\":2,\"c\":[1,{}]}", "{'a': 1, 'b': NULL}" },
        .{ "{\"b\":{\"x\":1},\"a\":true}", "{'a': 1, 'b': NULL}" },
        .{ "[1]", "NULL" },
    }) |c| for ([_]bool{ false, true }) |lenient| {
        const o: Options = .{ .lenient = lenient };
        var r: Reader = .{ .arena = arena, .options = &o, .strict = true };
        var at: usize = 0;
        const got = r.value(&f, c[0], &at);
        if (!lenient) {
            try testing.expectError(error.Misfit, got);
            try testing.expect(r.problem.len > 0);
            continue;
        }
        var out: std.Io.Writer.Allocating = .init(arena);
        try boxed.printCell(arena, &out.writer, small, try got);
        try testing.expectEqualStrings(c[1], out.written());
        try testing.expectEqual(c[0].len, at);
    };
}
