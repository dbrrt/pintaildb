//! Columns in memory, and CSV into columns.
const std = @import("std");
const builtin = @import("builtin");
const Pool = @import("pool.zig").Pool;
const storage = @import("store.zig");
const parquet = @import("parquet.zig");
const Allocator = std.mem.Allocator;

/// A timestamp counts microseconds since 1970, and a date days.
pub const Kind = enum { bigint, decimal, date, timestamp, varchar, boolean, double, time };

/// What the bytes of a varchar mean, if they are no text. `boxed.zig` reads and writes them. Only
/// `zoned` is for timestamps: they count from 1970 in UTC, and are shown as the clocks of a zone.
/// The last ones are in `kind.zig`.
pub const Form = enum { text, blob, uuid, interval, wide, member, list, record, map, zoned, big, bits, choice, json, clock, nanos };

/// The names of an ENUM or of the fields of a struct, and the types inside of a list, a struct, or
/// a map, which has structs of two fields. A list with a size is an array, which always has as many.
pub const Parts = struct { names: []const []const u8 = &.{}, types: []const Type = &.{}, size: u32 = 0, zone: ?*const @import("zone.zig").Zone = null };

/// The longest array, as in DuckDB.
pub const max_array = 100_000;

pub const Type = struct {
    kind: Kind,
    form: Form = .text,
    parts: ?*const Parts = null,
    /// Digits after the point. Only decimals have any.
    scale: u8 = 0,
    precision: u8 = 18,
    /// How large an integer in a table may get. Expressions always compute with 64 bits. Types
    /// without a sign have one more than their name says: 9, 17, 33, and 63 for UBIGINT, which has
    /// no more room. A DOUBLE with 32 bits is a FLOAT.
    bits: u8 = 64,

    pub const huge: Type = .{ .kind = .varchar, .form = .wide, .precision = 39 };
    /// UBIGINT, which needs one bit more than an i64 has.
    pub const unsigned: Type = .{ .kind = .varchar, .form = .wide, .precision = 40 };
    pub const unsigned_huge: Type = .{ .kind = .varchar, .form = .big, .precision = 41 };
    /// Timestamps that are rounded when they are made. All others have 64 bits.
    pub const of_seconds: Type = .{ .kind = .timestamp, .bits = 61 };
    pub const of_millis: Type = .{ .kind = .timestamp, .bits = 62 };

    /// The type of NULL, where nothing else says what it is.
    pub const unknown: Type = .{ .kind = .bigint, .bits = 0 };

    pub fn isUnknown(t: Type) bool {
        return t.kind == .bigint and t.bits == 0;
    }

    pub fn isText(t: Type) bool {
        return t.kind == .varchar and t.form == .text;
    }

    pub fn isBoxed(t: Type) bool {
        return t.kind == .varchar and t.form != .text;
    }

    pub fn isZoned(t: Type) bool {
        return t.form == .zoned;
    }

    pub fn is(t: Type, form: Form) bool {
        return t.kind == .varchar and t.form == form;
    }

    /// What messages call it.
    pub fn word(t: Type) []const u8 {
        if (t.kind == .double and t.bits == 32) return "float";
        if (t.isZoned()) return "a timestamp with a time zone";
        if (t.kind != .varchar) return @tagName(t.kind);
        return switch (t.form) {
            .text => "varchar",
            .wide => if (t.precision == 40) "ubigint" else if (t.precision > 38) "hugeint" else "a wide decimal",
            .big => if (t.precision == 41) "uhugeint" else "bignum",
            .bits => "bit",
            .choice => "a union",
            .clock => "a time with a time zone",
            .nanos => "a timestamp_ns",
            .member => "an enum",
            .list => "a list",
            .record => "a struct",
            .map => "a map",
            else => @tagName(t.form),
        };
    }

    pub fn isUnsigned(t: Type) bool {
        return t.kind == .bigint and t.bits % 2 == 1;
    }

    pub fn same(a: Type, b: Type) bool {
        if (a.kind != b.kind or a.form != b.form or a.scale != b.scale) return false;
        if (a.kind == .double or a.kind == .bigint or a.kind == .timestamp) return a.bits == b.bits;
        if (a.kind == .decimal or a.is(.wide) or a.is(.big)) return a.precision == b.precision;
        if (a.parts == b.parts or a.isZoned()) return true;
        const x = a.parts orelse return false;
        const y = b.parts orelse return false;
        if (x.names.len != y.names.len or x.types.len != y.types.len or x.size != y.size) return false;
        for (x.names, y.names) |m, n| if (!std.mem.eql(u8, m, n)) return false;
        for (x.types, y.types) |m, n| if (!m.same(n)) return false;
        return true;
    }

    /// With all that it points to on `arena`.
    pub fn copy(t: Type, arena: Allocator) Allocator.Error!Type {
        // Zones stay where they are.
        const parts = if (t.isZoned()) return t else t.parts orelse return t;
        const names = try arena.alloc([]const u8, parts.names.len);
        for (names, parts.names) |*to, name_| to.* = try arena.dupe(u8, name_);
        const types = try arena.alloc(Type, parts.types.len);
        for (types, parts.types) |*to, x| to.* = try x.copy(arena);
        const own = try arena.create(Parts);
        own.* = .{ .names = names, .types = types, .size = parts.size };
        var result = t;
        result.parts = own;
        return result;
    }

    /// The smallest and largest integer of a number.
    pub fn range(t: Type) [2]i64 {
        if (t.kind == .decimal) return .{ 1 - pow10(t.precision), pow10(t.precision) - 1 };
        if (t.isUnsigned()) return .{ 0, if (t.bits == 63) std.math.maxInt(i64) else (@as(i64, 1) << @intCast(t.bits - 1)) - 1 };
        if (t.bits == 64 or t.bits == 0) return .{ std.math.minInt(i64), std.math.maxInt(i64) };
        const limit = @as(i64, 1) << @intCast(t.bits - 1);
        return .{ -limit, limit - 1 };
    }

    /// As SQL calls it.
    pub fn name(t: Type, arena: Allocator) Allocator.Error![]const u8 {
        if (t.isBoxed()) return t.formName(arena);
        return switch (t.kind) {
            .bigint => switch (t.bits) {
                0 => "\"NULL\"",
                9 => "UTINYINT",
                17 => "USMALLINT",
                33 => "UINTEGER",
                63 => "UBIGINT",
                8 => "TINYINT",
                16 => "SMALLINT",
                32 => "INTEGER",
                else => "BIGINT",
            },
            .decimal => std.fmt.allocPrint(arena, "DECIMAL({d},{d})", .{ t.precision, t.scale }),
            .date => "DATE",
            .timestamp => if (t.isZoned()) "TIMESTAMP WITH TIME ZONE" else if (t.bits == 61) "TIMESTAMP_S" else if (t.bits == 62) "TIMESTAMP_MS" else "TIMESTAMP",
            .varchar => "VARCHAR",
            .boolean => "BOOLEAN",
            .double => if (t.bits == 32) "FLOAT" else "DOUBLE",
            .time => "TIME",
        };
    }

    fn formName(t: Type, arena: Allocator) Allocator.Error![]const u8 {
        const print = std.fmt.allocPrint;
        const parts: Parts = if (t.parts) |p| p.* else .{};
        switch (t.form) {
            .text => return "VARCHAR",
            .blob => return "BLOB",
            .uuid => return "UUID",
            .interval => return "INTERVAL",
            .big => return if (t.precision == 41) "UHUGEINT" else "BIGNUM",
            .bits => return "BIT",
            .json => return "JSON",
            .clock => return "TIME WITH TIME ZONE",
            .nanos => return "TIMESTAMP_NS",
            .wide => return if (t.precision == 40) "UBIGINT" else if (t.precision > 38) "HUGEINT" else print(arena, "DECIMAL({d},{d})", .{ t.precision, t.scale }),
            .list => return if (parts.size > 0) print(arena, "{s}[{d}]", .{ try parts.types[0].name(arena), parts.size }) else print(arena, "{s}[]", .{try parts.types[0].name(arena)}),
            .map => {
                const pair = parts.types[0].parts.?.types;
                return print(arena, "MAP({s}, {s})", .{ try pair[0].name(arena), try pair[1].name(arena) });
            },
            .member, .record, .choice => {},
            .zoned => unreachable, // is no varchar
        }
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(arena, if (t.form == .member) "ENUM(" else if (t.form == .choice) "UNION(" else if (parts.names.len == 0) "TUPLE(" else "STRUCT(");
        for (0..@max(parts.names.len, parts.types.len)) |i| {
            if (i > 0) try out.appendSlice(arena, ", ");
            if (i < parts.names.len) {
                const quote: u8 = if (t.form == .member) '\'' else '"';
                const plain = t.form != .member and std.mem.indexOfNone(u8, parts.names[i], "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ_0123456789") == null and parts.names[i].len > 0 and !std.ascii.isDigit(parts.names[i][0]);
                if (!plain) try out.append(arena, quote);
                for (parts.names[i]) |c| {
                    if (c == quote and !plain) try out.append(arena, quote);
                    try out.append(arena, c);
                }
                if (!plain) try out.append(arena, quote);
            }
            if (t.form != .member) {
                if (i < parts.names.len) try out.append(arena, ' ');
                try out.appendSlice(arena, try parts.types[i].name(arena));
            }
        }
        try out.append(arena, ')');
        return out.items;
    }
};

/// Integers in the narrowest width that holds all of them.
pub const Values = union(enum) {
    w8: []i8,
    w16: []i16,
    w32: []i32,
    w64: []i64,

    pub const empty: Values = .{ .w8 = &.{} };

    pub fn len(v: Values) usize {
        return switch (v) {
            inline else => |items| items.len,
        };
    }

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

    /// The smallest and the largest value. There must be one.
    pub fn range(v: Values) struct { i64, i64 } {
        switch (v) {
            inline else => |items| {
                const min, const max = std.mem.minMax(std.meta.Elem(@TypeOf(items)), items);
                return .{ min, max };
            },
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

/// Between which values some rows are. Not known if `min` is above `max`.
pub const Zone = struct { min: i64 = std.math.maxInt(i64), max: i64 = std.math.minInt(i64) };

/// Every type is stored as integers: decimals scaled, dates as days since 1970-01-01, doubles by
/// their bits, and strings as positions in `dictionary`.
pub const Column = struct {
    name: []const u8,
    type: Type,
    not_null: bool = false,
    /// In queries, the bits of the integer type that the column comes from.
    declared: u8 = 64,
    values: Values = .empty,
    /// One bit per row, 0 for NULL. Not there while no row is NULL. The value of a NULL lies
    /// between `min` and `max`, and means nothing.
    valid: ?[]u64 = null,
    /// No value lies outside. Meaningless while the table has no rows.
    min: i64 = 0,
    max: i64 = 0,
    dictionary: Dictionary = .empty,
    /// Set if the strings hardly repeat. They are then all here, once for each time they were read,
    /// and `dictionary` is only the owner of some.
    texts: ?[]const []const u8 = null,
    heap: Heap = .{},
    /// Which of `texts` are equal, once a query has asked.
    equal: Equal = .unknown,
    /// What the values of a string column stand for, in results of queries.
    strings: ?*const Strings = null,
    /// What the database file has of this column.
    saved: storage.Saved = .{},
    /// Set while the values are only in a Parquet file.
    parquet: ?parquet.Lazy = null,
    /// In queries, the column of the table, if its values were not read from the file yet.
    base: ?*Column = null,
    /// In queries, the column of the table, also after that.
    home: ?*Column = null,
    /// The ranges of the pieces of `values`, as far as scans have found them.
    zones: []Zone = &.{},
    /// Set if this is only a part of `base`.
    window: ?Window = null,

    /// Rows from `first` on, which begins a group, of `all`.
    pub const Window = struct { first: usize, all: usize };

    /// Leaves only some rows. `first` begins a group.
    pub fn cut(c: *Column, first: usize, rows: usize, all_rows: usize) void {
        switch (c.values) {
            inline else => |*all| all.* = all.*[first..][0..rows],
        }
        if (c.valid) |*v| v.* = v.*[first / 64 ..][0..bitWords(rows)];
        // In a view, this is only a copy. The groups are others now.
        defer c.saved = .{};
        if (rows == 0) return;
        // The range has to be exact. What the file knows does not count what is behind NULL.
        var min: i64 = std.math.maxInt(i64);
        var max: i64 = std.math.minInt(i64);
        var at: usize = first;
        while (at < first + rows) : (at += storage.group_rows) {
            const r = if (c.valid == null) c.saved.rangeOf(all_rows, at / storage.group_rows) else null;
            if (r == null) break;
            min = @min(min, r.?[0]);
            max = @max(max, r.?[1]);
        } else {
            c.min = min;
            c.max = max;
            return;
        }
        c.min, c.max = c.values.range();
    }

    pub fn declaredType(c: *const Column) Type {
        var t = c.type;
        if (t.kind == .bigint) t.bits = @min(t.bits, c.declared);
        return t;
    }

    /// All strings that the values stand for.
    pub fn allTexts(c: *const Column) []const []const u8 {
        return c.texts orelse c.dictionary.keys();
    }

    /// The zones of these values, if they are all of a table. There is one for each `size` rows.
    pub fn zonesOf(c: *const Column, gpa: Allocator, size: usize) Allocator.Error!?[]Zone {
        const home = c.home orelse return null;
        const same = switch (c.values) {
            inline else => |items, tag| std.meta.activeTag(home.values) == tag and items.ptr == @field(home.values, @tagName(tag)).ptr and items.len == @field(home.values, @tagName(tag)).len,
        };
        if (!same) return null;
        const count = std.math.divCeil(usize, c.values.len(), size) catch unreachable;
        if (home.zones.len != count) {
            const zones = try gpa.alloc(Zone, count);
            @memset(zones, .{});
            gpa.free(home.zones);
            home.zones = zones;
        }
        return home.zones;
    }

    /// The values are others now.
    pub fn dropZones(c: *Column, gpa: Allocator) void {
        gpa.free(c.zones);
        c.zones = &.{};
    }

    pub fn forget(c: *Column, gpa: Allocator) void {
        if (c.equal == .codes) gpa.free(c.equal.codes);
        c.equal = .unknown;
    }

    fn deinit(c: *Column, gpa: Allocator) void {
        if (c.valid) |bits| gpa.free(bits);
        freeDictionary(&c.dictionary, gpa);
        if (c.texts) |t| gpa.free(t);
        c.heap.deinit(gpa);
        c.forget(gpa);
        c.dropZones(gpa);
        c.values.free(gpa);
        c.saved.deinit(gpa);
        gpa.free(c.name);
    }
};

/// Strings, whose positions stand for them.
pub const Strings = struct {
    items: []const []const u8,
    /// If set, some may be equal. This is where to find out, and to note it.
    repeats: ?*Equal = null,
    lookup: ?*const Dictionary = null,
    /// Whether `repeats` ends with the query.
    temporary: bool = false,

    pub fn find(s: *const Strings, text: []const u8) ?usize {
        if (s.lookup) |d| return d.getIndex(text);
        for (s.items, 0..) |item, i| if (std.mem.eql(u8, item, text)) return i;
        return null;
    }
};

pub const Equal = union(enum) {
    unknown,
    none,
    /// For each string the position of the one that stands for all that are equal.
    codes: []const i32,
};

/// Text in large pieces.
pub const Heap = struct {
    pieces: std.ArrayList([]u8) = .empty,
    /// What is left of the last piece.
    rest: []u8 = &.{},

    pub fn deinit(h: *Heap, gpa: Allocator) void {
        for (h.pieces.items) |p| gpa.free(p);
        h.pieces.deinit(gpa);
        h.* = .{};
    }

    pub fn add(h: *Heap, gpa: Allocator, text: []const u8) Allocator.Error![]const u8 {
        if (text.len > h.rest.len) {
            const size = @as(usize, 1 << 16) << @intCast(@min(h.pieces.items.len, 6));
            try h.pieces.ensureUnusedCapacity(gpa, 1);
            h.rest = try gpa.alloc(u8, @max(size, text.len));
            h.pieces.appendAssumeCapacity(h.rest);
        }
        const result = h.rest[0..text.len];
        @memcpy(result, text);
        h.rest = h.rest[text.len..];
        return result;
    }

    /// Takes the text of another heap.
    pub fn take(h: *Heap, gpa: Allocator, other: *Heap) Allocator.Error!void {
        try h.pieces.appendSlice(gpa, other.pieces.items);
        other.pieces.deinit(gpa);
        other.* = .{};
    }
};

/// Adds rows whose columns have the types of the table.
pub fn append(gpa: Allocator, t: *Table, from: *const Table) Allocator.Error!void {
    if (from.rows == 0) return;
    const all = try gpa.alloc(usize, t.columns.len);
    defer gpa.free(all);
    for (all, 0..) |*c, i| c.* = i;
    try change(gpa, t, all, from, null);
}

/// Writes the rows of `from` into some columns of the table: after its rows, or in the `places` of
/// others. If this fails, the table is as before.
pub fn change(gpa: Allocator, t: *Table, targets: []const usize, from: *const Table, places: ?[]const u32) Allocator.Error!void {
    const rows = if (places == null) t.rows + from.rows else t.rows;
    if (rows == 0) return;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const New = struct { values: Values, valid: ?[]u64, min: i64, max: i64 };
    const columns = try arena.alloc(New, targets.len);
    var done: usize = 0;
    errdefer for (columns[0..done]) |c| {
        c.values.free(gpa);
        if (c.valid) |v| gpa.free(v);
    };
    // The new strings can be those of a column that changes too.
    var garbage: std.ArrayList([]const []const u8) = .empty;
    defer for (garbage.items) |texts| gpa.free(texts);
    const sources = try arena.alloc([]const []const u8, targets.len);
    for (sources, from.columns) |*to, c| if (c.strings) |strings| {
        to.* = if (strings.lookup != null) try arena.dupe([]const u8, strings.items) else strings.items;
    };
    for (columns, targets, from.columns, sources) |*to, target, new, texts_of_new| {
        const old = &t.columns[target];
        var values = new.values;
        var min = new.min;
        var max = new.max;
        if (old.type.kind == .varchar and from.rows > 0) {
            const codes = try arena.alloc(i64, from.rows);
            const map = try arena.alloc(i64, texts_of_new.len);
            @memset(map, -1);
            var added: std.ArrayList([]const u8) = .empty;
            min = std.math.maxInt(i64);
            max = 0;
            for (codes, 0..) |*code, i| {
                const at: usize = switch (new.values) {
                    inline else => |items| @intCast(items[i]),
                };
                if (map[at] < 0) {
                    const text = texts_of_new[at];
                    if (old.texts) |texts| {
                        try added.append(arena, try old.heap.add(gpa, text));
                        map[at] = @intCast(texts.len + added.items.len - 1);
                    } else map[at] = try intern(&old.dictionary, gpa, text);
                }
                code.* = map[at];
                min = @min(min, code.*);
                max = @max(max, code.*);
            }
            if (added.items.len > 0) {
                try garbage.ensureUnusedCapacity(arena, 1);
                const texts = try std.mem.concat(gpa, []const u8, &.{ old.texts.?, added.items });
                old.forget(gpa);
                garbage.appendAssumeCapacity(old.texts.?);
                old.texts = texts;
            }
            values = .{ .w64 = codes };
        }
        if (from.rows == 0) {
            min = old.min;
            max = old.max;
        } else if (t.rows > 0) {
            min = @min(min, old.min);
            max = @max(max, old.max);
        }
        const all: Values = try .alloc(gpa, rows, min, max);
        errdefer all.free(gpa);
        if (t.rows > 0) all.copyFrom(0, old.values);
        if (from.rows > 0) if (places) |ids| switch (all) {
            inline else => |out| switch (values) {
                inline else => |items| for (ids, items[0..ids.len]) |id, x| {
                    out[id] = @intCast(x);
                },
            },
        } else all.copyFrom(t.rows, values);
        // The range is exact, since some queries read it instead of the values.
        if (places != null) min, max = all.range();
        var valid: ?[]u64 = null;
        if (old.valid != null or (new.valid != null and from.rows > 0)) {
            const bits = try gpa.alloc(u64, bitWords(rows));
            @memset(bits, std.math.maxInt(u64));
            if (old.valid) |v| for (0..t.rows) |i| if (!getBit(v, i)) clearBit(bits, i);
            for (0..from.rows) |i| {
                const row = if (places) |ids| ids[i] else t.rows + i;
                if (new.valid == null or getBit(new.valid.?, i)) setBit(bits, row) else clearBit(bits, row);
            }
            valid = bits;
        }
        to.* = .{ .values = all, .valid = valid, .min = min, .max = max };
        done += 1;
    }
    for (targets, columns) |target, c| {
        const to = &t.columns[target];
        if (to.valid) |old| gpa.free(old);
        to.valid = c.valid;
        to.values.free(gpa);
        to.values = c.values;
        to.dropZones(gpa);
        to.min = c.min;
        to.max = c.max;
        if (places) |ids| for (ids[0..from.rows]) |id| to.saved.touch(id);
    }
    t.rows = rows;
}

/// Drops rows. `ids` are in any order, each once.
pub fn remove(gpa: Allocator, t: *Table, ids: []const u32) Allocator.Error!void {
    if (ids.len == 0) return;
    const gone = try gpa.alloc(u64, bitWords(t.rows));
    defer gpa.free(gone);
    @memset(gone, 0);
    for (ids) |id| setBit(gone, id);
    const rows = t.rows - ids.len;
    const New = struct { values: Values = .empty, valid: ?[]u64 = null, min: i64 = 0, max: i64 = 0 };
    const columns = try gpa.alloc(New, t.columns.len);
    defer gpa.free(columns);
    @memset(columns, .{});
    errdefer for (columns) |c| {
        c.values.free(gpa);
        if (c.valid) |v| gpa.free(v);
    };
    if (rows > 0) for (columns, t.columns) |*to, *old| {
        to.min = std.math.maxInt(i64);
        to.max = std.math.minInt(i64);
        switch (old.values) {
            inline else => |items| for (items[0..t.rows], 0..) |v, i| if (!getBit(gone, i)) {
                to.min = @min(to.min, v);
                to.max = @max(to.max, v);
            },
        }
        to.values = try .alloc(gpa, rows, to.min, to.max);
        switch (to.values) {
            inline else => |out| switch (old.values) {
                inline else => |items| {
                    var n: usize = 0;
                    for (items[0..t.rows], 0..) |v, i| if (!getBit(gone, i)) {
                        out[n] = @intCast(v);
                        n += 1;
                    };
                },
            },
        }
        const valid = old.valid orelse continue;
        const bits = try gpa.alloc(u64, bitWords(rows));
        @memset(bits, std.math.maxInt(u64));
        var n: usize = 0;
        for (0..t.rows) |i| if (!getBit(gone, i)) {
            if (!getBit(valid, i)) clearBit(bits, n);
            n += 1;
        };
        to.valid = bits;
    };
    const first = std.mem.min(u32, ids);
    for (t.columns, columns) |*to, c| {
        to.saved.touchFrom(first);
        if (to.valid) |old| gpa.free(old);
        to.valid = c.valid;
        to.values.free(gpa);
        to.values = c.values;
        to.dropZones(gpa);
        to.min = c.min;
        to.max = c.max;
    }
    t.rows = rows;
}

/// Finds strings that are equal, if there are few different ones. Each thread has a small table,
/// which stays in its cache. Null if there are too many.
fn findFew(gpa: Allocator, pool: *Pool, items: []const []const u8) Allocator.Error!?[]const i32 {
    const slot_count = 1 << 13;
    const Finder = struct {
        items: []const []const u8,
        codes: []i32,
        from: usize,
        to: usize,
        stop: *std.atomic.Value(bool),
        count: usize = 0,
        /// The upper half of a hash, and the position in `first` plus one.
        slots: [slot_count]u64 = @splat(0),
        first: [slot_count / 2]u32 = undefined,
        /// The code of each of the first ones among all threads.
        final: [slot_count / 2]i32 = undefined,

        fn find(f: *@This()) void {
            for (f.items[f.from..f.to], f.codes[f.from..f.to], f.from..) |text, *code, i| {
                const h = std.hash.Wyhash.hash(0, text);
                var at: usize = @intCast(h % slot_count);
                code.* = while (true) : (at = (at + 1) % slot_count) {
                    const other = f.slots[at];
                    if (other == 0) {
                        if (f.count == f.first.len or f.stop.load(.monotonic)) return f.stop.store(true, .monotonic);
                        f.first[f.count] = @intCast(i);
                        f.count += 1;
                        f.slots[at] = h >> 32 << 32 | f.count;
                        break @intCast(f.count - 1);
                    }
                    if (other >> 32 != h >> 32) continue;
                    const k = (other & std.math.maxInt(u32)) - 1;
                    if (std.mem.eql(u8, f.items[f.first[@intCast(k)]], text)) break @intCast(k);
                };
            }
        }

        fn rename(f: *@This()) void {
            for (f.codes[f.from..f.to]) |*code| code.* = f.final[@intCast(code.*)];
        }
    };
    const codes = try gpa.alloc(i32, items.len);
    errdefer gpa.free(codes);
    const finders = try gpa.alloc(Finder, @min(pool.size(), items.len / slot_count));
    defer gpa.free(finders);
    var stop: std.atomic.Value(bool) = .init(false);
    for (finders, 0..) |*f, i| f.* = .{ .items = items, .codes = codes, .from = items.len * i / finders.len, .to = items.len * (i + 1) / finders.len, .stop = &stop };
    pool.parallel(Finder, finders, Finder.find);
    if (stop.load(.monotonic)) {
        gpa.free(codes);
        return null;
    }
    var all: std.StringHashMapUnmanaged(i32) = .empty;
    defer all.deinit(gpa);
    for (finders) |*f| for (f.first[0..f.count], f.final[0..f.count]) |row, *final| {
        const entry = try all.getOrPut(gpa, items[row]);
        if (!entry.found_existing) entry.value_ptr.* = @intCast(row);
        final.* = entry.value_ptr.*;
    };
    pool.parallel(Finder, finders, Finder.rename);
    return codes;
}

/// Finds strings that are equal. The threads share one hash table.
pub fn findEqual(gpa: Allocator, pool: *Pool, items: []const []const u8) Allocator.Error!Equal {
    if (items.len > 1 << 16) if (try findFew(gpa, pool, items)) |codes| return .{ .codes = codes };

    const Finder = struct {
        items: []const []const u8,
        codes: []i32,
        slots: []u64,
        next: *std.atomic.Value(usize),
        equal: usize = 0,

        fn run(f: *@This()) void {
            const step = 4096;
            while (true) {
                const start = f.next.fetchAdd(step, .monotonic);
                if (start >= f.items.len) return;
                for (start..@min(start + step, f.items.len)) |i| f.add(i);
            }
        }

        fn add(f: *@This(), i: usize) void {
            const text = f.items[i];
            const h = std.hash.Wyhash.hash(0, text);
            // The upper half of the hash, and the position of the string plus one.
            const mine = h & (~@as(u64, 0) << 32) | (i + 1);
            var at: usize = @intCast(h & (f.slots.len - 1));
            while (true) : (at = (at + 1) & (f.slots.len - 1)) {
                var other = if (builtin.single_threaded) f.slots[at] else @atomicLoad(u64, &f.slots[at], .monotonic);
                if (other == 0) {
                    if (builtin.single_threaded) {
                        f.slots[at] = mine;
                    } else other = @cmpxchgStrong(u64, &f.slots[at], 0, mine, .monotonic, .monotonic) orelse {
                        f.codes[i] = @intCast(i);
                        return;
                    };
                    if (builtin.single_threaded) {
                        f.codes[i] = @intCast(i);
                        return;
                    }
                }
                if (other >> 32 != h >> 32) continue;
                const k = (other & std.math.maxInt(u32)) - 1;
                if (!std.mem.eql(u8, f.items[@intCast(k)], text)) continue;
                f.codes[i] = @intCast(k);
                f.equal += 1;
                return;
            }
        }
    };
    const codes = try gpa.alloc(i32, items.len);
    errdefer gpa.free(codes);
    const slots = try gpa.alloc(u64, std.math.ceilPowerOfTwoAssert(usize, items.len * 2 + 1));
    defer gpa.free(slots);
    @memset(slots, 0);
    var next: std.atomic.Value(usize) = .init(0);
    var finders: [64]Finder = @splat(.{ .items = items, .codes = codes, .slots = slots, .next = &next });
    pool.parallel(Finder, finders[0..@min(finders.len, pool.size())], Finder.run);
    for (finders) |f| if (f.equal > 0) return .{ .codes = codes };
    gpa.free(codes);
    return .none;
}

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
    /// The database that it belongs to, if that is a file.
    store: ?*storage.Store = null,
    rules: Rules = .{},
    /// Stays the same while the table has other names and columns.
    id: u64 = 0,
    /// Found without the name of its database, whatever the current one is.
    temporary: bool = false,

    pub fn deinit(t: *Table, gpa: Allocator) void {
        t.rules.deinit(gpa);
        for (t.columns) |*c| c.deinit(gpa);
        gpa.free(t.columns);
        gpa.free(t.name);
    }

    pub fn find(t: *const Table, name: []const u8) ?usize {
        for (t.columns, 0..) |c, i| if (std.ascii.eqlIgnoreCase(c.name, name)) return i;
        return null;
    }
};

/// What a table asks of its rows. Expressions are kept as text.
pub const Rules = struct {
    defaults: []const Default = &.{},
    checks: []const []const u8 = &.{},
    keys: []const Key = &.{},
    foreign: []const Foreign = &.{},
    /// Columns whose values come from others, in an order in which they can be computed.
    generated: []const Default = &.{},
    indexes: []const Index = &.{},
    /// For columns, and for the table itself, whose name is empty here.
    comments: []const Default = &.{},
    memory: std.heap.ArenaAllocator.State = .{},

    pub const Default = struct { column: []const u8, text: []const u8 };
    /// No two rows have the same values in all of these, unless one is NULL. One that CREATE UNIQUE
    /// INDEX has made has a name.
    pub const Key = struct { columns: []const []const u8, primary: bool, name: []const u8 = "" };
    /// The values are in some row of another table of the same database, unless one is NULL.
    pub const Foreign = struct { columns: []const []const u8, table: []const u8, keys: []const []const u8 };
    /// Nothing reads it. It is only there for programs that make one.
    pub const Index = struct { name: []const u8, parts: []const []const u8 };

    pub fn isEmpty(r: *const Rules) bool {
        inline for (@typeInfo(Rules).@"struct".fields) |f| if (comptime !std.mem.eql(u8, f.name, "memory")) {
            if (@field(r, f.name).len > 0) return false;
        };
        return true;
    }

    fn textFor(list: []const Default, column: []const u8) ?[]const u8 {
        for (list) |d| if (std.ascii.eqlIgnoreCase(d.column, column)) return d.text;
        return null;
    }

    pub fn defaultOf(r: *const Rules, column: []const u8) ?[]const u8 {
        return textFor(r.defaults, column);
    }

    pub fn generatedOf(r: *const Rules, column: []const u8) ?[]const u8 {
        return textFor(r.generated, column);
    }

    pub fn commentOf(r: *const Rules, column: []const u8) ?[]const u8 {
        return textFor(r.comments, column);
    }

    pub fn copy(r: *const Rules, gpa: Allocator) Allocator.Error!Rules {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();
        var result: Rules = .{};
        inline for (@typeInfo(Rules).@"struct".fields) |f| if (comptime !std.mem.eql(u8, f.name, "memory")) {
            @field(result, f.name) = try copyOf(arena.allocator(), f.type, @field(r, f.name));
        };
        result.memory = arena.state;
        return result;
    }

    fn copyOf(arena: Allocator, comptime T: type, v: T) Allocator.Error!T {
        if (T == u8 or T == bool) return v;
        if (T == []const u8) return arena.dupe(u8, v);
        if (@typeInfo(T) == .pointer) {
            const Item = @typeInfo(T).pointer.child;
            const items = try arena.alloc(Item, v.len);
            for (items, v) |*to, from| to.* = try copyOf(arena, Item, from);
            return items;
        }
        var result: T = undefined;
        inline for (@typeInfo(T).@"struct".fields) |f| @field(result, f.name) = try copyOf(arena, f.type, @field(v, f.name));
        return result;
    }

    pub fn deinit(r: *Rules, gpa: Allocator) void {
        r.memory.promote(gpa).deinit();
        r.* = .{};
    }
};

/// The tables that a statement can name.
pub const Catalog = struct {
    tables: []Table,
    /// The database of names without one.
    current: ?*storage.Store = null,
    /// The schema that is looked at before main, or nothing.
    schema: []const u8 = "",

    /// `t` is in the current database, and `x.t` in the database x.
    pub fn find(c: Catalog, name: []const u8) ?usize {
        if (c.schema.len > 0) for (c.tables, 0..) |t, i| {
            const size = c.schema.len;
            if (t.store != c.current or t.name.len != size + 1 + name.len or t.name[size] != '.') continue;
            if (std.ascii.eqlIgnoreCase(t.name[0..size], c.schema) and std.ascii.eqlIgnoreCase(t.name[size + 1 ..], name)) return i;
        };
        for (c.tables, 0..) |t, i| if (t.store == c.current and std.ascii.eqlIgnoreCase(t.name, name)) return i;
        for (c.tables, 0..) |t, i| if (t.temporary and std.ascii.eqlIgnoreCase(t.name, name)) return i;
        const point = std.mem.indexOfScalar(u8, name, '.') orelse return null;
        if (std.ascii.eqlIgnoreCase(name[0..point], "temp")) for (c.tables, 0..) |t, i| if (t.temporary and std.ascii.eqlIgnoreCase(t.name, name[point + 1 ..])) return i;
        for (c.tables, 0..) |t, i| if (std.ascii.eqlIgnoreCase(databaseName(t.store), name[0..point]) and std.ascii.eqlIgnoreCase(t.name, name[point + 1 ..])) return i;
        return null;
    }
};

/// Tables that are only in memory belong to a database too.
pub fn databaseName(store: ?*const storage.Store) []const u8 {
    return if (store) |s| s.name else "memory";
}

pub fn bitWords(n: usize) usize {
    return (n + 63) / 64;
}

pub fn getBit(bits: []const u64, i: usize) bool {
    return bits[i / 64] >> @intCast(i % 64) & 1 != 0;
}

/// Clears the bits from `at` on where `valid` has none, or all `n` of them.
pub fn clearBits(bits: []u64, at: usize, n: usize, valid: ?[]const u64) void {
    var i: usize = 0;
    while (i < n) : (i += 64) {
        var missing: u64 = if (valid) |v| ~v[i / 64] else std.math.maxInt(u64);
        if (n - i < 64) missing &= (@as(u64, 1) << @intCast(n - i)) - 1;
        if (missing == 0) continue;
        const shift: u6 = @intCast(at % 64);
        bits[(at + i) / 64] &= ~(missing << shift);
        if (shift > 0 and missing >> @intCast(64 - @as(u7, shift)) != 0) bits[(at + i) / 64 + 1] &= ~(missing >> @intCast(64 - @as(u7, shift)));
    }
}

test clearBits {
    var random: std.Random.DefaultPrng = .init(1);
    const r = random.random();
    for (0..500) |_| {
        var valid: [4]u64 = undefined;
        for (&valid) |*v| v.* = r.int(u64) | r.int(u64);
        const n = r.uintAtMost(usize, 256);
        const at = r.uintAtMost(usize, 200);
        var bits: [8]u64 = @splat(std.math.maxInt(u64));
        clearBits(&bits, at, n, &valid);
        for (0..512) |i| {
            const inside = i >= at and i < at + n;
            try std.testing.expectEqual(!inside or getBit(&valid, i - at), getBit(&bits, i));
        }
    }
}

pub fn clearBit(bits: []u64, i: usize) void {
    bits[i / 64] &= ~(@as(u64, 1) << @intCast(i % 64));
}

pub fn setBit(bits: []u64, i: usize) void {
    bits[i / 64] |= @as(u64, 1) << @intCast(i % 64);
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

/// A number, date or boolean that is written as text, as an integer. Null if it is not one.
pub fn parseValue(given: []const u8, to: Type) ?i64 {
    const text = std.mem.trim(u8, given, " \t\r\n");
    switch (to.kind) {
        .varchar => unreachable,
        .date => return readDate(text),
        .timestamp => return if (to.isZoned()) readZoned(text, to) else roundMoment(readTimestamp(text) orelse return null, to),
        .boolean => {
            for ([_][]const u8{ "true", "t", "yes", "y", "1" }) |word| if (std.ascii.eqlIgnoreCase(text, word)) return 1;
            for ([_][]const u8{ "false", "f", "no", "n", "0" }) |word| if (std.ascii.eqlIgnoreCase(text, word)) return 0;
            return null;
        },
        .double => {
            return parseRounded(parseDouble(text) orelse return null, to);
        },
        .time => return parseClock(text, false) orelse {
            const moment = parseTimestamp(text) orelse return null;
            return if (text.len > 10) @mod(moment, day_micros) else null;
        },
        .bigint, .decimal => {
            const limits = to.range();
            const unit = pow10(to.scale);
            const exact = parseDecimal(text) orelse {
                const v = parseDouble(text) orelse return null;
                const scaled = @round(v * @as(f64, @floatFromInt(unit)));
                if (!(scaled >= -0x1p63 and scaled < 0x1p63)) return null;
                const i: i64 = @intFromFloat(scaled);
                return if (i >= limits[0] and i <= limits[1]) i else null;
            };
            var v: i128 = exact.value;
            if (exact.scale <= to.scale) v *= pow10(to.scale - exact.scale) else {
                const divisor = pow10(exact.scale - to.scale);
                const half = @divTrunc(divisor, 2);
                v = @divTrunc(if (v < 0) v - half else v + half, divisor);
            }
            return if (v >= limits[0] and v <= limits[1]) @intCast(v) else null;
        },
    }
}

/// A timestamp as TIMESTAMP_S and TIMESTAMP_MS have it.
pub fn roundMoment(v: i64, to: Type) i64 {
    const unit: i64 = switch (to.bits) {
        61 => 1_000_000,
        62 => 1000,
        else => return v,
    };
    if (@abs(v) >= infinite_time) return v;
    return @divFloor(v +| @divExact(unit, 2), unit) * unit;
}

/// The bits of a number as DOUBLE or FLOAT.
pub fn parseRounded(v: f64, to: Type) i64 {
    return @bitCast(if (to.bits == 32) @as(f64, @as(f32, @floatCast(v))) + 0.0 else v + 0.0);
}

/// The microseconds of a time such as 1:02:03.5. If `long`, it can have more than a day.
pub fn parseClock(text: []const u8, long: bool) ?i64 {
    var parts = std.mem.splitScalar(u8, text, ':');
    var result: i64 = 0;
    for ([_]i64{ 3_600_000_000, 60_000_000 }, 0..) |unit, i| {
        const part = parts.next() orelse return null;
        if (part.len == 0 or part.len > @as(usize, if (long and i == 0) 7 else 2)) return null;
        for (part) |c| if (!std.ascii.isDigit(c)) return null;
        const v = std.fmt.parseInt(i64, part, 10) catch return null;
        if (i == 1 and v > 59) return null;
        result += v * unit;
    }
    if (parts.next()) |part| {
        const point = std.mem.indexOfScalar(u8, part, '.') orelse part.len;
        if (point == 0 or point > 2 or part.len > point + 10) return null;
        const v = std.fmt.parseInt(i64, part[0..point], 10) catch return null;
        if (v > 59 or part[0] == '-' or part[0] == '+') return null;
        result += v * 1_000_000;
        if (point < part.len) {
            if (part.len == point + 1) return null;
            var micros: i64 = 0;
            for (0..6) |i| {
                const c = if (point + 1 + i < part.len) part[point + 1 + i] else '0';
                if (!std.ascii.isDigit(c)) return null;
                micros = micros * 10 + (c - '0');
            }
            result += micros;
        }
    }
    if (parts.next() != null or (!long and result > day_micros)) return null;
    return result;
}

fn parseDouble(text: []const u8) ?f64 {
    // The standard library also takes 1_000 and 0x10.
    if (std.mem.findAny(u8, text, "_xX") != null) return null;
    return std.fmt.parseFloat(f64, text) catch null;
}

/// Days since 1970-01-01 of a date written as YYYY-MM-DD.
pub fn parseDate(text: []const u8) ?i64 {
    if (text.len != 10 or text[4] != '-' or text[7] != '-') return null;
    for (text, 0..) |c, i| if (i != 4 and i != 7 and !std.ascii.isDigit(c)) return null;
    const y = std.fmt.parseInt(i64, text[0..4], 10) catch return null;
    const m = std.fmt.parseInt(i64, text[5..7], 10) catch return null;
    const d = std.fmt.parseInt(i64, text[8..10], 10) catch return null;
    if (y < 1 or m < 1 or m > 12 or d < 1) return null;
    if (d > monthLength(y, m)) return null;
    return daysOf(y, m, d);
}

/// Reads all that `parseDate` does, and also 2024-1-5, 2024/01/05, and the names that have a meaning.
pub fn readDate(given: []const u8) ?i64 {
    const text = std.mem.trim(u8, given, " \t\r\n");
    if (parseDate(text)) |day| return day;
    if (std.ascii.eqlIgnoreCase(text, "epoch")) return 0;
    if (infinity(text)) |sign| return sign * infinite_date;
    const by = for ("-/ \\") |c| {
        if (std.mem.indexOfScalar(u8, text, c) == 4) break c;
    } else return null;
    var parts = std.mem.splitScalar(u8, text, by);
    var numbers: [3]i64 = undefined;
    for (&numbers) |*n| {
        const part = parts.next() orelse return null;
        if (part.len == 0 or part.len > 4) return null;
        for (part) |c| if (!std.ascii.isDigit(c)) return null;
        n.* = std.fmt.parseInt(i64, part, 10) catch return null;
    }
    // Anything after the day can only be a time at midnight, which would be a timestamp.
    if (parts.next() != null or numbers[0] < 1) return null;
    return dayOf(numbers[0], numbers[1], numbers[2]);
}

/// The same for timestamps.
pub fn readTimestamp(given: []const u8) ?i64 {
    var text = std.mem.trim(u8, given, " \t\r\n");
    if (parseTimestamp(text)) |v| return v;
    if (infinity(text)) |sign| return sign * infinite_time;
    if (readDate(text)) |day| return day * day_micros;
    // DuckDB reads over an offset, the name of a zone, and digits that are too small.
    if (text.len > 16) {
        if (std.mem.lastIndexOfScalar(u8, text, ' ')) |i| if (i > 11 and std.ascii.isAlphabetic(text[i + 1])) {
            text = std.mem.trimEnd(u8, text[0..i], " ");
        };
        if (std.mem.lastIndexOfAny(u8, text, "+-")) |i| if (i > 11 and text.len - i <= 9 and text.len - i > 2 and std.mem.indexOfNone(u8, text[i + 1 ..], "0123456789:") == null) {
            text = std.mem.trimEnd(u8, text[0..i], " ");
        };
        if (std.mem.lastIndexOfScalar(u8, text, '.')) |i| if (text.len - i > 7 and std.mem.indexOfNone(u8, text[i + 1 ..], "0123456789") == null) {
            text = text[0 .. i + 7];
        };
        if (parseTimestamp(text)) |v| return v;
    }
    // A date that parseTimestamp does not know, before a time that it does.
    const at = std.mem.indexOfAnyPos(u8, text, @min(text.len, 8), " T") orelse return null;
    const day = readDate(text[0..at]) orelse return null;
    var buffer: [40]u8 = undefined;
    const time = text[at + 1 ..];
    if (time.len > 20) return null;
    const full = std.fmt.bufPrint(&buffer, "1970-01-01 {s}", .{time}) catch return null;
    return day * day_micros + (parseTimestamp(full) orelse return null);
}

/// A timestamp with +02, -05:30 or Z behind it, or as the clocks of the zone show it.
fn readZoned(given: []const u8, t: Type) ?i64 {
    var text = given;
    const zone = @import("zone.zig");
    if (std.ascii.endsWithIgnoreCase(text, "utc")) {
        text = std.mem.trimEnd(u8, text[0 .. text.len - 3], " ");
        return readTimestamp(text);
    }
    if (text.len > 11 and text[text.len - 1] == 'Z') return readTimestamp(text[0 .. text.len - 1]);
    // A minus inside of the date is no sign.
    if (text.len > 11) if (std.mem.lastIndexOfAny(u8, text[11..], "+-")) |i| {
        const at = i + 11;
        if (text[at - 1] == 'e') return null;
        var joined: [5]u8 = undefined;
        var offset = text[at + 1 ..];
        // +0530 is +05:30.
        if (offset.len == 4 and std.mem.indexOfScalar(u8, offset, ':') == null) offset = std.fmt.bufPrint(&joined, "{s}:{s}", .{ offset[0..2], offset[2..] }) catch unreachable;
        var parts = std.mem.splitScalar(u8, offset, ':');
        var seconds: i64 = 0;
        var unit: i64 = 3600;
        while (parts.next()) |part| {
            if (part.len != 2 or unit == 0) return null;
            const n = twoDigits(part[0..2]) orelse return null;
            if (n > 59) return null;
            seconds += n * unit;
            unit = @divTrunc(unit, 60);
        }
        const local = readTimestamp(std.mem.trimEnd(u8, text[0..at], " ")) orelse return null;
        return if (text[at] == '-') local + seconds * 1_000_000 else local - seconds * 1_000_000;
    };
    // A name that is no zone is a mistake.
    if (text.len > 16 and std.ascii.isAlphabetic(text[text.len - 1])) return null;
    const local = readTimestamp(text) orelse return null;
    return if (@abs(local) >= infinite_time) local else zone.of(t).toUtc(local);
}

/// A timestamp written as YYYY-MM-DD, with or without HH:MM, seconds and up to 6 digits after them.
pub fn parseTimestamp(text: []const u8) ?i64 {
    if (text.len < 10) return null;
    const day = (parseDate(text[0..10]) orelse return null) * day_micros;
    var rest = text[10..];
    if (rest.len == 0) return day;
    if (rest[0] != ' ' and rest[0] != 'T') return null;
    rest = rest[1..];
    if (std.mem.endsWith(u8, rest, "Z")) rest.len -= 1;
    if (rest.len < 5 or rest[2] != ':') return null;
    const hour = twoDigits(rest[0..2]) orelse return null;
    const minute = twoDigits(rest[3..5]) orelse return null;
    var second: i64 = 0;
    var micros: i64 = 0;
    if (rest.len > 5) {
        if (rest.len < 8 or rest[5] != ':') return null;
        second = twoDigits(rest[6..8]) orelse return null;
        if (rest.len > 8) {
            const digits = rest[9..];
            if (rest[8] != '.' or digits.len < 1 or digits.len > 6) return null;
            for (0..6) |i| {
                const c = if (i < digits.len) digits[i] else '0';
                if (!std.ascii.isDigit(c)) return null;
                micros = micros * 10 + (c - '0');
            }
        }
    }
    if (hour > 23 or minute > 59 or second > 59) return null;
    return day + ((hour * 60 + minute) * 60 + second) * 1_000_000 + micros;
}

fn twoDigits(text: *const [2]u8) ?i64 {
    if (!std.ascii.isDigit(text[0]) or !std.ascii.isDigit(text[1])) return null;
    return @as(i64, text[0] - '0') * 10 + text[1] - '0';
}

pub const day_micros = 86_400_000_000;
/// About 100,000 years. Dates and intervals within it can be added without an overflow.
pub const max_days = 36_500_000;
/// Later than all others. The opposite is earlier than all others.
pub const infinite_date: i64 = std.math.maxInt(i32);
pub const infinite_time: i64 = std.math.maxInt(i64);

fn infinity(text: []const u8) ?i64 {
    const minus = text.len > 0 and text[0] == '-';
    const word = text[@intFromBool(minus)..];
    if (!std.ascii.eqlIgnoreCase(word, "infinity") and !std.ascii.eqlIgnoreCase(word, "inf")) return null;
    return if (minus) -1 else 1;
}

pub const TimeUnit = enum {
    microsecond,
    millisecond,
    second,
    minute,
    hour,
    day,
    week,
    month,
    quarter,
    year,
    decade,
    century,
    millennium,

    /// How long it is, if that is always the same.
    pub fn micros(u: TimeUnit) ?i64 {
        return switch (u) {
            .microsecond => 1,
            .millisecond => 1000,
            .second => 1_000_000,
            .minute => 60_000_000,
            .hour => 3_600_000_000,
            .day => day_micros,
            .week => 7 * day_micros,
            else => null,
        };
    }

    /// With one of its other names, such as years, hrs and ms.
    pub fn named(text: []const u8) ?TimeUnit {
        for (std.enums.values(TimeUnit)) |u| {
            const word = @tagName(u);
            if (std.ascii.eqlIgnoreCase(text, word) or (text.len == word.len + 1 and std.ascii.startsWithIgnoreCase(text, word) and (text[word.len] | 0x20) == 's')) return u;
        }
        inline for (.{
            .{ "us", .microsecond },       .{ "usec", .microsecond },  .{ "usecs", .microsecond }, .{ "ms", .millisecond },  .{ "msec", .millisecond },
            .{ "msecs", .millisecond },    .{ "s", .second },          .{ "sec", .second },        .{ "secs", .second },     .{ "m", .minute },
            .{ "min", .minute },           .{ "mins", .minute },       .{ "h", .hour },            .{ "hr", .hour },         .{ "hrs", .hour },
            .{ "d", .day },                .{ "w", .week },            .{ "mon", .month },         .{ "mons", .month },      .{ "y", .year },
            .{ "yr", .year },              .{ "yrs", .year },          .{ "dec", .decade },        .{ "decs", .decade },     .{ "c", .century },
            .{ "cent", .century },         .{ "centuries", .century }, .{ "mil", .millennium },    .{ "mils", .millennium }, .{ "millennia", .millennium },
            .{ "millenium", .millennium },
        }) |x| if (std.ascii.eqlIgnoreCase(text, x[0])) return x[1];
        return null;
    }

    /// In months, for those that are longer than a week.
    pub fn months(u: TimeUnit) ?i64 {
        return switch (u) {
            .month => 1,
            .quarter => 3,
            .year => 12,
            .decade => 120,
            .century => 1200,
            .millennium => 12_000,
            else => null,
        };
    }
};

/// What can be computed from a point in time.
pub const TimeChange = union(enum) {
    /// The year, the month in the year, the second in the minute, and so on.
    part: TimeUnit,
    /// The day in the week from 0 for Sunday, or from 1 for Monday to 7, and in the year.
    dow,
    isodow,
    doy,
    /// The number of units since some start, for differences.
    count: TimeUnit,
    /// The start of the unit, as a timestamp.
    truncate: TimeUnit,
    add_months: i64,
    to_date,
    to_timestamp,
    last_day,
};

/// `v` is a date or a timestamp. Years up to 9999 fit.
pub fn changeTime(comptime what: std.meta.Tag(TimeChange), unit: TimeUnit, given: i64, is_date: bool, v: i64) i64 {
    const day = if (is_date) v else @divFloor(v, day_micros);
    const micros = if (is_date) 0 else v - day * day_micros;
    switch (what) {
        .to_date => return day,
        .to_timestamp => return if (is_date) v *| day_micros else v,
        .dow => return @mod(day + 4, 7),
        .isodow => return @mod(day + 3, 7) + 1,
        .doy => return day - daysOf(dateFromDays(day).year, 1, 1) + 1,
        .last_day => {
            const d = dateFromDays(day);
            return daysOf(d.year, d.month, monthLength(d.year, d.month));
        },
        .part => switch (unit) {
            .microsecond => return @mod(micros, 60_000_000),
            .millisecond => return @divFloor(@mod(micros, 60_000_000), 1000),
            .second => return @divFloor(@mod(micros, 60_000_000), 1_000_000),
            .minute => return @divFloor(@mod(micros, 3_600_000_000), 60_000_000),
            .hour => return @divFloor(micros, 3_600_000_000),
            .week => {
                // A week belongs to the year of its Thursday.
                const thursday = day - @mod(day + 3, 7) + 3;
                return @divFloor(thursday - daysOf(dateFromDays(thursday).year, 1, 1), 7) + 1;
            },
            .day => return dateFromDays(day).day,
            .month => return dateFromDays(day).month,
            .quarter => return @divFloor(@as(i64, dateFromDays(day).month) + 2, 3),
            .year => return dateFromDays(day).year,
            .decade => return @divFloor(dateFromDays(day).year, 10),
            .century => return numbered(dateFromDays(day).year, 100),
            .millennium => return numbered(dateFromDays(day).year, 1000),
        },
        .count => {
            if (unit.months()) |n| {
                const d = dateFromDays(day);
                return @divFloor(d.year * 12 + d.month - 1, n);
            }
            if (unit == .day) return day;
            return @divFloor(if (is_date) v *| day_micros else v, unit.micros().?);
        },
        .truncate => {
            if (unit.months()) |n| {
                const d = dateFromDays(day);
                const m = @divFloor(d.year * 12 + d.month - 1, n) * n;
                return daysOf(@divFloor(m, 12), @mod(m, 12) + 1, 1) *| day_micros;
            }
            if (unit == .week) return (day - @mod(day + 3, 7)) *| day_micros;
            const size = unit.micros().?;
            return (day *| day_micros) +| @divFloor(micros, size) * size;
        },
        .add_months => {
            const d = dateFromDays(day);
            const m = d.year * 12 + d.month - 1 + given;
            const year = @divFloor(m, 12);
            const month = @mod(m, 12) + 1;
            // The 31st becomes the last day of a shorter month.
            return (daysOf(year, month, @min(d.day, monthLength(year, month))) *| day_micros) +| micros;
        },
    }
}

/// The first century starts with the year 1, and the one before it is the first before Christ.
pub fn numbered(year: i64, size: i64) i64 {
    return if (year > 0) @divFloor(year - 1, size) + 1 else -(@divFloor(-year, size) + 1);
}

/// Null if the calendar has no such day.
pub fn dayOf(year: i64, month: i64, day: i64) ?i64 {
    if (year < -90_000 or year > 90_000 or month < 1 or month > 12 or day < 1 or day > monthLength(year, month)) return null;
    return daysOf(year, month, day);
}

pub fn monthLength(year: i64, month: i64) i64 {
    const leap = @mod(year, 4) == 0 and (@mod(year, 100) != 0 or @mod(year, 400) == 0);
    const lengths = [_]i64{ 31, if (leap) 29 else 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };
    return lengths[@intCast(month - 1)];
}

/// The opposite of `dateFromDays`.
pub fn daysOf(y: i64, m: i64, d: i64) i64 {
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
