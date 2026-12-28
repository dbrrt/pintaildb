//! Functions that make, change and describe JSON. `json.zig` reads it.
const std = @import("std");
const boxed = @import("boxed.zig");
const functions = @import("function.zig");
const json = @import("json.zig");
const kinds = @import("kind.zig");
const table = @import("table.zig");
const write = @import("write.zig");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Cell = boxed.Cell;
const Context = functions.Context;
const Error = functions.Error;
const Function = functions.Function;
const Type = table.Type;
const Value = functions.Value;

pub const type_: Type = .{ .kind = .varchar, .form = .json };
const text_type: Type = .{ .kind = .varchar };

/// What the engine gives as an argument that is JSON, or a text of it.
fn read(c: *Context, v: Value) Error![]const u8 {
    return json.only(v.text) catch c.refuse("the text is not valid JSON");
}

fn finished(out: *Writer.Allocating) Value {
    return .{ .text = out.written() };
}

// --- Making

/// Any value. NULL stays NULL.
pub const from_value: Function = .{ .name = "to_json", .takes = &.{.any}, .gives = .any, .run = fromValue };
/// Keys and values in turns.
pub const object: Function = .{ .name = "json_object", .takes = &.{}, .gives = .any, .nulls = true, .run = makeObject };
pub const array: Function = .{ .name = "json_array", .takes = &.{}, .gives = .any, .nulls = true, .run = makeArray };
/// From a list of structs with a key and a value.
pub const object_of: Function = .{ .name = "json_group_object", .takes = &.{.any}, .gives = .any, .run = objectOf };

fn put(c: *Context, w: *Writer, t: Type, v: Value) Error!void {
    boxed.printJson(c.arena, w, t, functions.cellOf(v)) catch return error.OutOfMemory;
}

fn fromValue(c: *Context, a: []const Value) Error!Value {
    var out: Writer.Allocating = .init(c.arena);
    try put(c, &out.writer, c.types[0], a[0]);
    return finished(&out);
}

fn makeObject(c: *Context, a: []const Value) Error!Value {
    var out: Writer.Allocating = .init(c.arena);
    const w = &out.writer;
    w.writeByte('{') catch return error.OutOfMemory;
    var i: usize = 0;
    while (i + 1 < a.len) : (i += 2) {
        if (a[i] == .null) return c.refuse("a key of an object cannot be NULL");
        if (i > 0) w.writeByte(',') catch return error.OutOfMemory;
        write.writeJsonText(w, a[i].text) catch return error.OutOfMemory;
        w.writeByte(':') catch return error.OutOfMemory;
        try put(c, w, c.types[i + 1], a[i + 1]);
    }
    w.writeByte('}') catch return error.OutOfMemory;
    return finished(&out);
}

fn makeArray(c: *Context, a: []const Value) Error!Value {
    var out: Writer.Allocating = .init(c.arena);
    const w = &out.writer;
    w.writeByte('[') catch return error.OutOfMemory;
    for (a, c.types, 0..) |v, t, i| {
        if (i > 0) w.writeByte(',') catch return error.OutOfMemory;
        try put(c, w, t, v);
    }
    w.writeByte(']') catch return error.OutOfMemory;
    return finished(&out);
}

fn objectOf(c: *Context, a: []const Value) Error!Value {
    var out: Writer.Allocating = .init(c.arena);
    const w = &out.writer;
    const pair = (c.types[0].parts orelse return .null).types[0];
    const own = (pair.parts orelse return .null).types;
    w.writeByte('{') catch return error.OutOfMemory;
    for (try boxed.elementsOf(c.arena, c.types[0], a[0].text), 0..) |cell, i| {
        const both = try boxed.elementsOf(c.arena, pair, if (cell == .bytes) cell.bytes else "");
        if (both.len != 2) continue;
        if (both[0] == .null) return c.refuse("a key of an object cannot be NULL");
        if (i > 0) w.writeByte(',') catch return error.OutOfMemory;
        var key: Writer.Allocating = .init(c.arena);
        boxed.printCell(c.arena, &key.writer, own[0], both[0]) catch return error.OutOfMemory;
        write.writeJsonText(w, key.written()) catch return error.OutOfMemory;
        w.writeByte(':') catch return error.OutOfMemory;
        boxed.printJson(c.arena, w, own[1], both[1]) catch return error.OutOfMemory;
    }
    w.writeByte('}') catch return error.OutOfMemory;
    return finished(&out);
}

/// The second is changed into the first, by RFC 7396.
pub const merge_patch: Function = .{ .name = "json_merge_patch", .takes = &.{ .any, .any }, .gives = .any, .nulls = true, .run = mergePatch };

fn mergePatch(c: *Context, a: []const Value) Error!Value {
    if (a[1] == .null) return .null;
    const patch = try read(c, a[1]);
    var out: Writer.Allocating = .init(c.arena);
    merge(c.arena, &out.writer, if (a[0] == .null) null else try read(c, a[0]), patch, true) catch return error.OutOfMemory;
    return finished(&out);
}

fn merge(arena: Allocator, w: *Writer, old: ?[]const u8, patch: []const u8, outside: bool) (Allocator.Error || Writer.Error)!void {
    if (json.kindOf(patch) != .object) return json.print(arena, w, patch);
    const before = if (old) |o| (if (json.kindOf(o) == .object) o else null) else null;
    // DuckDB takes a patch as it is where there was no object.
    if (before == null and outside) return json.print(arena, w, patch);
    try w.writeByte('{');
    var any = false;
    if (before) |o| {
        var members: json.Members = .init(o);
        while (members.next()) |m| {
            if (try json.member(arena, patch, try json.unescape(arena, m.key)) != null) continue;
            if (any) try w.writeByte(',');
            any = true;
            try json.print(arena, w, m.key);
            try w.writeByte(':');
            try json.print(arena, w, m.value);
        }
    }
    var members: json.Members = .init(patch);
    while (members.next()) |m| {
        if (json.kindOf(m.value) == .null) continue;
        if (any) try w.writeByte(',');
        any = true;
        try json.print(arena, w, m.key);
        try w.writeByte(':');
        const from = if (before) |o| try json.member(arena, o, try json.unescape(arena, m.key)) else null;
        try merge(arena, w, from, m.value, false);
    }
    try w.writeByte('}');
}

// --- Asking

/// The names in an object, as a list of texts.
pub const keys: Function = .{ .name = "json_keys", .takes = &.{.any}, .gives = .any, .run = keysOf };
/// Whether the second is a part of the first.
pub const contains: Function = .{ .name = "json_contains", .takes = &.{ .any, .any }, .gives = .boolean, .run = containsPart };
/// The types in a value, as `from_json` takes them.
pub const structure: Function = .{ .name = "json_structure", .takes = &.{.any}, .gives = .any, .run = structureOf };
/// The common structure of all elements of a list of JSON.
pub const structure_of: Function = .{ .name = "json_group_structure", .takes = &.{.any}, .gives = .any, .run = structureOfAll };
/// All parts that a path with a wildcard means. The type of the result says what is wanted of them.
pub const all: Function = .{ .name = "", .takes = &.{ .any, .text }, .gives = .any, .run = allParts };
pub const pretty: Function = .{ .name = "json_pretty", .takes = &.{.any}, .gives = .text, .run = prettyText };

fn keysOf(c: *Context, a: []const Value) Error!Value {
    const value = try read(c, a[0]);
    var out: std.ArrayList(u8) = .empty;
    if (json.kindOf(value) == .object) {
        var members: json.Members = .init(value);
        while (members.next()) |m| try boxed.append(c.arena, &out, text_type, .{ .bytes = try json.unescape(c.arena, m.key) });
    }
    try boxed.finish(c.arena, &out);
    return .{ .text = out.items };
}

fn containsPart(c: *Context, a: []const Value) Error!Value {
    return .{ .int = @intFromBool(try isInside(c.arena, try read(c, a[0]), try read(c, a[1]))) };
}

fn isInside(arena: Allocator, value: []const u8, part: []const u8) Allocator.Error!bool {
    if (try matches(arena, value, part)) return true;
    var members: json.Members = .init(value);
    while (members.next()) |m| if (try isInside(arena, m.value, part)) return true;
    return false;
}

/// Whether a value has at least all that is in the part.
fn matches(arena: Allocator, value: []const u8, part: []const u8) Allocator.Error!bool {
    const kind = json.kindOf(value);
    if (kind != json.kindOf(part)) return false;
    var members: json.Members = .init(part);
    switch (kind) {
        .object => while (members.next()) |m| {
            const own = try json.member(arena, value, try json.unescape(arena, m.key)) orelse return false;
            if (!try matches(arena, own, m.value)) return false;
        },
        .array => while (members.next()) |m| {
            var others: json.Members = .init(value);
            const found = while (others.next()) |o| {
                if (try matches(arena, o.value, m.value)) break true;
            } else false;
            if (!found) return false;
        },
        .text => return std.mem.eql(u8, try json.unescape(arena, value), try json.unescape(arena, part)),
        else => return std.mem.eql(u8, try json.compact(arena, value), try json.compact(arena, part)),
    }
    return true;
}

const Shape = union(enum) {
    none,
    boolean,
    positive,
    negative,
    /// Some below zero and some that may be too large for BIGINT.
    huge,
    double,
    text,
    /// Of several kinds, or an object without members.
    any,
    list: *const Shape,
    object: []const Field,

    const Field = struct { name: []const u8, shape: Shape };

    fn of(arena: Allocator, value: []const u8) Allocator.Error!Shape {
        switch (json.kindOf(value)) {
            .null => return .none,
            .boolean => return .boolean,
            .text => return .text,
            .double => return .double,
            .int => {
                if (value[0] == '-') return if (std.fmt.parseInt(i64, value, 10)) |_| .negative else |_| .double;
                return if (std.fmt.parseInt(u64, value, 10)) |_| .positive else |_| .double;
            },
            .array => {
                var inner: Shape = .none;
                var members: json.Members = .init(value);
                while (members.next()) |m| inner = try both(arena, inner, try of(arena, m.value));
                const own = try arena.create(Shape);
                own.* = inner;
                return .{ .list = own };
            },
            .object => {
                var fields: std.ArrayList(Field) = .empty;
                var members: json.Members = .init(value);
                while (members.next()) |m| try fields.append(arena, .{ .name = try json.unescape(arena, m.key), .shape = try of(arena, m.value) });
                return if (fields.items.len == 0) .any else .{ .object = fields.items };
            },
        }
    }

    fn both(arena: Allocator, x: Shape, y: Shape) Allocator.Error!Shape {
        if (x == .none) return y;
        if (y == .none) return x;
        const x_number = x == .positive or x == .negative or x == .huge or x == .double;
        const y_number = y == .positive or y == .negative or y == .huge or y == .double;
        if (x_number and y_number) return if (std.meta.activeTag(x) == std.meta.activeTag(y)) x else if (x == .double or y == .double) .double else .huge;
        if (x == .list and y == .list) {
            const own = try arena.create(Shape);
            own.* = try both(arena, x.list.*, y.list.*);
            return .{ .list = own };
        }
        if (x == .object and y == .object) {
            var fields: std.ArrayList(Field) = .empty;
            try fields.appendSlice(arena, x.object);
            for (y.object) |f| {
                const known = for (fields.items) |*old| {
                    if (std.mem.eql(u8, old.name, f.name)) break old;
                } else null;
                if (known) |old| old.shape = try both(arena, old.shape, f.shape) else try fields.append(arena, f);
            }
            return .{ .object = fields.items };
        }
        return if (std.meta.activeTag(x) == std.meta.activeTag(y)) x else .any;
    }

    fn print(s: Shape, w: *Writer) Writer.Error!void {
        switch (s) {
            .none => try w.writeAll("\"NULL\""),
            .boolean => try w.writeAll("\"BOOLEAN\""),
            .positive => try w.writeAll("\"UBIGINT\""),
            .negative => try w.writeAll("\"BIGINT\""),
            .huge => try w.writeAll("\"HUGEINT\""),
            .double => try w.writeAll("\"DOUBLE\""),
            .text => try w.writeAll("\"VARCHAR\""),
            .any => try w.writeAll("\"JSON\""),
            .list => |inner| {
                try w.writeByte('[');
                try inner.print(w);
                try w.writeByte(']');
            },
            .object => |fields| {
                try w.writeByte('{');
                for (fields, 0..) |f, i| {
                    if (i > 0) try w.writeByte(',');
                    try write.writeJsonText(w, f.name);
                    try w.writeByte(':');
                    try f.shape.print(w);
                }
                try w.writeByte('}');
            },
        }
    }
};

fn shapeText(c: *Context, s: Shape) Error!Value {
    var out: Writer.Allocating = .init(c.arena);
    s.print(&out.writer) catch return error.OutOfMemory;
    return finished(&out);
}

fn structureOf(c: *Context, a: []const Value) Error!Value {
    return shapeText(c, try .of(c.arena, try read(c, a[0])));
}

fn structureOfAll(c: *Context, a: []const Value) Error!Value {
    // Texts are values of their own, unlike JSON.
    if (!c.types[0].parts.?.types[0].is(.json)) return shapeText(c, .text);
    var shape: Shape = .none;
    for (try boxed.elementsOf(c.arena, c.types[0], a[0].text)) |cell| if (cell == .bytes) {
        shape = try .both(c.arena, shape, try .of(c.arena, try read(c, .{ .text = cell.bytes })));
    };
    return shapeText(c, shape);
}

fn prettyText(c: *Context, a: []const Value) Error!Value {
    var out: Writer.Allocating = .init(c.arena);
    printPretty(c.arena, &out.writer, try read(c, a[0]), 0) catch return error.OutOfMemory;
    return finished(&out);
}

fn printPretty(arena: Allocator, w: *Writer, value: []const u8, depth: usize) (Allocator.Error || Writer.Error)!void {
    const kind = json.kindOf(value);
    var members: json.Members = .init(value);
    var next = members.next();
    if (next == null) return json.print(arena, w, value);
    try w.writeByte(if (kind == .object) '{' else '[');
    while (next) |m| {
        try w.writeByte('\n');
        try w.splatByteAll(' ', (depth + 1) * 4);
        if (kind == .object) {
            try json.print(arena, w, m.key);
            try w.writeAll(": ");
        }
        try printPretty(arena, w, m.value, depth + 1);
        next = members.next();
        if (next != null) try w.writeByte(',');
    }
    try w.writeByte('\n');
    try w.splatByteAll(' ', depth * 4);
    try w.writeByte(if (kind == .object) '}' else ']');
}

// --- Paths that can mean several parts

const Step = union(enum) {
    name: []const u8,
    at: i64,
    any_member,
    any_element,
    /// Also all that is further inside.
    deep,
};

/// Whether a path gives a list.
pub fn isWild(path: []const u8) bool {
    if (path.len == 0 or path[0] != '$') return false;
    var quoted = false;
    for (path, 0..) |c, i| {
        if (c == '"') quoted = !quoted;
        if (!quoted and (c == '*' or (c == '.' and i + 1 < path.len and path[i + 1] == '.'))) return true;
    }
    return false;
}

fn stepsOf(arena: Allocator, path: []const u8) (Allocator.Error || error{BadPath})![]const Step {
    var steps: std.ArrayList(Step) = .empty;
    var i: usize = 1;
    while (i < path.len) {
        const c = path[i];
        i += 1;
        if (c == '.') {
            if (i < path.len and path[i] == '.') {
                i += 1;
                try steps.append(arena, .deep);
                if (i < path.len and path[i] == '[') continue;
            }
            if (i < path.len and path[i] == '"') {
                const end = std.mem.indexOfScalarPos(u8, path, i + 1, '"') orelse return error.BadPath;
                try steps.append(arena, .{ .name = path[i + 1 .. end] });
                i = end + 1;
                continue;
            }
            const end = std.mem.indexOfAnyPos(u8, path, i, ".[") orelse path.len;
            const name = path[i..end];
            i = end;
            if (std.mem.eql(u8, name, "*")) {
                try steps.append(arena, .any_member);
            } else if (std.mem.eql(u8, name, "**")) {
                try steps.append(arena, .deep);
            } else if (name.len == 0 or std.mem.indexOfScalar(u8, name, '*') != null) {
                return error.BadPath;
            } else try steps.append(arena, .{ .name = name });
        } else if (c == '[') {
            const end = std.mem.indexOfScalarPos(u8, path, i, ']') orelse return error.BadPath;
            const index = path[i..end];
            i = end + 1;
            if (std.mem.eql(u8, index, "*")) {
                try steps.append(arena, .any_element);
                continue;
            }
            const back = index.len > 0 and index[0] == '#';
            const n = std.fmt.parseInt(i64, index[@intFromBool(back)..], 10) catch return error.BadPath;
            if (back and n >= 0) return error.BadPath;
            try steps.append(arena, .{ .at = n });
        } else return error.BadPath;
    }
    return steps.items;
}

fn follow(arena: Allocator, value: []const u8, steps: []const Step, out: *std.ArrayList([]const u8)) Allocator.Error!void {
    if (steps.len == 0) return out.append(arena, value);
    const rest = steps[1..];
    const kind = json.kindOf(value);
    switch (steps[0]) {
        .name => |name| if (try json.member(arena, value, name)) |v| try follow(arena, v, rest, out),
        .at => |i| if (json.element(value, i)) |v| try follow(arena, v, rest, out),
        .any_member, .any_element => if (kind == @as(json.Kind, if (steps[0] == .any_member) .object else .array)) {
            var members: json.Members = .init(value);
            while (members.next()) |m| try follow(arena, m.value, rest, out);
        },
        .deep => {
            try follow(arena, value, rest, out);
            var members: json.Members = .init(value);
            while (members.next()) |m| try follow(arena, m.value, steps, out);
        },
    }
}

fn allParts(c: *Context, a: []const Value) Error!Value {
    const steps = stepsOf(c.arena, a[1].text) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.BadPath => return c.refuse("the path has a mistake. Examples are '$.name', '$.list[*].id' and '$..id'"),
    };
    var found: std.ArrayList([]const u8) = .empty;
    try follow(c.arena, try read(c, a[0]), steps, &found);
    const element = c.to.parts.?.types[0];
    var out: std.ArrayList(u8) = .empty;
    for (found.items) |v| {
        const cell: Cell = if (element.is(.json)) .{ .bytes = try json.compact(c.arena, v) } else if (try json.plain(c.arena, v)) |t| .{ .bytes = t } else .null;
        try boxed.append(c.arena, &out, element, cell);
    }
    try boxed.finish(c.arena, &out);
    return .{ .text = out.items };
}

// --- Into other types

/// The type of the result says what is wanted. Parts that do not fit are NULL, or an error if `strict`.
pub const transform: Function = .{ .name = "from_json", .takes = &.{.any}, .gives = .any, .run = transformed };

fn transformed(c: *Context, a: []const Value) Error!Value {
    const value = try read(c, a[0]);
    const cell = try kinds.fromJson(c.arena, c.to, value, if (c.strict) .strict else .loose) orelse return c.refuse("a value does not fit the structure");
    return functions.valueOf(c.to, cell);
}

/// The type that a structure describes. `named` finds the type of a name.
pub fn typeOf(arena: Allocator, value: []const u8, context: anytype, comptime named: anytype) !?Type {
    switch (json.kindOf(value)) {
        .text => return try named(context, try json.unescape(arena, value)),
        .array => {
            var members: json.Members = .init(value);
            const first = members.next() orelse return null;
            if (members.next() != null) return null;
            const parts = try arena.create(table.Parts);
            parts.* = .{ .types = try arena.dupe(Type, &.{try typeOf(arena, first.value, context, named) orelse return null}) };
            return .{ .kind = .varchar, .form = .list, .parts = parts };
        },
        .object => {
            var names: std.ArrayList([]const u8) = .empty;
            var types: std.ArrayList(Type) = .empty;
            var members: json.Members = .init(value);
            while (members.next()) |m| {
                try names.append(arena, try json.unescape(arena, m.key));
                try types.append(arena, try typeOf(arena, m.value, context, named) orelse return null);
            }
            if (names.items.len == 0) return null;
            const parts = try arena.create(table.Parts);
            parts.* = .{ .names = names.items, .types = types.items };
            return .{ .kind = .varchar, .form = .record, .parts = parts };
        },
        else => return null,
    }
}

// --- As rows

const whole: Type = .{ .kind = .bigint };
/// The columns of `json_each` and `json_tree`.
pub const row_names = [_][]const u8{ "key", "value", "type", "atom", "id", "parent", "fullkey", "path" };
pub const row_types = [_]Type{ text_type, type_, text_type, type_, whole, whole, text_type, text_type };
/// A list of structs with these fields. The third argument is 1 for what is further inside too.
pub const rows: Function = .{ .name = "json_rows", .takes = &.{ .any, .text, .int }, .gives = .any, .run = rowsOf };

const Rows = struct {
    arena: Allocator,
    pair: Type,
    out: std.ArrayList(u8) = .empty,
    /// Values are counted as DuckDB stores them, where each key is one too.
    next: i64 = 0,
    deep: bool,

    /// Counts what is in a value without giving it.
    fn pass(r: *Rows, value: []const u8) void {
        r.next += 1;
        var members: json.Members = .init(value);
        while (members.next()) |m| {
            if (members.object) r.next += 1;
            r.pass(m.value);
        }
    }

    fn add(r: *Rows, key: ?[]const u8, value: []const u8, id: i64, parent: ?i64, full: []const u8, path: []const u8) Error!void {
        const compact = try json.compact(r.arena, value);
        const kind = json.kindOf(value);
        const inside = kind == .object or kind == .array;
        const cells = [_]Cell{
            if (key) |k| .{ .bytes = k } else .null,
            .{ .bytes = compact },
            .{ .bytes = functions.jsonTypeName(value) },
            if (inside or kind == .null) .null else .{ .bytes = compact },
            .{ .int = id },
            if (parent) |p| .{ .int = p } else .null,
            .{ .bytes = full },
            .{ .bytes = path },
        };
        var one: std.ArrayList(u8) = .empty;
        for (cells, row_types) |cell, t| try boxed.append(r.arena, &one, t, cell);
        try boxed.append(r.arena, &r.out, r.pair, .{ .bytes = one.items });
    }

    /// The members of a value, which has been counted itself.
    fn members_(r: *Rows, value: []const u8, id: i64, path: []const u8) Error!void {
        var members: json.Members = .init(value);
        var i: usize = 0;
        while (members.next()) |m| : (i += 1) {
            var key: []const u8 = undefined;
            var full: []const u8 = undefined;
            if (members.object) {
                r.next += 1;
                key = try json.unescape(r.arena, m.key);
                const plain = key.len > 0 and for (key) |c| {
                    if (!std.ascii.isAlphanumeric(c) and c != '_') break false;
                } else true;
                const mark = if (plain) "" else "\"";
                full = try std.fmt.allocPrint(r.arena, "{s}.{s}{s}{s}", .{ path, mark, key, mark });
            } else {
                key = try std.fmt.allocPrint(r.arena, "{d}", .{i});
                full = try std.fmt.allocPrint(r.arena, "{s}[{d}]", .{ path, i });
            }
            const own = r.next;
            try r.add(key, m.value, own, if (r.deep) id else null, full, path);
            if (r.deep) {
                r.next += 1;
                try r.members_(m.value, own, full);
            } else r.pass(m.value);
        }
    }

    /// Counts up to a part of the value, which is there.
    fn seek(r: *Rows, value: []const u8, part: []const u8) bool {
        if (value.ptr == part.ptr) return true;
        r.next += 1;
        var members: json.Members = .init(value);
        while (members.next()) |m| {
            if (members.object) r.next += 1;
            if (@intFromPtr(part.ptr) < @intFromPtr(m.value.ptr) + m.value.len) return r.seek(m.value, part);
            r.pass(m.value);
        }
        return false;
    }
};

fn rowsOf(c: *Context, a: []const Value) Error!Value {
    const root = try read(c, a[0]);
    const path = a[1].text;
    var r: Rows = .{ .arena = c.arena, .pair = c.to.parts.?.types[0], .deep = a[2].int != 0 };
    const found = json.find(c.arena, root, path) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return c.refuse("the path has a mistake. Examples are '$.name' and '$.list[0]'"),
    };
    const value = found orelse root[0..0];
    if (value.len > 0 and r.seek(root, value)) {
        const id = r.next;
        r.next += 1;
        const kind = json.kindOf(value);
        if (r.deep or (kind != .object and kind != .array)) try r.add(null, value, id, null, path, path);
        try r.members_(value, id, path);
    }
    try boxed.finish(c.arena, &r.out);
    return .{ .text = r.out.items };
}

const testing = std.testing;

fn run(arena: Allocator, f: *const Function, to: Type, types: []const Type, a: []const Value) Error![]const u8 {
    var c: Context = .{ .arena = arena, .keep = arena, .types = types, .to = to };
    const v = try f.run(&c, a);
    return if (v == .text) v.text else "NULL";
}

test "JSON is merged, described and searched" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const two = [_]Type{ type_, type_ };
    try testing.expectEqualStrings("{\"b\":2,\"a\":{\"y\":[1]}}", try run(arena, &merge_patch, type_, &two, &.{ .{ .text = "{\"a\":{\"x\":1},\"b\":2}" }, .{ .text = "{\"a\":{\"x\":null,\"y\":[1]},\"c\":null}" } }));
    try testing.expectEqualStrings("{\"a\":[\"DOUBLE\"],\"b\":\"JSON\"}", try run(arena, &structure, type_, &two, &.{.{ .text = "{\"a\":[1,2.5],\"b\":{}}" }}));
    try testing.expect(isWild("$.a[*]") and isWild("$..a") and !isWild("$.a[0]") and !isWild("$.\"a*\""));
}

test "any text gives a value or an error" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var random: std.Random.DefaultPrng = .init(11);
    const r = random.random();
    const parts = [_][]const u8{ "{", "}", "[", "]", ",", ":", "\"a\"", "1", "-2.5", "null", "true", "\"", "$", ".", "*", "a", " ", "\\u0041", "#" };
    const texts: Type = .{ .kind = .varchar, .form = .list, .parts = &.{ .types = &.{text_type} } };
    const pair: Type = .{ .kind = .varchar, .form = .record, .parts = &.{ .names = &row_names, .types = &row_types } };
    const structs: Type = .{ .kind = .varchar, .form = .list, .parts = &.{ .types = &.{pair} } };
    for (0..20_000) |round| {
        _ = arena_state.reset(.retain_capacity);
        var made: [2]std.ArrayList(u8) = .{ .empty, .empty };
        for (&made, 0..) |*m, k| {
            if (k == 1 and round % 2 == 0) try m.append(arena, '$');
            for (0..r.uintAtMost(usize, 8)) |_| try m.appendSlice(arena, parts[r.uintLessThan(usize, parts.len)]);
        }
        const a = [_]Value{ .{ .text = made[0].items }, .{ .text = made[1].items }, .{ .int = @intCast(round % 2) } };
        const types = [_]Type{ type_, type_, whole };
        const Case = struct { f: *const Function, to: Type, n: usize };
        for ([_]Case{
            .{ .f = &merge_patch, .to = type_, .n = 2 },
            .{ .f = &keys, .to = texts, .n = 1 },
            .{ .f = &contains, .to = type_, .n = 2 },
            .{ .f = &structure, .to = type_, .n = 1 },
            .{ .f = &all, .to = texts, .n = 2 },
            .{ .f = &pretty, .to = text_type, .n = 1 },
            .{ .f = &transform, .to = structs, .n = 1 },
            .{ .f = &rows, .to = structs, .n = 3 },
        }) |x| _ = run(arena, x.f, x.to, types[0..x.n], a[0..x.n]) catch |e| try testing.expect(e == error.Refused);
    }
}
