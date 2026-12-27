//! Functions of lists, structs and maps. The planner asks `find` for the operation, `resultOf` for
//! the types, casts the arguments, and then runs it like every other function.
const std = @import("std");
const boxed = @import("boxed.zig");
const functions = @import("function.zig");
const table = @import("table.zig");
const Allocator = std.mem.Allocator;
const Cell = boxed.Cell;
const Context = functions.Context;
const Error = functions.Error;
const Type = table.Type;
const Value = functions.Value;

pub const Op = enum {
    /// All arguments are elements.
    make,
    /// All arguments are fields.
    pack,
    /// A list of keys and one of values.
    map,
    extract,
    field,
    slice,
    length,
    contains,
    has_any,
    has_all,
    position,
    sort,
    sort_down,
    reverse,
    distinct,
    unique,
    concat,
    append,
    prepend,
    flatten,
    to_text,
    sum,
    avg,
    min,
    max,
    count,
    product,
    first,
    last,
    range,
    series,
    split,
    split_pattern,
    matches,
    keys,
    values,
    entries,
    has_key,
};

const Name = struct { []const u8, Op };
const names = [_]Name{
    .{ "list_value", .make },                     .{ "list_pack", .make },                   .{ "array_value", .make },
    .{ "struct_pack", .pack },                    .{ "row", .pack },                         .{ "map", .map },
    .{ "map_from_arrays", .map },                 .{ "list_extract", .extract },             .{ "list_element", .extract },
    .{ "array_extract", .extract },               .{ "element_at", .extract },               .{ "map_extract_value", .extract },
    .{ "struct_extract", .field },                .{ "list_slice", .slice },                 .{ "array_slice", .slice },
    .{ "len", .length },                          .{ "length", .length },                    .{ "array_length", .length },
    .{ "cardinality", .length },                  .{ "list_contains", .contains },           .{ "list_has", .contains },
    .{ "array_contains", .contains },             .{ "array_has", .contains },               .{ "contains", .contains },
    .{ "list_has_any", .has_any },                .{ "array_has_any", .has_any },            .{ "list_has_all", .has_all },
    .{ "array_has_all", .has_all },               .{ "list_position", .position },           .{ "list_indexof", .position },
    .{ "array_position", .position },             .{ "array_indexof", .position },           .{ "list_sort", .sort },
    .{ "array_sort", .sort },                     .{ "list_reverse_sort", .sort_down },      .{ "array_reverse_sort", .sort_down },
    .{ "list_reverse", .reverse },                .{ "array_reverse", .reverse },            .{ "list_distinct", .distinct },
    .{ "array_distinct", .distinct },             .{ "list_unique", .unique },               .{ "array_unique", .unique },
    .{ "list_concat", .concat },                  .{ "list_cat", .concat },                  .{ "array_concat", .concat },
    .{ "array_cat", .concat },                    .{ "concat", .concat },                    .{ "list_append", .append },
    .{ "array_append", .append },                 .{ "array_push_back", .append },           .{ "list_prepend", .prepend },
    .{ "array_prepend", .prepend },               .{ "array_push_front", .prepend },         .{ "flatten", .flatten },
    .{ "array_to_string", .to_text },             .{ "list_string_agg", .to_text },          .{ "list_sum", .sum },
    .{ "list_avg", .avg },                        .{ "list_min", .min },                     .{ "list_max", .max },
    .{ "list_count", .count },                    .{ "list_product", .product },             .{ "list_first", .first },
    .{ "list_last", .last },                      .{ "range", .range },                      .{ "generate_series", .series },
    .{ "string_split", .split },                  .{ "str_split", .split },                  .{ "string_to_array", .split },
    .{ "split", .split },                         .{ "string_split_regex", .split_pattern }, .{ "str_split_regex", .split_pattern },
    .{ "regexp_split_to_array", .split_pattern }, .{ "regexp_extract_all", .matches },       .{ "map_keys", .keys },
    .{ "map_values", .values },                   .{ "map_entries", .entries },              .{ "map_contains", .has_key },
};

pub fn find(name: []const u8) ?Op {
    for (names) |n| if (std.ascii.eqlIgnoreCase(n[0], name)) return n[1];
    return null;
}

/// The operation of `list_aggregate(l, 'sum')`.
pub fn aggregateNamed(name: []const u8) ?Op {
    for ([_]Name{ .{ "sum", .sum }, .{ "avg", .avg }, .{ "mean", .avg }, .{ "min", .min }, .{ "max", .max }, .{ "count", .count }, .{ "product", .product }, .{ "first", .first }, .{ "last", .last }, .{ "string_agg", .to_text } }) |n|
        if (std.ascii.eqlIgnoreCase(n[0], name)) return n[1];
    return null;
}

/// Whether other values than lists have a function of this name too.
pub fn isShared(op: Op, name: []const u8) bool {
    return switch (op) {
        .length, .slice, .extract => true,
        .contains => std.ascii.eqlIgnoreCase(name, "contains"),
        .concat => std.ascii.eqlIgnoreCase(name, "concat"),
        else => false,
    };
}

pub fn functionOf(op: Op) *const functions.Function {
    return switch (op) {
        inline else => |o| &struct {
            const f: functions.Function = .{
                .name = for (names) |n| {
                    if (n[1] == o) break n[0];
                } else @tagName(o),
                .takes = &.{},
                .gives = .any,
                .nulls = switch (o) {
                    .make, .pack, .append, .prepend, .concat, .position => true,
                    else => false,
                },
                .run = @field(run, @tagName(o)),
            };
        }.f,
    };
}

pub fn listOf(arena: Allocator, t: Type) Allocator.Error!Type {
    return withParts(arena, .list, &.{}, &.{t});
}

pub fn recordOf(arena: Allocator, fields: []const []const u8, types: []const Type) Allocator.Error!Type {
    return withParts(arena, .record, fields, types);
}

pub fn mapOf(arena: Allocator, key: Type, value: Type) Allocator.Error!Type {
    return withParts(arena, .map, &.{}, &.{try recordOf(arena, &.{ "key", "value" }, &.{ key, value })});
}

fn withParts(arena: Allocator, form: table.Form, fields: []const []const u8, types: []const Type) Allocator.Error!Type {
    const parts = try arena.create(table.Parts);
    parts.* = .{ .names = fields, .types = try arena.dupe(Type, types) };
    return .{ .kind = .varchar, .form = form, .parts = parts };
}

/// The type of the elements. A list without any has elements of unknown type.
pub fn elementOf(t: Type) Type {
    if (t.is(.list) or t.is(.map)) return t.parts.?.types[0];
    return .{ .kind = .bigint, .bits = 0 };
}

pub fn valueOf(t: Type, cell: Cell) Value {
    return switch (cell) {
        .null => .null,
        .int => |v| if (t.kind == .double) .{ .double = @bitCast(v) } else .{ .int = v },
        .bytes => |v| .{ .text = v },
    };
}

fn cellOf(v: Value) Cell {
    return switch (v) {
        .null => .null,
        .int => |x| .{ .int = x },
        .double => |x| .{ .int = @bitCast(x + 0.0) },
        .text => |x| .{ .bytes = x },
    };
}

/// The order that ORDER BY has too. NULL is the largest.
fn order(arena: Allocator, t: Type, a: Cell, b: Cell) Allocator.Error!std.math.Order {
    if (a == .int and b == .int and t.kind != .double) return std.math.order(a.int, b.int);
    if (a == .bytes and b == .bytes) return std.mem.order(u8, a.bytes, b.bytes);
    var x: std.ArrayList(u8) = .empty;
    var y: std.ArrayList(u8) = .empty;
    try boxed.append(arena, &x, t, a);
    try boxed.append(arena, &y, t, b);
    return std.mem.order(u8, x.items, y.items);
}

/// A key by which equal elements are found.
fn keyOf(arena: Allocator, t: Type, cell: Cell) Allocator.Error![]const u8 {
    var x: std.ArrayList(u8) = .empty;
    try boxed.append(arena, &x, t, cell);
    return x.items;
}

pub fn encode(arena: Allocator, t: Type, cells: []const Cell) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (cells) |cell| try boxed.append(arena, &out, t, cell);
    try boxed.finish(arena, &out);
    return out.items;
}

fn cellsOf(c: *Context, i: usize, v: Value) Error![]const Cell {
    return boxed.elementsOf(c.arena, c.types[i], v.text);
}

fn listResult(c: *Context, cells: []const Cell) Error!Value {
    return .{ .text = try encode(c.arena, elementOf(c.to), cells) };
}

/// More than this many elements in one list are refused, instead of using up the memory.
const most_elements = 1 << 26;

/// What the parser gives for a slice that leaves out one of its ends.
pub const no_start = std.math.minInt(i64);
pub const no_end = std.math.maxInt(i64);

/// Where a position that counts from 1, or from the end if it is negative, is in `n` elements.
fn placeOf(n: usize, at: i64) ?usize {
    if (at > 0 and at <= n) return @intCast(at - 1);
    if (at < 0 and @abs(at) <= n) return n - @as(usize, @intCast(@abs(at)));
    return null;
}

const run = struct {
    fn make(c: *Context, a: []const Value) Error!Value {
        const cells = try c.arena.alloc(Cell, a.len);
        for (cells, a) |*to, v| to.* = cellOf(v);
        return listResult(c, cells);
    }

    fn pack(c: *Context, a: []const Value) Error!Value {
        var out: std.ArrayList(u8) = .empty;
        for (a, c.to.parts.?.types) |v, t| try boxed.append(c.arena, &out, t, cellOf(v));
        try boxed.finish(c.arena, &out);
        return .{ .text = out.items };
    }

    fn map(c: *Context, a: []const Value) Error!Value {
        const k = try cellsOf(c, 0, a[0]);
        const v = try cellsOf(c, 1, a[1]);
        if (k.len != v.len) return c.refuse("a map needs as many values as keys");
        const entry = elementOf(c.to);
        const types = entry.parts.?.types;
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        var out: std.ArrayList(u8) = .empty;
        for (k, v) |key, value| {
            if (key == .null) return c.refuse("a key cannot be NULL");
            if ((try seen.getOrPut(c.arena, try keyOf(c.arena, types[0], key))).found_existing) return c.refuse("a key is there twice");
            var one: std.ArrayList(u8) = .empty;
            try boxed.append(c.arena, &one, types[0], key);
            try boxed.append(c.arena, &one, types[1], value);
            try boxed.finish(c.arena, &one);
            try boxed.append(c.arena, &out, entry, .{ .bytes = one.items });
        }
        try boxed.finish(c.arena, &out);
        return .{ .text = out.items };
    }

    fn extract(c: *Context, a: []const Value) Error!Value {
        const cells = try cellsOf(c, 0, a[0]);
        if (c.types[0].is(.map)) {
            const entry = elementOf(c.types[0]);
            const wanted = cellOf(a[1]);
            for (cells) |cell| {
                const pair = try boxed.elementsOf(c.arena, entry, cell.bytes);
                if (pair.len == 2 and try order(c.arena, entry.parts.?.types[0], pair[0], wanted) == .eq) return valueOf(c.to, pair[1]);
            }
            return .null;
        }
        return if (placeOf(cells.len, a[1].int)) |i| valueOf(c.to, cells[i]) else .null;
    }

    /// The second argument is its number.
    fn field(c: *Context, a: []const Value) Error!Value {
        const cells = try cellsOf(c, 0, a[0]);
        const i: usize = @intCast(a[1].int);
        return if (i < cells.len) valueOf(c.to, cells[i]) else .null;
    }

    fn slice(c: *Context, a: []const Value) Error!Value {
        const cells = try cellsOf(c, 0, a[0]);
        const n: i64 = @intCast(cells.len);
        const step = if (a.len > 3) a[3].int else 1;
        if (step == 0) return c.refuse("the step cannot be 0");
        // Both ends belong to it.
        const down = step < 0;
        const first_: i64 = if (!down) a[1].int else if (a[2].int == no_end) 1 else a[2].int;
        const last_: i64 = if (!down) a[2].int else if (a[1].int == no_start) n else a[1].int;
        var from: i64 = if (first_ < 0) @max(n +| first_, 0) else @max(first_, 1) - 1;
        const end: i64 = if (last_ < 0) n +| last_ +| 1 else @min(last_, n);
        if (from >= end) return listResult(c, &.{});
        var out: std.ArrayList(Cell) = .empty;
        if (step > 0) {
            while (from < end) : (from +|= step) try out.append(c.arena, cells[@intCast(from)]);
        } else {
            var i = end - 1;
            while (i >= from) : (i +|= step) try out.append(c.arena, cells[@intCast(i)]);
        }
        return listResult(c, out.items);
    }

    fn length(c: *Context, a: []const Value) Error!Value {
        return .{ .int = @intCast((try cellsOf(c, 0, a[0])).len) };
    }

    fn indexOf(c: *Context, a: []const Value) Error!?usize {
        const wanted = cellOf(a[1]);
        for (try cellsOf(c, 0, a[0]), 0..) |cell, i| if ((cell == .null) == (wanted == .null) and try order(c.arena, elementOf(c.types[0]), cell, wanted) == .eq) return i;
        return null;
    }

    fn contains(c: *Context, a: []const Value) Error!Value {
        return .{ .int = @intFromBool(try indexOf(c, a) != null) };
    }

    fn position(c: *Context, a: []const Value) Error!Value {
        if (a[0] == .null) return .null;
        return if (try indexOf(c, a)) |i| .{ .int = @intCast(i + 1) } else .null;
    }

    fn both(c: *Context, a: []const Value, all: bool) Error!Value {
        const t = elementOf(c.types[0]);
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        for (try cellsOf(c, 0, a[0])) |cell| if (cell != .null) try seen.put(c.arena, try keyOf(c.arena, t, cell), {});
        for (try cellsOf(c, 1, a[1])) |cell| {
            if (cell == .null) continue;
            if (seen.contains(try keyOf(c.arena, t, cell)) != all) return .{ .int = @intFromBool(!all) };
        }
        return .{ .int = @intFromBool(all) };
    }

    fn has_any(c: *Context, a: []const Value) Error!Value {
        return both(c, a, false);
    }

    fn has_all(c: *Context, a: []const Value) Error!Value {
        return both(c, a, true);
    }

    const Sorted = struct { key: []const u8, cell: Cell };

    /// `nulls_first` is about the result.
    fn sorted(c: *Context, a: []const Value, down: bool, nulls_first: bool) Error!Value {
        const cells = try cellsOf(c, 0, a[0]);
        const t = elementOf(c.types[0]);
        var items: std.ArrayList(Sorted) = .empty;
        const missing = try c.arena.alloc(Cell, cells.len);
        @memset(missing, .null);
        for (cells) |cell| if (cell != .null) try items.append(c.arena, .{ .key = try keyOf(c.arena, t, cell), .cell = cell });
        std.mem.sort(Sorted, items.items, {}, struct {
            fn before(_: void, x: Sorted, y: Sorted) bool {
                return std.mem.lessThan(u8, x.key, y.key);
            }
        }.before);
        if (down) std.mem.reverse(Sorted, items.items);
        var out: std.ArrayList(Cell) = .empty;
        const nulls = missing[0 .. cells.len - items.items.len];
        if (nulls_first) try out.appendSlice(c.arena, nulls);
        for (items.items) |x| try out.append(c.arena, x.cell);
        if (!nulls_first) try out.appendSlice(c.arena, nulls);
        return listResult(c, out.items);
    }

    fn sort(c: *Context, a: []const Value) Error!Value {
        var down = false;
        if (a.len > 1) {
            down = std.ascii.eqlIgnoreCase(a[1].text, "desc");
            if (!down and !std.ascii.eqlIgnoreCase(a[1].text, "asc")) return c.refuse("the order is 'ASC' or 'DESC'");
        }
        var first_ = false;
        if (a.len > 2) {
            first_ = std.ascii.eqlIgnoreCase(a[2].text, "nulls first");
            if (!first_ and !std.ascii.eqlIgnoreCase(a[2].text, "nulls last")) return c.refuse("the place of NULL is 'NULLS FIRST' or 'NULLS LAST'");
        }
        return sorted(c, a, down, first_);
    }

    fn sort_down(c: *Context, a: []const Value) Error!Value {
        return sorted(c, a, true, false);
    }

    fn reverse(c: *Context, a: []const Value) Error!Value {
        const cells = try c.arena.dupe(Cell, try cellsOf(c, 0, a[0]));
        std.mem.reverse(Cell, cells);
        return listResult(c, cells);
    }

    fn different(c: *Context, a: []const Value) Error![]const Cell {
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        var out: std.ArrayList(Cell) = .empty;
        for (try cellsOf(c, 0, a[0])) |cell| {
            if (cell == .null or (try seen.getOrPut(c.arena, try keyOf(c.arena, elementOf(c.types[0]), cell))).found_existing) continue;
            try out.append(c.arena, cell);
        }
        return out.items;
    }

    fn distinct(c: *Context, a: []const Value) Error!Value {
        return listResult(c, try different(c, a));
    }

    fn unique(c: *Context, a: []const Value) Error!Value {
        return .{ .int = @intCast((try different(c, a)).len) };
    }

    fn concat(c: *Context, a: []const Value) Error!Value {
        var out: std.ArrayList(Cell) = .empty;
        var any = false;
        for (a, 0..) |v, i| if (v != .null) {
            any = true;
            try out.appendSlice(c.arena, try cellsOf(c, i, v));
        };
        return if (any) listResult(c, out.items) else .null;
    }

    fn append(c: *Context, a: []const Value) Error!Value {
        const cells = if (a[0] == .null) &.{} else try cellsOf(c, 0, a[0]);
        return listResult(c, try std.mem.concat(c.arena, Cell, &.{ cells, &.{cellOf(a[1])} }));
    }

    fn prepend(c: *Context, a: []const Value) Error!Value {
        const cells = if (a[1] == .null) &.{} else try cellsOf(c, 1, a[1]);
        return listResult(c, try std.mem.concat(c.arena, Cell, &.{ &.{cellOf(a[0])}, cells }));
    }

    fn flatten(c: *Context, a: []const Value) Error!Value {
        var out: std.ArrayList(Cell) = .empty;
        const inner = elementOf(c.types[0]);
        for (try cellsOf(c, 0, a[0])) |cell| if (cell == .bytes) try out.appendSlice(c.arena, try boxed.elementsOf(c.arena, inner, cell.bytes));
        return listResult(c, out.items);
    }

    fn to_text(c: *Context, a: []const Value) Error!Value {
        var out: std.Io.Writer.Allocating = .init(c.arena);
        const separator = if (a.len > 1) a[1].text else ",";
        var any = false;
        for (try cellsOf(c, 0, a[0])) |cell| if (cell != .null) {
            if (any) out.writer.writeAll(separator) catch return error.OutOfMemory;
            any = true;
            boxed.printCell(c.arena, &out.writer, elementOf(c.types[0]), cell) catch return error.OutOfMemory;
        };
        return .{ .text = out.written() };
    }

    // --- Aggregates

    fn sum(c: *Context, a: []const Value) Error!Value {
        const t = elementOf(c.types[0]);
        var whole: i128 = 0;
        var double: f64 = 0;
        var any = false;
        for (try cellsOf(c, 0, a[0])) |cell| if (cell != .null) {
            any = true;
            if (t.kind == .double) {
                double += @bitCast(cell.int);
            } else {
                const v = @addWithOverflow(whole, if (cell == .bytes) boxed.wideOf(cell.bytes) else cell.int);
                if (v[1] != 0) return c.refuse("a sum is out of range");
                whole = v[0];
            }
        };
        if (!any) return .null;
        if (t.kind == .double) return .{ .double = double };
        if (!boxed.fitsWide(whole, c.to)) return c.refuse("a sum is out of range");
        return .{ .text = try c.arena.dupe(u8, &boxed.putWide(whole)) };
    }

    fn doubleOf(t: Type, cell: Cell) f64 {
        if (cell == .bytes) return boxed.doubleOf(boxed.wideOf(cell.bytes), t.scale);
        return if (t.kind == .double) @bitCast(cell.int) else boxed.doubleOf(cell.int, t.scale);
    }

    fn avg(c: *Context, a: []const Value) Error!Value {
        var total: f64 = 0;
        var n: f64 = 0;
        for (try cellsOf(c, 0, a[0])) |cell| if (cell != .null) {
            total += doubleOf(elementOf(c.types[0]), cell);
            n += 1;
        };
        return if (n == 0) .null else .{ .double = total / n };
    }

    fn product(c: *Context, a: []const Value) Error!Value {
        var result: ?f64 = null;
        for (try cellsOf(c, 0, a[0])) |cell| if (cell != .null) {
            result = (result orelse 1) * doubleOf(elementOf(c.types[0]), cell);
        };
        return if (result) |x| .{ .double = x } else .null;
    }

    fn best(c: *Context, a: []const Value, wanted: std.math.Order) Error!Value {
        const t = elementOf(c.types[0]);
        var found: Cell = .null;
        for (try cellsOf(c, 0, a[0])) |cell| {
            if (cell != .null and (found == .null or try order(c.arena, t, cell, found) == wanted)) found = cell;
        }
        return valueOf(t, found);
    }

    fn min(c: *Context, a: []const Value) Error!Value {
        return best(c, a, .lt);
    }

    fn max(c: *Context, a: []const Value) Error!Value {
        return best(c, a, .gt);
    }

    fn count(c: *Context, a: []const Value) Error!Value {
        var n: i64 = 0;
        for (try cellsOf(c, 0, a[0])) |cell| n += @intFromBool(cell != .null);
        return .{ .int = n };
    }

    fn first(c: *Context, a: []const Value) Error!Value {
        const cells = try cellsOf(c, 0, a[0]);
        return if (cells.len == 0) .null else valueOf(c.to, cells[0]);
    }

    fn last(c: *Context, a: []const Value) Error!Value {
        const cells = try cellsOf(c, 0, a[0]);
        return if (cells.len == 0) .null else valueOf(c.to, cells[cells.len - 1]);
    }

    // --- Lists from other values

    fn numbers(c: *Context, a: []const Value, with_end: bool) Error!Value {
        const start: i128 = if (a.len > 1) a[0].int else 0;
        const end: i128 = a[@min(a.len - 1, 1)].int;
        const step: i128 = if (a.len > 2) a[2].int else 1;
        if (step == 0) return c.refuse("the step cannot be 0");
        const way: i128 = if (step > 0) end - start else start - end;
        const by: i128 = @intCast(@abs(step));
        const n = if (way < 0 or (way == 0 and !with_end)) 0 else if (with_end) @divFloor(way, by) + 1 else @divFloor(way - 1, by) + 1;
        if (n > most_elements) return c.refuse("a list of this length is not supported");
        const cells = try c.arena.alloc(Cell, @intCast(n));
        for (cells, 0..) |*cell, i| cell.* = .{ .int = @intCast(start + step * i) };
        return listResult(c, cells);
    }

    fn range(c: *Context, a: []const Value) Error!Value {
        return numbers(c, a, false);
    }

    fn series(c: *Context, a: []const Value) Error!Value {
        return numbers(c, a, true);
    }

    fn split(c: *Context, a: []const Value) Error!Value {
        const text = a[0].text;
        const by = a[1].text;
        var out: std.ArrayList(Cell) = .empty;
        if (by.len == 0) {
            // One for each character.
            var at: usize = 0;
            while (at < text.len) {
                const n = @min(std.unicode.utf8ByteSequenceLength(text[at]) catch 1, text.len - at);
                try out.append(c.arena, .{ .bytes = text[at..][0..n] });
                at += n;
            }
            if (text.len == 0) try out.append(c.arena, .{ .bytes = "" });
        } else {
            var parts = std.mem.splitSequence(u8, text, by);
            while (parts.next()) |part| try out.append(c.arena, .{ .bytes = part });
        }
        return listResult(c, out.items);
    }

    fn split_pattern(c: *Context, a: []const Value) Error!Value {
        const text = a[0].text;
        const spans = try functions.matchesOf(c, text, a[1].text, if (a.len > 2) a[2].text else "", 0);
        var out: std.ArrayList(Cell) = .empty;
        var from: usize = 0;
        for (spans) |span| {
            const s = span orelse continue;
            if (s[1] == s[0]) {
                // An empty match splits between characters, but not at the ends.
                if (s[0] == 0 or s[0] >= text.len) continue;
            }
            try out.append(c.arena, .{ .bytes = text[from..s[0]] });
            from = s[1];
        }
        try out.append(c.arena, .{ .bytes = text[from..] });
        return listResult(c, out.items);
    }

    fn matches(c: *Context, a: []const Value) Error!Value {
        const which = if (a.len > 2) a[2].int else 0;
        if (which < 0 or which > 9) return c.refuse("the group goes from 0 to 9");
        const spans = try functions.matchesOf(c, a[0].text, a[1].text, if (a.len > 3) a[3].text else "", @intCast(which));
        const cells = try c.arena.alloc(Cell, spans.len);
        for (cells, spans) |*cell, span| cell.* = .{ .bytes = if (span) |s| a[0].text[s[0]..s[1]] else "" };
        return listResult(c, cells);
    }

    // --- Maps

    fn half(c: *Context, a: []const Value, which: usize) Error!Value {
        const entry = elementOf(c.types[0]);
        var out: std.ArrayList(Cell) = .empty;
        for (try cellsOf(c, 0, a[0])) |cell| if (cell == .bytes) {
            const pair = try boxed.elementsOf(c.arena, entry, cell.bytes);
            if (pair.len == 2) try out.append(c.arena, pair[which]);
        };
        return listResult(c, out.items);
    }

    fn keys(c: *Context, a: []const Value) Error!Value {
        return half(c, a, 0);
    }

    fn values(c: *Context, a: []const Value) Error!Value {
        return half(c, a, 1);
    }

    fn entries(_: *Context, a: []const Value) Error!Value {
        return a[0];
    }

    fn has_key(c: *Context, a: []const Value) Error!Value {
        const entry = elementOf(c.types[0]);
        for (try cellsOf(c, 0, a[0])) |cell| if (cell == .bytes) {
            const pair = try boxed.elementsOf(c.arena, entry, cell.bytes);
            if (pair.len == 2 and try order(c.arena, entry.parts.?.types[0], pair[0], cellOf(a[1])) == .eq) return .{ .int = 1 };
        };
        return .{ .int = 0 };
    }
};

test "any bytes and values give a result" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text: Type = .{ .kind = .varchar };
    const whole: Type = .{ .kind = .bigint };
    const inner = [_]Type{ whole, .{ .kind = .double }, text, .huge, try listOf(arena, whole), try recordOf(arena, &.{"a"}, &.{text}) };
    var random: std.Random.DefaultPrng = .init(7);
    const r = random.random();
    for (0..4000) |_| {
        var round: std.heap.ArenaAllocator = .init(testing.allocator);
        defer round.deinit();
        const t = inner[r.uintLessThan(usize, inner.len)];
        const list = try listOf(round.allocator(), t);
        const map = try mapOf(round.allocator(), t, whole);
        for (std.enums.values(Op)) |op| {
            var buffers: [4][24]u8 = undefined;
            var values: [4]Value = undefined;
            var types: [4]Type = undefined;
            for (&values, &types, &buffers, 0..) |*v, *own, *buffer, i| {
                r.bytes(buffer);
                // Marks are more likely than chance has it.
                for (buffer) |*c| if (r.boolean()) {
                    c.* = r.uintAtMost(u8, 2);
                };
                const bytes = buffer[0..r.uintAtMost(usize, buffer.len)];
                const number: Value = .{ .int = if (r.boolean()) r.intRangeAtMost(i64, -4, 4) else if (op == .range or op == .series) 5 else r.int(i64) };
                own.* = switch (op) {
                    .split, .split_pattern, .matches => if (op == .matches and i == 2) whole else text,
                    .range, .series => whole,
                    .extract, .slice => if (i == 0) list else whole,
                    .field => if (i == 0) try recordOf(round.allocator(), &.{ "a", "b" }, &.{ t, whole }) else whole,
                    .keys, .values, .entries, .has_key => if (i == 0) map else t,
                    .to_text, .sort => if (i == 0) list else text,
                    .contains, .position, .append => if (i == 0) list else t,
                    .prepend => if (i == 1) list else t,
                    .make, .pack => t,
                    .flatten => try listOf(round.allocator(), list),
                    else => list,
                };
                v.* = if (own.kind == .varchar) .{ .text = if (own.is(.wide)) buffer[0..16] else bytes } else if (own.kind == .double) .{ .double = r.floatNorm(f64) } else number;
                if (op == .field and i == 1) v.* = .{ .int = r.intRangeAtMost(i64, 0, 3) };
            }
            const n: usize = switch (op) {
                .slice => 3 + @as(usize, @intFromBool(r.boolean())),
                .map, .extract, .field, .contains, .has_any, .has_all, .position, .append, .prepend, .split, .split_pattern, .matches, .has_key => 2,
                .make, .pack, .concat => r.intRangeAtMost(usize, 1, 4),
                .range, .series => r.intRangeAtMost(usize, 1, 3),
                else => 1,
            };
            if ((op == .sum or op == .avg or op == .product) and !boxed.isNumeric(t)) continue;
            var context: Context = .{ .arena = round.allocator(), .keep = round.allocator(), .types = types[0..n] };
            context.to = switch (op) {
                .make => list,
                .pack => try recordOf(round.allocator(), &.{}, types[0..n]),
                .map => try mapOf(round.allocator(), t, t),
                .extract, .field, .first, .last, .min, .max => t,
                .sum => if (t.kind == .double) t else .huge,
                .range, .series, .values => try listOf(round.allocator(), whole),
                .split, .split_pattern, .matches => try listOf(round.allocator(), text),
                .contains, .has_any, .has_all, .has_key => .{ .kind = .boolean },
                .length, .position, .unique, .count => whole,
                .avg, .product => .{ .kind = .double },
                .to_text => text,
                else => list,
            };
            _ = functionOf(op).run(&context, values[0..n]) catch |e| try testing.expect(e == error.Refused);
        }
    }
}
